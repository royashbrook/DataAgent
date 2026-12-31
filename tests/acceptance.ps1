param([switch] $NoNetwork)
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
$root = [IO.Directory]::CreateTempSubdirectory('dataagent-acceptance-').FullName
$before = (Get-Location).Path
$priorModules = $env:PSModulePath
$env:PSModulePath = (@($repo, "$repo/testing", "$root/modules", $priorModules) -join [IO.Path]::PathSeparator)
$checks = 0
function Assert($Condition, $Name) { if (!$Condition) { throw "FAIL: $Name" }; $script:checks++ }
function Refuses([scriptblock]$Action, $Pattern) {
    try { & $Action | Out-Null } catch { Assert ("$_" -match $Pattern) "refusal: $Pattern"; return }
    throw "Expected refusal: $Pattern"
}
function Pin($Name) {
    $found = Get-ChildItem "$repo/DataAgent" -Recurse -Include *.ps1, *.psm1 | Select-String "Import-Module $Name -RequiredVersion (\S+)" | Select-Object -First 1
    # a test-only stub with no built-in import (the custom formatter, say) has no pin, any version does
    if ($found) { $found.Matches[0].Groups[1].Value } else { '1.0.0' }
}
function Module($Name, $Code) {
    $null = New-Item -ItemType Directory "$root/modules/$Name" -Force
    $Code | Set-Content "$root/modules/$Name/$Name.psm1"
    # the built-ins import every helper at a pinned version, so a stub carries that version too
    New-ModuleManifest "$root/modules/$Name/$Name.psd1" -RootModule "$Name.psm1" -ModuleVersion (Pin $Name) -FunctionsToExport '*'
}
function Config($Name) {
    $null = New-Item -ItemType Directory "$root/$Name"
    @{ keepdays = 10; purgefiles = '*.csv,*.log'; src = @{ adapter = 'csv'; args = @{ LiteralPath = "$repo/testing/DataAgent.Test/synthetic.csv" } }; fmt = @{ adapter = 'csv'; args = @{ Path = 'output.csv' } } }
}
function Run($Name, $Config, [switch]$WhatIf) {
    'param($Config,[switch]$WhatIf); Invoke-DataAgent $Config -WhatIf:$WhatIf' | Set-Content "$root/$Name/job.ps1"
    Set-Location $before
    @(& "$root/$Name/job.ps1" $Config -WhatIf:$WhatIf)
}

Import-Module "$repo/DataAgent/DataAgent.psd1" -Force
& "$PSScriptRoot/resolver.ps1"
Assert (@((Get-Module DataAgent).ExportedCommands.Keys) -ceq 'Invoke-DataAgent') 'one public production command'
$core = (Get-FileHash "$repo/DataAgent/DataAgent.psm1").Hash
$cfg = Config 'csv'
$log = Run 'csv' $cfg
$expected = "$root/native.csv"
Import-Csv "$repo/testing/DataAgent.Test/synthetic.csv" | Export-Csv $expected -NoTypeInformation
Assert ((Get-FileHash "$root/csv/output.csv").Hash -eq (Get-FileHash $expected).Hash) 'native CSV byte parity'
foreach ($phase in @('Start', 'Cleanup', 'Get Data', 'Data Found. Formatting File.', 'Use Data', 'End')) {
    Assert (@($log | Where-Object { $_ -match ("^\d+/\d+/\d+ .*\t\s*\d+\t" + [regex]::Escape($phase) + '$') }).Count -eq 1) "existing l prefix and phase: $phase"
}
'old output' | Set-Content "$root/csv/output.csv"
$null = Run 'csv' $cfg
Assert ((Get-FileHash "$root/csv/output.csv").Hash -eq (Get-FileHash $expected).Hash) 'ordinary overwrite without a toggle'
'expired' | Set-Content "$root/csv/old.csv"
(Get-Item "$root/csv/old.csv").LastWriteTime = (Get-Date).AddDays(-11)
$null = Run 'csv' $cfg
Assert (!(Test-Path "$root/csv/old.csv")) 'existing Clear-Files retention'
Assert ((Get-Location).Path -eq (Join-Path $root 'csv')) 'module stays in calling script directory'
Assert ((Get-Content "$root/csv/$((Get-Date).ToString('yyyyMMdd')).log" -Raw) -match '\tEnd') 'module appends daily job log'
Assert (!(Test-Path "$root/csv/*.receipt.json")) 'no receipt artifacts'

$freshName = (Get-Date).Date.AddDays(-11).ToString('yyyyMMdd') + '-fresh.csv'
'retained by mtime' | Set-Content "$root/csv/$freshName"
$null = Run 'csv' $cfg
Assert (Test-Path "$root/csv/$freshName") 'omitted filename format retains fresh-mtime dated file'
foreach ($format in 'yyyyMMdd', 'yyyy-MM-dd') {
    $name = 'cleanup-' + $format
    $c = Config $name
    $c.filename_date_format = $format
    $old = (Get-Date).Date.AddDays(-11).ToString($format) + '153000-old.csv'
    $edge = (Get-Date).Date.AddDays(-10).ToString($format) + '-edge.csv'
    $null = New-Item -ItemType File "$root/$name/$old"
    'keep boundary' | Set-Content "$root/$name/$edge"
    'no fallback' | Set-Content "$root/$name/undated.csv"
    (Get-Item "$root/$name/undated.csv").LastWriteTime = (Get-Date).AddDays(-90)
    $null = Run $name $c
    Assert (!(Test-Path "$root/$name/$old")) "$format forwarded, fresh-mtime zero-byte dated file expires"
    Assert (Test-Path "$root/$name/$edge") "$format cutoff day retained"
    Assert (Test-Path "$root/$name/undated.csv") "$format no mtime fallback"
}
foreach ($invalid in @('', 'unsupported', $null)) {
    $name = 'cleanup-invalid-' + [guid]::NewGuid().ToString('N')
    $c = Config $name
    $c.filename_date_format = $invalid
    'keep' | Set-Content "$root/$name/20000101.csv"
    Refuses { Run $name $c } 'FilenameDateFormat'
    Assert (Test-Path "$root/$name/20000101.csv") 'explicit invalid filename format refuses before removal'
}
$c = Config 'cleanup-blank-days'
$c.filename_date_format = 'yyyyMMdd'; $c.keepdays = ' '
'keep' | Set-Content "$root/cleanup-blank-days/20000101.csv"
Refuses { Run 'cleanup-blank-days' $c } 'nonnegative keepdays'
Assert (Test-Path "$root/cleanup-blank-days/20000101.csv") 'blank days refuse before removal through runner'

$c = Config 'cleanup-pattern'
$c.filename_date_format = 'yyyyMMdd'; $c.filename_date_pattern = '(?<date>[0-9]{8})'
$old = 'report-' + (Get-Date).Date.AddDays(-11).ToString('yyyyMMdd') + '153000.csv'
$edge = 'Report' + (Get-Date).Date.AddDays(-10).ToString('yyyyMMdd') + '.csv'
$null = New-Item -ItemType File "$root/cleanup-pattern/$old"
foreach($name in @($edge, 'undated.csv', 'report-20000101-copy-20000102.csv')) {
    'keep' | Set-Content "$root/cleanup-pattern/$name"
    (Get-Item "$root/cleanup-pattern/$name").LastWriteTime = (Get-Date).AddDays(-90)
}
$null = Run 'cleanup-pattern' $c
Assert (!(Test-Path "$root/cleanup-pattern/$old")) 'pattern forwarded: text prefix and timestamp suffix expire'
Assert (Test-Path "$root/cleanup-pattern/$edge") 'pattern cutoff day retained through runner'
Assert (Test-Path "$root/cleanup-pattern/undated.csv") 'pattern no mtime fallback through runner'
Assert (Test-Path "$root/cleanup-pattern/report-20000101-copy-20000102.csv") 'ambiguous pattern retained through runner'

$c = Config 'cleanup-short-year'
$c.filename_date_format = 'yyMMdd'; $c.filename_date_pattern = '^report-(?<date>[0-9]{6})\.csv$'
'old' | Set-Content "$root/cleanup-short-year/report-000229.csv"
$null = Run 'cleanup-short-year' $c
Assert (!(Test-Path "$root/cleanup-short-year/report-000229.csv")) 'short year century forwarded through runner'

foreach ($case in @(
    @{pattern=''; error='FilenameDatePattern'},
    @{pattern=$null; error='FilenameDatePattern'},
    @{pattern='('; error='pattern'},
    @{pattern='(?<Date>[0-9]{8})'; error='named date capture'},
    @{pattern='[0-9]{8}'; error='named date capture'},
    @{pattern='(?<date>[0-9]{8})'; error='requires FilenameDateFormat'; noformat=$true}
)) {
    $name = 'cleanup-pattern-invalid-' + [guid]::NewGuid().ToString('N')
    $c = Config $name
    if (!$case.noformat) { $c.filename_date_format = 'yyyyMMdd' }
    $c.filename_date_pattern = $case.pattern
    $c.src.adapter = './source.ps1'; $c.dst = @{adapter='./send.ps1'; args=@{}}
    'param($Data,$Options); throw "source must not run"' | Set-Content "$root/$name/source.ps1"
    'param($Data,$Options); throw "destination must not run"' | Set-Content "$root/$name/send.ps1"
    'keep' | Set-Content "$root/$name/report-20000101.csv"
    (Get-Item "$root/$name/report-20000101.csv").LastWriteTime = (Get-Date).AddDays(-90)
    Refuses { Run $name $c } $case.error
    Assert ((Test-Path "$root/$name/report-20000101.csv") -and !(Test-Path "$root/$name/output.csv")) 'invalid pattern refuses before removal or adapters'
}

# A module that wraps the runner is the caller, so without directory its own folder is where the run happens.
Module Wrapper @'
function Invoke-Wrapper($Config) { Invoke-DataAgent -Config $Config }
Export-ModuleMember -Function Invoke-Wrapper
'@
$null = New-Item -ItemType Directory "$root/wrapper-job"
'param($Config); Import-Module Wrapper -Force; Invoke-Wrapper $Config' | Set-Content "$root/wrapper-job/job.ps1"
$cfg = Config 'wrapped'; $cfg.Remove('purgefiles'); $cfg.Remove('keepdays')
Set-Location $before
& "$root/wrapper-job/job.ps1" $cfg | Out-Null
Assert ((Test-Path "$root/modules/Wrapper/output.csv") -and !(Test-Path "$root/wrapped/output.csv")) 'without directory a wrapper module is the working directory'
Remove-Item "$root/modules/Wrapper/output.csv", "$root/modules/Wrapper/*.log"
$cfg.directory = "$root/wrapped"
Set-Location $before
& "$root/wrapper-job/job.ps1" $cfg | Out-Null
Assert ((Get-FileHash "$root/wrapped/output.csv").Hash -eq (Get-FileHash $expected).Hash) 'directory receives the output'
Assert ((Get-Content "$root/wrapped/$((Get-Date).ToString('yyyyMMdd')).log" -Raw) -match '\tEnd') 'directory receives the daily log'
Assert (!(Test-Path "$root/modules/Wrapper/output.csv") -and !(Test-Path "$root/modules/Wrapper/*.log") -and !(Test-Path "$root/wrapper-job/output.csv")) 'directory keeps the wrapper and job folders clean'
Assert ((Get-Location).Path -eq (Join-Path $root 'wrapped')) 'runner stays in the configured directory'

foreach ($mode in @('Always', 'AsNeeded', 'Never', 'Strip')) {
    $c = Config $mode
    $c.fmt.args.UseQuotes = if ($mode -eq 'Strip') { 'Always' } else { $mode }
    $c.fmt.args.StripQuotes = $mode -eq 'Strip'
    $null = Run $mode $c
    $lines = Import-Csv "$repo/testing/DataAgent.Test/synthetic.csv" | ConvertTo-Csv -UseQuotes $c.fmt.args.UseQuotes
    if ($mode -eq 'Strip') { $lines = $lines | ForEach-Object { $_.Replace('"', '') } }
    $lines | Set-Content $expected -Encoding utf8NoBOM
    Assert ((Get-FileHash "$root/$mode/output.csv").Hash -eq (Get-FileHash $expected).Hash) "$mode native CSV bytes"
}
$cfg = Config 'headerless'; $cfg.fmt.args.NoHeader = $true; $cfg.fmt.args.StripQuotes = $true
$null = Run 'headerless' $cfg
Import-Csv "$repo/testing/DataAgent.Test/synthetic.csv" | ConvertTo-Csv | Select-Object -Skip 1 | ForEach-Object { $_.Replace('"', '') } | Set-Content $expected
Assert ((Get-FileHash "$root/headerless/output.csv").Hash -eq (Get-FileHash $expected).Hash) 'headerless legacy quote stripping'
$cfg = Config 'dated'; $cfg.file_format = '{0:yyyyMMdd}-feed.csv'
$null = Run 'dated' $cfg
Assert (Test-Path "$root/dated/$((Get-Date).ToString('yyyyMMdd'))-feed.csv") 'legacy file_format naming'

$cfg = Config 'empty'; 'id,name' | Set-Content "$root/empty-input.csv"
$cfg.src.args.LiteralPath = "$root/empty-input.csv"
'param($Data,$Options); throw "destination must not run"' | Set-Content "$root/empty/send.ps1"
$cfg.dst = @{ adapter = './send.ps1'; args = @{} }
$log = Run 'empty' $cfg
Assert (!(Test-Path "$root/empty/output.csv") -and @($log | Where-Object { $_ -match 'No data available$' }).Count -eq 1) 'empty source logs and sends nothing'
$cfg = Config 'preview'; $cfg.src.adapter = 'not-installed'
'keep' | Set-Content "$root/preview/old.csv"
(Get-Item "$root/preview/old.csv").LastWriteTime = (Get-Date).AddDays(-20)
$null = Run 'preview' $cfg -WhatIf
Assert (Test-Path "$root/preview/old.csv") 'top-level WhatIf skips imports and cleanup'
Assert ((Get-Location).Path -eq $before -and !(Test-Path "$root/preview/*.log")) 'WhatIf leaves directory and logs alone'

$cfg = Config 'bad-adapter'; $cfg.src.adapter = 'missing'
'expired' | Set-Content "$root/bad-adapter/old.csv"
(Get-Item "$root/bad-adapter/old.csv").LastWriteTime = (Get-Date).AddDays(-11)
Refuses { Run 'bad-adapter' $cfg } 'missing'
Assert (!(Test-Path "$root/bad-adapter/old.csv")) 'cleanup precedes adapter loading'

Module SqlServer @'
$script:seen = $null
function Invoke-Sqlcmd {
    param($ConnectionString, $InputFile, $QueryTimeout, $OutputAs, $Query, $Variable)
    $script:seen = $PSBoundParameters
    if ($Query -eq 'fail') { throw 'source failed' }
    if ($ConnectionString -ne 'synthetic connection') { throw 'connection not forwarded' }
    if ($Query -match '^tables:([0-9,]+)$') {
        $ds = [Data.DataSet]::new()
        foreach ($count in $Matches[1].Split(',')) {
            $table = [Data.DataTable]::new()
            $null = $table.Columns.Add('id', [int]); $null = $table.Columns.Add('text', [string])
            for ($i = 1; $i -le [int]$count; $i++) { $null = $table.Rows.Add($i, 'kept') }
            $null = $ds.Tables.Add($table)
        }
        $ds.Tables
        return
    }
    Import-Csv -LiteralPath $InputFile
}
'@
$cfg = Config 'sql'
Copy-Item "$repo/testing/DataAgent.Test/synthetic.csv" "$root/sql/rows.csv"
$cfg.src = @{ adapter = 'sql'; args = @{ ConnectionString = 'synthetic connection'; InputFile = 'rows.csv'; QueryTimeout = 37; OutputAs = 'DataTables' } }
$cfg.purgefiles = '*.log'
$null = Run 'sql' $cfg
$seen = & (Get-Module -All SqlServer) { $script:seen }
Assert ($seen.ConnectionString -eq 'synthetic connection' -and $seen.InputFile -eq 'rows.csv' -and $seen.QueryTimeout -eq 37) 'SQL arguments and relative caller path pass through'
foreach ($counts in '0', '1', '3', '0,0', '0,2,0,1') {
    $name = "sql-tables-$counts"
    $c = Config $name
    $c.src = @{ adapter = 'sql'; args = @{ ConnectionString = 'synthetic connection'; Query = "tables:$counts"; OutputAs = 'DataTables' } }
    $rows = @(foreach ($count in $counts.Split(',')) { for ($i = 1; $i -le [int]$count; $i++) { [pscustomobject]@{ id = $i; text = 'kept' } } })
    if (!$rows.Count) {
        'param($Data,$Options); throw "empty SQL must not deliver"' | Set-Content "$root/$name/send.ps1"
        $c.dst = @{ adapter = './send.ps1'; args = @{} }
    }
    $messages = Run $name $c
    if (!$rows.Count) {
        Assert (!(Test-Path "$root/$name/output.csv")) "empty SQL tables $counts create no artifact"
        Assert (@($messages | Where-Object { $_ -match 'No data available$' }).Count -eq 1) "empty SQL tables $counts use idle path"
    } else {
        $rows | Export-Csv $expected -NoTypeInformation
        Assert ((Get-FileHash "$root/$name/output.csv").Hash -eq (Get-FileHash $expected).Hash) "SQL tables $counts preserve row bytes and order"
    }
}
$cfg.src.args.Query = 'fail'
Refuses { Run 'sql' $cfg } 'source failed'
Assert ((Get-Location).Path -eq (Join-Path $root 'sql')) 'job directory remains after failure'
$null = New-Item -ItemType Directory "$root/tee-failure"
Copy-Item "$repo/examples/job.ps1" "$root/tee-failure/job.ps1"
@{ src = @{ adapter='sql'; args=@{Query='fail'} }; fmt=@{adapter='csv';args=@{Path='output.csv'}};dst=@{adapter='email';args=@{cfg=@{msgraph=@{}}}} } |
    ConvertTo-Json -Depth 8 | Set-Content "$root/tee-failure/settings.json"
$PSNativeCommandUseErrorActionPreference = $false
$console = & (Get-Process -Id $PID).Path -NoProfile -File "$root/tee-failure/job.ps1" 2>&1
Assert ($LASTEXITCODE -eq 1) 'example job reports terminating failure to scheduler'
$errorLog = Get-Content (Join-Path "$root/tee-failure" ('{0:yyyyMMdd}.log' -f (Get-Date))) -Raw
Assert ($errorLog -match 'source failed') 'example tee records terminating error as well as phases'
$global:LASTEXITCODE = 0

# Unchanged converter, selected DataTable rows, no adapter-specific public API.
$cfg = Config 'custom'
@'
param($Data,$Options)
$dt = [Data.DataTable]::new()
$null = $dt.Columns.Add('id',[int]); $null = $dt.Columns.Add('text',[string])
$null = $dt.Rows.Add(12,'keep'); $null = $dt.Rows.Add(99,'excluded')
$dt.Rows[0]
'@ | Set-Content "$root/custom/src.ps1"
@'
function ConvertTo-Custom([Data.DataTable]$dt) { foreach($row in $dt.Rows) { '{0}|{1}' -f $row.id,$row.text } }
Export-ModuleMember -Function ConvertTo-Custom
'@ | Set-Content "$root/custom/ConvertTo-Custom.psm1"
$hash = (Get-FileHash "$root/custom/ConvertTo-Custom.psm1").Hash
$cfg.src = @{ adapter = './src.ps1'; args = @{} }
$cfg.fmt = @{ adapter = 'custom'; args = @{ Module = './ConvertTo-Custom.psm1'; Path = 'output.txt' } }
$null = Run 'custom' $cfg
Assert ((Get-Content "$root/custom/output.txt" -Raw).Trim() -eq '12|keep') 'custom receives selected rows as DataTable'
Assert ((Get-FileHash "$root/custom/ConvertTo-Custom.psm1").Hash -eq $hash) 'converter untouched'
$cfg = Config 'xlsx'
$cfg.fmt = @{ adapter = 'xlsx'; args = @{ Path = 'output.xlsx'; WorksheetName = 'Rows'; NoNumberConversion = @('*'); TableStyle = 'Medium6' } }
$null = Run 'xlsx' $cfg
Import-Csv "$repo/testing/DataAgent.Test/synthetic.csv" | Export-Excel "$root/native.xlsx" -WorksheetName Rows -NoNumberConversion '*' -TableStyle Medium6
$actual = Import-Excel "$root/xlsx/output.xlsx" | ConvertTo-Json -Compress
$native = Import-Excel "$root/native.xlsx" | ConvertTo-Json -Compress
Assert ($actual -eq $native) 'XLSX native cell semantics including newline normalization'
Import-Csv "$repo/testing/DataAgent.Test/synthetic.csv" | Select-Object -First 1 | Export-Csv "$root/one.csv" -NoTypeInformation
$cfg.src.args.LiteralPath = "$root/one.csv"
$null = Run 'xlsx' $cfg
Assert (@(Import-Excel "$root/xlsx/output.xlsx").Count -eq 1) 'XLSX replaces the file: a shorter run leaves none of the last run''s rows'

# The real email helper runs; only its HTTP boundary is replaced in this process.
Import-Module Send-FileViaEmail -RequiredVersion 2.1.0.0
& (Get-Module Send-FileViaEmail) {
    $script:messages = [Collections.Generic.List[object]]::new()
    function script:Invoke-RestMethod {
        param($URI,$Method,$Body,$Headers,$ContentType)
        if ($URI -like 'https://login.microsoftonline.com/*') {
            if ($Body.client_secret -ne 'synthetic secret') { throw 'secret not forwarded' }
            return @{ access_token = 'synthetic token' }
        }
        if ($URI -notlike 'https://graph.microsoft.com/v1.0/users/*/sendMail') { throw 'unexpected endpoint' }
        $script:messages.Add(($Body | ConvertFrom-Json -AsHashtable))
    }
}
$cfg = Config 'email'
$cfg.dst = @{ adapter = 'email'; args = @{ cfg = @{ msgraph = @{ tenant_id = 'example'; client_id = 'example'; client_secret = 'synthetic secret' }; mail = @{ from = 'from@example.invalid'; to = @('to@example.invalid'); subject = 'literal {subject}' } } } }
$log = Run 'email' $cfg
$messages = @(& (Get-Module Send-FileViaEmail) { $script:messages.ToArray() })
Assert ($messages.Count -eq 1 -and $messages[0].message.subject -eq 'literal {subject}') 'existing email helper gets caller config'
Assert ($messages[0].message.attachments[0].contentBytes -eq [Convert]::ToBase64String([IO.File]::ReadAllBytes("$root/email/output.csv"))) 'existing helper attachment bytes'
Assert ($messages[0].message.attachments[0].name -eq 'output.csv') 'existing helper attachment name stays a basename'
Assert (($log -join "`n") -notmatch 'synthetic secret|synthetic connection') 'runner does not echo config'
Refuses { & "$repo/DataAgent/dst/email.ps1" -Data @('one.csv','two.csv') -Options $cfg.dst.args } 'one file'
Assert (@(& (Get-Module Send-FileViaEmail) { $script:messages.ToArray() }).Count -eq 1) 'multiple files refused before any email'
Assert ((Get-Location).Path -eq (Join-Path $root 'email')) 'email does not change directory'
$cfg = Config 'email-body'
$cfg.dst = @{ adapter = 'email'; args = @{ bodyType = 'Html'; cfg = @{ msgraph = @{ tenant_id = 'example'; client_id = 'example'; client_secret = 'synthetic secret' }; mail = @{ from = 'from@example.invalid'; to = @('to@example.invalid'); subject = 'report' } } } }
$null = Run 'email-body' $cfg
$body = @(& (Get-Module Send-FileViaEmail) { $script:messages.ToArray() })[-1].message
Assert ($body.body.contentType -eq 'Html' -and $body.body.content -eq (Get-Content "$root/email-body/output.csv" -Raw) -and !$body.attachments) 'bodyType passes through: the file is the message body'
# the real web command against a dead local port, first for the login and then for the send
& (Get-Module Send-FileViaEmail) {
    function script:Invoke-RestMethod {
        param($URI,$Method,$Body,$Headers,$ContentType)
        if ($URI -like 'https://login.microsoftonline.com/*' -and $script:loginWorks) { return @{ access_token = 'synthetic token' } }
        Microsoft.PowerShell.Utility\Invoke-RestMethod -Uri $URI -Method $Method -Body 'synthetic' -Proxy 'http://127.0.0.1:1'
    }
}
Push-Location "$root/email"
foreach ($works in $false, $true) {
    & (Get-Module Send-FileViaEmail) { param($works) $script:loginWorks = $works } $works
    $failure = try { & "$repo/DataAgent/dst/email.ps1" -Data 'output.csv' -Options $cfg.dst.args; $null } catch { $_ }
    Assert ($failure -and [bool]$failure.Exception.Data['NothingSent'] -eq !$works) "email that dies at the $($works ? 'send leaves it open' : 'login says nothing was sent')"
}
Pop-Location

$cfg = Config 'extension'
@'
param($Data,$Options)
foreach($name in $Options.Path) { 'example' | Set-Content $name }
'@ | Set-Content "$root/extension/fmt.ps1"
'param([string[]]$Data,$Options); $Data -join "," | Add-Content $Options.Path' | Set-Content "$root/extension/dst.ps1"
$cfg.fmt = @{ adapter = './fmt.ps1'; args = @{ Path = @('first.txt','second.txt') } }
$cfg.dst = @(@{ adapter = './dst.ps1'; args = @{ Path = 'one.txt' } }, @{ adapter = './dst.ps1'; args = @{ Path = 'two.txt' } })
$null = Run 'extension' $cfg
Assert ((Get-Content "$root/extension/one.txt") -eq 'first.txt,second.txt' -and (Get-Content "$root/extension/two.txt") -eq 'first.txt,second.txt') 'external formatter and destinations without core edit'
Assert ((Get-FileHash "$repo/DataAgent/DataAgent.psm1").Hash -eq $core) 'core unchanged by extensions'
$logPath = Join-Path "$root/extension" ('{0:yyyyMMdd}.log' -f (Get-Date))
$null = Run 'extension' $cfg
Assert (@(Get-Content $logPath | Where-Object { $_ -match '\tEnd$' }).Count -eq 2) 'built-in daily tee appends across runs'

# A settings path is the whole job: env: values and logins resolve at run time, the run works in the
# settings folder, and nothing resolved reaches the log.
$null = New-Item -ItemType Directory "$root/settings-job", "$root/settings-feed"
Copy-Item "$repo/testing/DataAgent.Test/synthetic.csv" "$root/settings-feed/rows.csv"
'param($Data,$Options); $c = $Options.Credential; "{0}|{1}|{2}|{3}" -f $c.GetType().Name,$c.UserName,$c.GetNetworkCredential().Password,($Options.to -join ";") | Set-Content login.txt' |
    Set-Content "$root/settings-feed/dst.ps1"
@{
    file_format = 'output.csv'
    src = @{ adapter = 'csv'; args = @{ LiteralPath = 'env:DATAAGENT_TEST_SOURCE' } }
    fmt = @{ adapter = 'csv'; args = @{} }
    dst = @{ adapter = './dst.ps1'; args = @{ Credential = @{ username = 'env:DATAAGENT_TEST_USER'; password = 'env:DATAAGENT_TEST_PASSWORD' }; to = @('env:DATAAGENT_TEST_USER') } }
} | ConvertTo-Json -Depth 8 | Set-Content "$root/settings-feed/settings.json"
'Invoke-DataAgent "$PSScriptRoot/../settings-feed/settings.json"' | Set-Content "$root/settings-job/job.ps1"
$env:DATAAGENT_TEST_SOURCE = "$root/settings-feed/rows.csv"
$env:DATAAGENT_TEST_USER = 'synthetic user'
$env:DATAAGENT_TEST_PASSWORD = 'synthetic password'
Set-Location $before
$PSStyle.OutputRendering = 'Ansi'
$null = & "$root/settings-job/job.ps1"
Assert ($PSStyle.OutputRendering -eq 'Ansi') 'output rendering restored after the run'
Import-Csv "$repo/testing/DataAgent.Test/synthetic.csv" | Export-Csv $expected -NoTypeInformation
Assert ((Get-FileHash "$root/settings-feed/output.csv").Hash -eq (Get-FileHash $expected).Hash) 'settings path runs in the settings folder'
Assert ((Get-Content "$root/settings-feed/login.txt") -eq 'PSCredential|synthetic user|synthetic password|synthetic user') 'env: values, a login and a list resolve'
Assert (!(Test-Path "$root/settings-job/output.csv") -and !(Test-Path "$root/settings-job/*.log")) 'settings path keeps the job folder clean'
$settingsLog = Get-Content (Join-Path "$root/settings-feed" ('{0:yyyyMMdd}.log' -f (Get-Date))) -Raw
Assert ($settingsLog -match '\tEnd' -and $settingsLog -notmatch 'synthetic password') 'resolved secrets stay out of the log'
Assert ($settingsLog -notmatch "`e\[") 'log is plain text'
Assert ((Get-Content "$root/settings-feed/settings.json" -Raw) -match 'env:DATAAGENT_TEST_PASSWORD') 'settings file is never rewritten'
Remove-Item Env:DATAAGENT_TEST_PASSWORD
Refuses { & "$root/settings-job/job.ps1" } 'DATAAGENT_TEST_PASSWORD is not set'
Assert ((Get-Content (Join-Path "$root/settings-feed" ('{0:yyyyMMdd}.log' -f (Get-Date))) -Raw) -match 'DATAAGENT_TEST_PASSWORD is not set') 'an unset variable is logged by name'
Set-Location $before
$null = Invoke-DataAgent "$root/settings-feed/settings.json" -WhatIf
Assert ((Get-Location).Path -eq $before) 'WhatIf skips resolution'
$cfg = Config 'literal'; $cfg.fmt.args.Path = 'env-free.csv'; $cfg.src.args.Header = @('env:', 'user')
$null = Run 'literal' $cfg
Assert (Test-Path "$root/literal/env-free.csv") 'values without a variable name pass through'
$null = New-Item -ItemType Directory "$root/settings-feed/work"
$relative = Get-Content "$root/settings-feed/settings.json" -Raw | ConvertFrom-Json -AsHashtable
$relative.directory = 'work'; $relative.Remove('dst')
$relative | ConvertTo-Json -Depth 8 | Set-Content "$root/settings-feed/relative.json"
Set-Location $before
$null = Invoke-DataAgent "$root/settings-feed/relative.json"
Assert (Test-Path "$root/settings-feed/work/output.csv") 'a relative directory in a settings file is relative to the file'
$cfg = Config 'list'
$cfg.dst = @{ adapter = './dst.ps1'; args = @{ Credential = @{ username = 'env:DATAAGENT_TEST_USER'; password = 'literal' }; to = [Collections.Generic.List[object]]@('env:DATAAGENT_TEST_USER', 'second') } }
Copy-Item "$root/settings-feed/dst.ps1" "$root/list/dst.ps1"
$null = Run 'list' $cfg
Assert ((Get-Content "$root/list/login.txt") -eq 'PSCredential|synthetic user|literal|synthetic user;second') 'a list from a script caller resolves too'
Remove-Item Env:DATAAGENT_TEST_SOURCE, Env:DATAAGENT_TEST_USER

. "$PSScriptRoot/transfers.ps1"
. "$PSScriptRoot/sent.ps1"
. "$PSScriptRoot/sent-store.ps1"
if ($NoNetwork) { 'SKIP: sent-hang.ps1, it needs a loopback socket' } else { . "$PSScriptRoot/sent-hang.ps1" }
. "$PSScriptRoot/cosmos.ps1"
& "$PSScriptRoot/invoice-formats.ps1"
& "$PSScriptRoot/partner-options.ps1"

foreach ($package in @('DataAgent','testing/DataAgent.Test')) {
    $name = Split-Path $package -Leaf
    $manifest = Test-ModuleManifest "$repo/$package/$name.psd1"
    foreach ($file in $manifest.FileList) { Assert (Test-Path $file) "package includes $file" }
    $target = New-Item -ItemType Directory "$root/staged/$name" -Force
    Copy-Item "$repo/$package/*" $target.FullName -Recurse
}
Remove-Module DataAgent -Force
$env:PSModulePath = (@("$root/staged", "$root/modules", $priorModules) -join [IO.Path]::PathSeparator)
Import-Module DataAgent.Test -RequiredVersion 0.15.0
$result = @(Test-DataAgent)
Assert (@($result | Where-Object { $_ -is [IO.FileInfo] -and $_.Name -eq 'output.csv' }).Count -eq 1) 'staged optional test package exercises bundled formatter'
. "$PSScriptRoot/preview.ps1"
. "$PSScriptRoot/days.ps1"
$env:PSModulePath = $priorModules
Set-Location $before
"PASS: $checks checks; evidence: $root"
