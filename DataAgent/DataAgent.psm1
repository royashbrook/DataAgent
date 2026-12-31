function Resolve-Setting {
    param($Value)
    # 'env:NAME' is read when the run starts, so a secret lives in the environment and the config
    # only names it
    if ($Value -is [string] -and $Value -match '^env:(.+)$') {
        $found = [Environment]::GetEnvironmentVariable($Matches[1])
        if ([string]::IsNullOrEmpty($found)) { throw "environment variable $($Matches[1]) is not set." }
        return $found
    }
    if ($Value -is [Collections.IDictionary]) {
        $resolved = @{}
        foreach ($key in $Value.Keys) { $resolved[$key] = Resolve-Setting $Value[$key] }
        # a username and a password, and nothing else, is a login
        if ($resolved.Count -eq 2 -and $resolved.ContainsKey('username') -and $resolved.ContainsKey('password')) {
            return [pscredential]::new($resolved.username, [Net.NetworkCredential]::new('', $resolved.password).SecurePassword)
        }
        return $resolved
    }
    # arrays from JSON and lists from a script caller alike
    if ($Value -is [Collections.IList]) { return , @(foreach ($item in $Value) { Resolve-Setting $item }) }
    $Value
}

function Invoke-DataAgent {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] $Config)
    # a path is a settings file, and the run works in its folder unless the settings name one; a
    # relative directory in the file means relative to the file, not to wherever the caller stands
    if ($Config -is [string]) {
        $file = Get-Item -LiteralPath $Config
        $Config = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -AsHashtable
        $Config.directory = if (!$Config.directory) { $file.DirectoryName }
            else { [IO.Path]::GetFullPath($Config.directory, $file.DirectoryName) }
    }
    # a module that wraps the runner is the caller, so it names the job's directory instead
    $directory = if ($Config.directory) { $Config.directory } else { $MyInvocation.PSScriptRoot }
    if (!$PSCmdlet.ShouldProcess($directory, 'Invoke-DataAgent')) { return }
    $ErrorActionPreference = 'Stop'
    $ConfirmPreference = 'None'
    Set-Location -LiteralPath $directory
    $log = '{0:yyyyMMdd}.log' -f (Get-Date)
    # colour codes stay on the screen and out of the log
    $rendering = $PSStyle.OutputRendering
    $PSStyle.OutputRendering = 'Host'
    try {
        & {
            Import-Module Add-PrefixForLogging -RequiredVersion 1.0.0.3
            l 'Start'
            $Config = Resolve-Setting $Config
            if ($Config.purgefiles) {
                Import-Module Clear-Files -RequiredVersion 1.2.0.0
                $cleanup = @{}
                if ($Config.ContainsKey('filename_date_format')) { $cleanup.FilenameDateFormat = $Config.filename_date_format }
                if ($Config.ContainsKey('filename_date_pattern')) { $cleanup.FilenameDatePattern = $Config.filename_date_pattern }
                l 'Cleanup'; Clear-Files $Config @cleanup
            }
            $adapters = @{}
            foreach ($role in 'src', 'fmt', 'dst') {
                $adapters[$role] = @(foreach ($entry in @($Config[$role])) {
                    if ($entry) { if ($entry.adapter -like '*.ps1') { $entry.adapter } else { "$PSScriptRoot/$role/$($entry.adapter).ps1" } }
                })
            }
            # sent.adapter keeps the list in a store instead of receipt files
            $store = if ($Config.sent.adapter -like '*.ps1') { $Config.sent.adapter } elseif ($Config.sent.adapter) { "$PSScriptRoot/sent/$($Config.sent.adapter).ps1" }
            if ($store) {
                # either name would replace what the next run compares, and those rows would go again
                foreach ($name in $Config.sent.fields.Keys) { if ($name -in 'key', 'hash') { throw "sent.fields cannot use the name '$name'." } }
                # a file that went unrecorded goes again next run, so that is only for a run that never skips
                if ($Config.sent.required -eq $false -and $Config.sent.filter -ne $false) { throw 'sent.required false needs sent.filter false.' }
            }
            $went = [Collections.Generic.HashSet[string]]::new()
            $held = [Collections.Generic.HashSet[string]]::new()
            $hashes = [Collections.Generic.Dictionary[string, string]]::new()
            $owed = [Collections.Generic.HashSet[string]]::new()
            # hold false: a second copy is better than waiting for a person, so whatever may not have arrived is owed
            $hold = $Config.sent.hold -ne $false
            $open = @()
            if ($store -and $Config.sent.filter -ne $false) {
                # oldest first. sending: that run stopped before it knew, so its keys are held. failed: its keys did not
                # go, so they are owed, even when an older record had sent them (a resend). a failed one never frees a
                # held key. both last, in this run's data or not, until a later record says they went
                $open = @(foreach ($past in & $store -Phase read -Options $Config.sent.args) {
                    foreach ($row in $past.rows) {
                        if ($past.status -eq 'sent') { $null = $went.Add($row.key); $null = $held.Remove($row.key); $null = $owed.Remove($row.key); $hashes[$row.key] = $row.hash }
                        elseif ($past.status -eq 'failed' -or !$hold) { $null = $owed.Add($row.key); $null = $went.Remove($row.key) }
                        else { $null = $held.Add($row.key) }
                    }
                    if ($past.status -ne 'sent') { $past }
                })
                # an open record whose keys have all gone since is closed, or it would come back once those are too old to read
                $open = @(foreach ($past in $open) {
                    if ($adapters.dst.Count -and !@($past.rows | Where-Object { $held.Contains($_.key) -or $owed.Contains($_.key) }).Count) { $null = & $store -Phase settled -Record $past -Options $Config.sent.args }
                    else { $past }
                })
            }
            # a run that sends fails at its end while anything is still open, after the rest has gone
            function Assert-Settled {
                if (!$adapters.dst.Count) { return }
                if (!$hold) {
                    # what the source still has went with this run. the rest can't go any more, and that is not worth a red run
                    if ($owed.Count) { l "Failed before and not in the data any more: $($owed -join ' ')" }
                    foreach ($past in $open) { & $store -Phase settled -Record $past -Options $Config.sent.args }
                    return
                }
                $still = @(if ($held.Count) { "may or may not have been sent: $($held -join ' ')" }; if ($owed.Count) { "failed and not sent since: $($owed -join ' ')" })
                if ($still) { throw "open records from earlier runs. $($still -join '. ')" }
            }
            l 'Get Data'
            $data = @(& ($adapters.src[0]) -Data @() -Options $Config.src.args | Where-Object { $null -ne $_ })
            if ($data.Count -and $Config.sent) {
                $sent = $Config.sent
                $receipts = if ($sent.path) { $sent.path } else { 'sent' }
                $columns = if ($data[0] -is [Data.DataRow]) { $data[0].Table.Columns.ColumnName } else { $data[0].PSObject.Properties.Name }
                $fields = if ($sent.key) { @($sent.key) } else { @($columns) }
                # a missing key column would make every row the same row, and after one send nothing goes again
                foreach ($field in $fields) { if ($field -notin $columns) { throw "sent.key '$field' is not a column of the source." } }
                $files = if (!$store) { Get-ChildItem -LiteralPath $receipts -Filter *.txt -File -ErrorAction Ignore }
                foreach ($receipt in $files) {
                    # the name dates a receipt, not its mtime: a fresh checkout stamps every file now
                    if ($sent.keep_days -and [datetime]::ParseExact($receipt.Name.Substring(0, 8), 'yyyyMMdd', $null) -lt (Get-Date).Date.AddDays(-[int]$sent.keep_days)) {
                        Remove-Item -LiteralPath $receipt.FullName; continue
                    }
                    # read back through csv so a value with a line break or other quoting compares the same
                    foreach ($line in Import-Csv -LiteralPath $receipt.FullName -Header $fields | ConvertTo-Csv -NoHeader -UseQuotes AsNeeded) { $null = $went.Add($line) }
                }
                $lines = @($data | Select-Object $fields | ConvertTo-Csv -NoHeader -UseQuotes AsNeeded)
                $new = @(for ($i = 0; $i -lt $data.Count; $i++) { if (!$went.Contains($lines[$i]) -and !$held.Contains($lines[$i])) { $i } })
                if ($store) {
                    # one entry per key, however many rows it has. its hash is over those rows in any order, less
                    # the ignored columns, and as json so rows nested inside a row count too
                    $kept = @($columns | Where-Object { $_ -notin @($sent.drop) -and $_ -notin @($sent.ignore) })
                    $texts = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new()
                    $entries = @(for ($i = 0; $i -lt $data.Count; $i++) {
                        if (!$texts.ContainsKey($lines[$i])) {
                            $texts[$lines[$i]] = [Collections.Generic.List[string]]::new()
                            $entry = [ordered]@{ key = $lines[$i]; hash = '' }
                            if ($sent.fields) { foreach ($name in $sent.fields.Keys) { $entry[$name] = $data[$i].($sent.fields[$name]) } }
                            $entry
                        }
                        $texts[$lines[$i]].Add(($data[$i] | Select-Object $kept | ConvertTo-Json -Depth 10 -Compress))
                    })
                    foreach ($entry in $entries) {
                        $text = $texts[$entry.key]; $text.Sort([StringComparer]::Ordinal)
                        $entry.hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text -join "`n")))
                    }
                    $changed = @($entries | Where-Object { $hashes.ContainsKey($_.key) -and $hashes[$_.key] -ne $_.hash })
                    if ($changed.Count) { l "Changed since sent: $($changed.key -join ' ')" }
                    $entries = @($entries | Where-Object { !$went.Contains($_.key) -and !$held.Contains($_.key) })
                }
                l "Sent before: $($data.Count - $new.Count) of $($data.Count) row(s) skipped"
                # a column that is only there for the key leaves before the formatter sees it
                if ($sent.drop) { $data = @($data | Select-Object @($columns | Where-Object { $_ -notin @($sent.drop) })) }
                $data = @(foreach ($i in $new) { $data[$i] }); $lines = @(foreach ($i in $new) { $lines[$i] })
            }
            if (!$data.Count) { l 'No data available'; Assert-Settled; return }
            l 'Data Found. Formatting File.'
            $options = if ($Config.fmt.args) { @{} + $Config.fmt.args } else { @{} }
            if ($Config.file_format) { $options.Path = $Config.file_format -f (Get-Date) }
            $file = $options.Path
            & ($adapters.fmt[0]) -Data $data -Options $options
            if ($null -ne $Config.fmt.Prepend -or $null -ne $Config.fmt.Append) {
                . "$PSScriptRoot/fmt/text/frame.ps1"
                Add-FormatFrame $Config.fmt $data $options
            }
            l 'Use Data'
            $record = $null; $unmarked = $null
            if ($store -and $adapters.dst.Count) {
                $record = @{ files = @($file); rows = $entries }
                try { & $store -Phase sending -Record $record -Options $sent.args }
                # required false is for a list that is only being filled: trouble with it does not stop the file
                catch { if ($sent.required -ne $false) { throw }; $unmarked = $_; $record = $null }
            }
            for ($i = 0; $i -lt $adapters.dst.Count; $i++) {
                try { & ($adapters.dst[$i]) -Data $file -Options @($Config.dst)[$i].args }
                catch {
                    $failure = $_
                    # an upload can finish and still throw, so the record stays on sending, unless the first
                    # destination says it never got as far as sending, or nothing is held. the send's error is the one thrown
                    if ($record -and (!$hold -or ($i -eq 0 -and $failure.Exception.Data['NothingSent']))) {
                        $record.error = "$failure"
                        try { & $store -Phase failed -Record $record -Options $sent.args } catch { l "could not mark the record failed: $_" }
                    }
                    throw $failure
                }
            }
            if ($record) {
                # the file is gone by now, so the error has to say that or somebody sends it again
                try { & $store -Phase sent -Record $record -Options $sent.args } catch { throw "the file was sent, but its record $($record.id) may still say sending: $_" }
                l "Sent record: $($record.id)"
            }
            if ($unmarked) { throw "the file was sent, but not recorded: $unmarked" }
            if ($store) { $owed.ExceptWith([string[]]$lines) }
            Assert-Settled
            # only after every destination returned; a format-only run sent nothing, so it marks nothing
            if ($Config.sent -and !$store -and $adapters.dst.Count) {
                $null = New-Item -ItemType Directory -Force -Path $receipts
                $receipt = Join-Path $receipts ('{0:yyyyMMddHHmmss}.txt' -f (Get-Date))
                # append: a run in the same second must not replace the receipt before it. distinct is
                # ordinal, like the compare: a culture or case fold here drops a key that then goes again
                [Linq.Enumerable]::Distinct([string[]]$lines) | Add-Content -LiteralPath $receipt
                l "Receipt: $receipt"
            }
            l 'End'
        } *>&1 | Tee-Object -Append $log
    } catch {
        $_ | Out-String | Add-Content -LiteralPath $log
        throw
    } finally {
        $PSStyle.OutputRendering = $rendering
    }
}

Export-ModuleMember -Function Invoke-DataAgent
