# sent.adapter: the list lives in a store. first the runner's side over a store of json files, then the
# built-in cosmos store over stubbed web calls.
$dst = 'param($Data,$Options); if (Test-Path fail.flag) { try { throw "send refused" } catch { if (Test-Path nothing.flag) { $_.Exception.Data["NothingSent"] = $true }; throw } }; if (Test-Path die.flag) { Remove-Item store-up.flag }; Get-Content $Data -Raw | Add-Content sends.txt'
$store = @'
param($Phase,$Record,$Options)
if (!(Test-Path store-up.flag)) { throw "store is down" }
if ($Phase -eq 'read') { Get-ChildItem record-*.json | ForEach-Object { Get-Content $_ -Raw | ConvertFrom-Json } | Where-Object status -ne settled; return }
if ($Phase -eq 'sending') { $Record.id = "{0:d3}" -f @(Get-ChildItem record-*.json).Count }
$Record.status = $Phase
$Record | ConvertTo-Json -Depth 6 | Set-Content "record-$($Record.id).json"
'@
function StoreConfig($Name) {
    $c = Config $Name
    $dst | Set-Content "$root/$Name/dst.ps1"; $store | Set-Content "$root/$Name/store.ps1"; '' | Set-Content "$root/$Name/store-up.flag"
    'Id,Line,Text', '1,1,one', '1,2,two', '2,1,three' | Set-Content "$root/$Name/in.csv"
    $c.src.args.LiteralPath = "$root/$Name/in.csv"
    $c.purgefiles = '*.log'
    $c.dst = @{ adapter = './dst.ps1'; args = @{} }
    $c.sent = @{ adapter = './store.ps1'; key = @('Id', 'Line'); drop = @('Line'); fields = @{ order = 'Id' } }
    $c
}
function Records($Name) { @(Get-ChildItem "$root/$Name/record-*.json" | ForEach-Object { Get-Content $_ -Raw | ConvertFrom-Json }) }
function Sent($Name) { "$(Get-Content "$root/$Name/sends.txt" -Raw -ErrorAction Ignore)" -replace '\r' }

$cfg = StoreConfig 'store'
$null = Run 'store' $cfg
$r = @(Records 'store')
Assert ($r.Count -eq 1 -and $r[0].status -eq 'sent' -and ($r[0].rows.key -join ' ') -eq '1,1 1,2 2,1' -and $r[0].rows[2].order -eq '2') 'store: one record per run, with every key and the named fields'
Assert ((Sent 'store') -like "`"Id`",`"Text`"`n*" -and !(Test-Path "$root/store/sent")) 'store: a key column can stay out of the file, and no receipt file is written'
$log = Run 'store' $cfg
Assert (@(Records 'store').Count -eq 1 -and ($log -match 'No data available')) 'store: a second run sends nothing and records nothing'
'Id,Line,Text', '1,1,one', '1,2,TWO', '2,1,three', '3,1,four' | Set-Content "$root/store/in.csv"
$log = Run 'store' $cfg
Assert ((@(Records 'store')[1].rows.key -join ' ') -eq '3,1' -and ($log -match 'Changed since sent: 1,2$')) 'store: a new row goes, a changed one is only reported'
$cfg.sent.filter = $false
$null = Run 'store' $cfg
Assert (@(@(Records 'store')[2].rows).Count -eq 4) 'store: filter false sends every row again and still records it'

# one key over several rows is one entry, and neither their order nor an ignored column is a change
$cfg = StoreConfig 'store-lines'
$cfg.sent.key = 'Id'; $cfg.sent.ignore = 'Run'
'Id,Line,Text,Run', '1,1,one,a', '1,2,two,a', '2,1,three,a' | Set-Content "$root/store-lines/in.csv"
$null = Run 'store-lines' $cfg
Assert ((@(Records 'store-lines')[0].rows.key -join ' ') -eq '1 2') 'store: one entry for a key with two rows'
'Id,Line,Text,Run', '1,2,two,b', '1,1,one,b', '2,1,three,b' | Set-Content "$root/store-lines/in.csv"
Assert (!((Run 'store-lines' $cfg) -match 'Changed since sent')) 'store: row order and an ignored column are no change'
'Id,Line,Text,Run', '1,2,two,b', '2,1,three,b' | Set-Content "$root/store-lines/in.csv"
Assert ((Run 'store-lines' $cfg) -match 'Changed since sent: 1$') 'store: a row gone from under a key is a change'

# only a destination that knows nothing went marks failed, and those rows go again
$cfg = StoreConfig 'store-fail'
'' | Set-Content "$root/store-fail/fail.flag"; '' | Set-Content "$root/store-fail/nothing.flag"
Refuses { Run 'store-fail' $cfg } 'send refused'
Assert (@(Records 'store-fail')[0].status -eq 'failed' -and @(Records 'store-fail')[0].error -match 'send refused') 'store: nothing sent is marked failed, with the error'
Remove-Item "$root/store-fail/fail.flag"; '' | Set-Content "$root/store-fail/die.flag"
Refuses { Run 'store-fail' $cfg } 'the file was sent, but its record 001 may still say sending: store is down'
Assert ((@(Records 'store-fail').status -join ' ') -eq 'failed sending' -and (Sent 'store-fail') -match 'three') 'store: failed rows went again, and a file that went out unmarked is left on sending'
Remove-Item "$root/store-fail/die.flag"; '' | Set-Content "$root/store-fail/store-up.flag"
$once = Sent 'store-fail'
Refuses { Run 'store-fail' $cfg } 'may or may not have been sent: 1,1 1,2 2,1'
Assert ((Sent 'store-fail') -eq $once) 'store: held rows alone send nothing, and the run fails'
'Id,Line,Text', '9,1,new' | Set-Content "$root/store-fail/in.csv"
Refuses { Run 'store-fail' $cfg } 'may or may not have been sent'
Assert ((@(Records 'store-fail')[-1].rows.key -join ' ') -eq '9,1' -and @(Records 'store-fail')[-1].status -eq 'sent') 'store: the rest goes, and a held row still fails the run after it left the data'
'Id,Line,Text' | Set-Content "$root/store-fail/in.csv"
Refuses { Run 'store-fail' $cfg } 'may or may not have been sent'
'Id,Line,Text', '1,1,one', '1,2,two', '2,1,three' | Set-Content "$root/store-fail/in.csv"
$cfg.sent.filter = $false; $null = Run 'store-fail' $cfg; $cfg.sent.filter = $true
$log = Run 'store-fail' $cfg
Assert ($log -match 'No data available' -and (@(Records 'store-fail').status -join ' ') -eq 'settled settled sent sent') 'store: a resend that went closes the open records'

# failed rows the source no longer returns are still owed
$cfg = StoreConfig 'store-owed'
'' | Set-Content "$root/store-owed/fail.flag"; '' | Set-Content "$root/store-owed/nothing.flag"
Refuses { Run 'store-owed' $cfg } 'send refused'
Remove-Item "$root/store-owed/fail.flag"
'Id,Line,Text', '1,1,one', '9,1,new' | Set-Content "$root/store-owed/in.csv"
Refuses { Run 'store-owed' $cfg } 'failed and not sent since: 1,2 2,1$'
Assert ((@(Records 'store-owed')[-1].rows.key -join ' ') -eq '1,1 9,1') 'store: a failed row goes when the source has it, the others stay owed'
$c = @{} + $cfg; $c.Remove('dst')
$null = Run 'store-owed' $c
Assert ((@(Records 'store-owed').status -join ' ') -eq 'failed sent') 'store: a format-only run neither fails on open records nor writes to them'
$one = Get-Content "$root/store-owed/record-000.json" -Raw | ConvertFrom-Json; $one.status = 'settled'
$one | ConvertTo-Json -Depth 6 | Set-Content "$root/store-owed/record-000.json"
Assert ((Run 'store-owed' $cfg) -match 'No data available') 'store: a record a person settled is closed'
$cfg = StoreConfig 'store-throw'
'' | Set-Content "$root/store-throw/fail.flag"
Refuses { Run 'store-throw' $cfg } 'send refused'
Assert (@(Records 'store-throw')[0].status -eq 'sending') 'store: any other failed send stays on sending'

# sent, then a resend that failed: the resend goes next run, once. after a run that died it stays held
foreach ($last in 'failed', 'sending') {
    $name = "store-resend-$last"
    $cfg = StoreConfig $name
    $null = Run $name $cfg
    if ($last -eq 'sending') {
        $died = Get-Content "$root/$name/record-000.json" -Raw | ConvertFrom-Json; $died.id = '001'; $died.status = 'sending'
        $died | ConvertTo-Json -Depth 6 | Set-Content "$root/$name/record-001.json"
    }
    $cfg.sent.filter = $false; '' | Set-Content "$root/$name/fail.flag"; '' | Set-Content "$root/$name/nothing.flag"
    Refuses { Run $name $cfg } 'send refused'
    $cfg.sent.filter = $true; Remove-Item "$root/$name/fail.flag"
    if ($last -eq 'failed') {
        $null = Run $name $cfg
        $log = Run $name $cfg
        Assert (([regex]::Matches((Sent $name), 'three')).Count -eq 2 -and ($log -match 'No data available') -and (@(Records $name).status -join ' ') -eq 'sent settled sent') 'store: a failed resend goes next run, once, and is closed after'
    } else {
        Refuses { Run $name $cfg } 'may or may not have been sent: 1,1 1,2 2,1'
        Assert (([regex]::Matches((Sent $name), 'three')).Count -eq 1) 'store: a failed resend never frees a key that may have gone'
    }
}

# hold false: whatever failed goes again on the next run, and nobody has to settle anything
$cfg = StoreConfig 'store-free'
$cfg.sent.hold = $false
'' | Set-Content "$root/store-free/fail.flag"
Refuses { Run 'store-free' $cfg } 'send refused'
Assert (@(Records 'store-free')[0].status -eq 'failed' -and @(Records 'store-free')[0].error -match 'send refused') 'store hold false: any failed send is marked failed, with the error'
Remove-Item "$root/store-free/fail.flag"
$null = Run 'store-free' $cfg
Assert (([regex]::Matches((Sent 'store-free'), 'three')).Count -eq 1 -and (@(Records 'store-free').status -join ' ') -eq 'settled sent') 'store hold false: it goes on the next run, which is green and closes the failed one'
Assert ((Run 'store-free' $cfg) -match 'No data available') 'store hold false: and then it is not sent a third time'
# the run was killed in the send, or the file went and the list was down after it
$died = Get-Content "$root/store-free/record-001.json" -Raw | ConvertFrom-Json; $died.status = 'sending'
$died | ConvertTo-Json -Depth 6 | Set-Content "$root/store-free/record-001.json"
$null = Run 'store-free' $cfg
Assert (([regex]::Matches((Sent 'store-free'), 'three')).Count -eq 2 -and (@(Records 'store-free').status -join ' ') -eq 'settled settled sent') 'store hold false: a run that died goes again, and stays green'
# rows the source no longer has don't keep it red
$died = Get-Content "$root/store-free/record-002.json" -Raw | ConvertFrom-Json; $died.status = 'sending'
$died | ConvertTo-Json -Depth 6 | Set-Content "$root/store-free/record-002.json"
'Id,Line,Text', '1,1,one', '9,1,new' | Set-Content "$root/store-free/in.csv"
$log = Run 'store-free' $cfg
Assert ((@(Records 'store-free')[-1].rows.key -join ' ') -eq '1,1 9,1' -and ($log -match 'not in the data any more: 1,2 2,1$') -and @(Records 'store-free')[-2].status -eq 'settled') 'store hold false: what is gone from the source is named once and closed'
'Id,Line,Text' | Set-Content "$root/store-free/in.csv"
$died = Get-Content "$root/store-free/record-003.json" -Raw | ConvertFrom-Json; $died.status = 'failed'
$died | ConvertTo-Json -Depth 6 | Set-Content "$root/store-free/record-003.json"
Assert ((Run 'store-free' $cfg) -match 'No data available' -and @(Records 'store-free')[-1].status -eq 'settled') 'store hold false: the same when the source has nothing at all'
# two bad days in a row: the first one is not closed before something went
$cfg = StoreConfig 'store-free-twice'; $cfg.sent.hold = $false
'' | Set-Content "$root/store-free-twice/fail.flag"
foreach ($day in 1, 2) { Refuses { Run 'store-free-twice' $cfg } 'send refused' }
Remove-Item "$root/store-free-twice/fail.flag"
$null = Run 'store-free-twice' $cfg
Assert (([regex]::Matches((Sent 'store-free-twice'), 'three')).Count -eq 1 -and (@(Records 'store-free-twice').status -join ' ') -eq 'settled settled sent') 'store hold false: two bad days, one file after'
# sent, and then a resend of it failed
$cfg = StoreConfig 'store-free-resend'; $cfg.sent.hold = $false
$null = Run 'store-free-resend' $cfg
$cfg.sent.filter = $false; '' | Set-Content "$root/store-free-resend/fail.flag"
Refuses { Run 'store-free-resend' $cfg } 'send refused'
$cfg.sent.filter = $true; Remove-Item "$root/store-free-resend/fail.flag"
$null = Run 'store-free-resend' $cfg
Assert (([regex]::Matches((Sent 'store-free-resend'), 'three')).Count -eq 2 -and (@(Records 'store-free-resend').status -join ' ') -eq 'sent settled sent') 'store hold false: a failed resend goes on the next run'
# a store script that prints something: that is not a record, and each one is settled once
$cfg = StoreConfig 'store-free-prints'; $cfg.sent.hold = $false
($store -replace '(?m)^\$Record\.status = \$Phase$', '$Record.status = $Phase; if ($Phase -eq "settled") { Add-Content settles.txt "[$($Record.id)]"; "write confirmed" }') | Set-Content "$root/store-free-prints/store.ps1"
$null = Run 'store-free-prints' $cfg
$bad = Get-Content "$root/store-free-prints/record-000.json" -Raw | ConvertFrom-Json; $bad.status = 'failed'
$bad | ConvertTo-Json -Depth 6 | Set-Content "$root/store-free-prints/record-000.json"
$bad.id = '001'; $bad.status = 'sent'; $bad | ConvertTo-Json -Depth 6 | Set-Content "$root/store-free-prints/record-001.json"
$null = Run 'store-free-prints' $cfg
Assert ((@(Get-Content "$root/store-free-prints/settles.txt") -join ' ') -eq '[000]' -and (@(Records 'store-free-prints').status -join ' ') -eq 'settled sent') 'store hold false: a store that prints settles each record once'
# the list is still needed: without it every row would go
$cfg = StoreConfig 'store-free-down'; $cfg.sent.hold = $false
Remove-Item "$root/store-free-down/store-up.flag"
Refuses { Run 'store-free-down' $cfg } 'store is down'
Assert (!(Test-Path "$root/store-free-down/sends.txt")) 'store hold false: no list, still no send'

# settings that would send twice are refused before the source runs
$cfg = StoreConfig 'store-refused'
foreach ($name in 'key', 'Hash') { $cfg.sent.fields = @{ $name = 'Line' }; Refuses { Run 'store-refused' $cfg } "cannot use the name '$name'" }
$cfg.sent.Remove('fields'); $cfg.sent.required = $false
Refuses { Run 'store-refused' $cfg } 'needs sent.filter false'
Assert (!(Test-Path "$root/store-refused/sends.txt")) 'store: refused settings send nothing'

# an unreachable store stops the file, unless the list is only being filled
$cfg = StoreConfig 'store-down'
Remove-Item "$root/store-down/store-up.flag"
Refuses { Run 'store-down' $cfg } 'store is down'
Assert (!(Test-Path "$root/store-down/sends.txt")) 'store: no list, no send'
$cfg.sent.filter = $false; $cfg.sent.required = $false
Refuses { Run 'store-down' $cfg } 'the file was sent, but not recorded: store is down'
Assert ((Sent 'store-down') -match 'three') 'store: required false sends the file and still fails the run'
$cfg = StoreConfig 'store-format'; $cfg.Remove('dst')
$null = Run 'store-format' $cfg
Assert ((Test-Path "$root/store-format/output.csv") -and !(Records 'store-format')) 'store: a format-only run records nothing'

# the built-in: tokens, the copy before the record, one document that is written twice, and paged reads
$global:calls = [Collections.Generic.List[object]]::new()
$global:documents = @()
function global:Invoke-RestMethod {
    param($Method, $Uri, $Headers, $Body, $ConnectionTimeoutSeconds, $OperationTimeoutSeconds)
    $global:calls.Add(@{ kind = 'token'; limits = "$ConnectionTimeoutSeconds $OperationTimeoutSeconds"; Uri = "$Uri"; Headers = $Headers; Body = $Body })
    if ("$Uri" -like 'https://github.invalid/*') { return @{ value = 'github-token' } }
    @{ access_token = "token for $($Body.scope)" }
}
function global:Invoke-WebRequest {
    param($Method, $Uri, $Headers, $Body, $ContentType, $InFile, $MaximumRetryCount, $RetryIntervalSec, $ConnectionTimeoutSeconds, $OperationTimeoutSeconds)
    $global:calls.Add(@{ limits = "$ConnectionTimeoutSeconds $OperationTimeoutSeconds"; kind = if ($InFile) { 'blob' } else { 'cosmos' }; Method = $Method; Uri = "$Uri"; Headers = $Headers.Clone(); Body = $Body })
    # answers a query the way the container would: by status and by date, one document to a page
    $found = @(if ($Headers['x-ms-documentdb-isquery']) {
        $asked = $Body | ConvertFrom-Json -DateKind String
        $since = "$(($asked.parameters | Where-Object name -eq '@since').value)"
        $global:documents | Where-Object { $asked.query -match "`"$($_.status)`"" -and [string]::CompareOrdinal($_.at, $since) -ge 0 }
    })
    $page = [int]"0$($Headers['x-ms-continuation'])"
    [pscustomobject]@{ Content = (@{ Documents = @($found | Select-Object -Skip $page -First 1) } | ConvertTo-Json -Depth 6 -Compress); Headers = @{ 'x-ms-continuation' = if ($found.Count -gt $page + 1) { "$($page + 1)" } } }
}
function Ago([int] $Days) { [DateTime]::UtcNow.AddDays(-$Days).ToString('o') }
function Document($Id, $Status, $Days, [string[]] $Keys) { @{ id = $Id; feed = 'demo'; status = $Status; at = Ago $Days; rows = @($Keys | ForEach-Object { @{ key = $_; hash = 'x' } }) } }
try {
    $env:ACTIONS_ID_TOKEN_REQUEST_URL = 'https://github.invalid/token?v=1'; $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN = 'ask'; $env:GITHUB_RUN_ID = '77'
    $global:documents = @((Document 'a' 'sent' 3 '1,1'), (Document 'b' 'sent' 2 '1,2'), (Document 'old' 'sent' 40 '2,1'))
    $cfg = StoreConfig 'store-cosmos'
    $cfg.sent.adapter = 'cosmos'
    $cfg.sent.args = @{ TenantId = 'tenant'; ClientId = 'client'; Endpoint = 'https://synthetic.documents.invalid/'; Database = 'feeds'; Container = 'sent'; Blob = 'https://synthetic.blob.invalid/sent'; Feed = 'demo'; Days = 14 }
    $null = Run 'store-cosmos' $cfg
    $cosmos = @($global:calls | Where-Object kind -eq cosmos); $blob = @($global:calls | Where-Object kind -eq blob)
    $first = $cosmos[-2].Body | ConvertFrom-Json; $last = $cosmos[-1].Body | ConvertFrom-Json
    Assert ($cosmos.Count -eq 5 -and $cosmos[2].Headers['x-ms-continuation'] -eq '1' -and ($first.rows.key -join ' ') -eq '2,1') 'store cosmos: every page inside Days is read, only the row on none of them goes'
    Assert ($first.status -eq 'sending' -and $last.status -eq 'sent' -and $first.id -eq $last.id -and $last.run -eq '77' -and $cosmos[-1].Headers['x-ms-documentdb-is-upsert'] -eq 'True') 'store cosmos: one document, sending and then sent'
    Assert ($cosmos[0].Uri -eq 'https://synthetic.documents.invalid/dbs/feeds/colls/sent/docs' -and $cosmos[0].Headers['x-ms-documentdb-partitionkey'] -eq '["demo"]') 'store cosmos: one container, the feed is the partition'
    Assert ([Uri]::UnescapeDataString($cosmos[0].Headers.Authorization) -eq 'type=aad&ver=1.0&sig=token for https://synthetic.documents.invalid/.default') 'store cosmos: an entra token, no account key'
    Assert ($blob.Count -eq 1 -and $blob[0].Uri -eq "https://synthetic.blob.invalid/sent/$($last.blobs[0])" -and $blob[0].Headers.Authorization -eq 'Bearer token for https://storage.azure.com/.default') 'store cosmos: the file is copied where the record says'
    Assert ($global:calls.IndexOf($blob[0]) -lt $global:calls.IndexOf($cosmos[-2])) 'store cosmos: the copy is there before the record names it'
    $trade = @($global:calls | Where-Object { $_.kind -eq 'token' -and $_.Uri -like '*login.microsoftonline.com/tenant/*' })[0]
    Assert ($trade.Body.client_assertion -eq 'github-token' -and $global:calls[0].Uri -eq 'https://github.invalid/token?v=1&audience=api://AzureADTokenExchange') 'store cosmos: the github token is what is traded'

    Assert (!($global:calls.limits -ne '60 60')) 'store cosmos: every call has a limit'
    foreach ($case in @('0', '60'), @(' ', '60'), @('0.1', '60'), @(0, '60'), @(-1, '60'), @('7', '7')) {
        $cfg.sent.args.Timeout = $case[0]; $global:calls.Clear(); $global:documents = @()
        $null = Run 'store-cosmos' $cfg
        Assert ($global:calls.Count -and !($global:calls.limits -ne "$($case[1]) $($case[1])")) "store cosmos: Timeout '$($case[0])' waits $($case[1])"
    }
    $cfg.sent.args.Remove('Timeout')

    # past Days: a send after an open record is still seen, so what went does not go again
    function Written { @($global:calls | Where-Object { $_.kind -eq 'cosmos' -and !$_.Headers['x-ms-documentdb-isquery'] } | ForEach-Object { $_.Body | ConvertFrom-Json }) }
    $global:documents = @((Document 'open' 'failed' 40 '1,1', '1,2'), (Document 'later' 'sent' 30 '1,1'))
    $global:calls.Clear()
    'Id,Line,Text', '1,1,one', '1,2,two' | Set-Content "$root/store-cosmos/in.csv"
    $null = Run 'store-cosmos' $cfg
    Assert (((Written)[-1].rows.key -join ' ') -eq '1,2' -and !(@(Written).id -contains 'open')) 'store cosmos: partly settled and past Days, only the key that never went goes'
    $global:documents = @((Document 'open' 'sending' 40 '1,1', '1,2'), (Document 'later' 'sent' 30 '1,1'))
    $global:calls.Clear()
    Refuses { Run 'store-cosmos' $cfg } 'may or may not have been sent: 1,2$'
    Assert (!(Written)) 'store cosmos: the same for a run that died, the one still unknown is held'
    $global:documents = @((Document 'open' 'sending' 40 '1,1', '1,2'), (Document 'later' 'sent' 30 '1,1', '1,2'))
    $global:calls.Clear()
    $log = Run 'store-cosmos' $cfg
    Assert ((@(Written).status -join ' ') -eq 'settled' -and @(Written)[0].id -eq 'open' -and ($log -match 'No data available')) 'store cosmos: all gone since, the open record is closed under its own id'
    foreach ($days in $null, 0, -1) {
        $cfg.sent.args.Days = $days; $global:calls.Clear()
        Refuses { Run 'store-cosmos' $cfg } 'needs Days'
        Assert (!$global:calls.Count) 'store cosmos: no Days, no call and no send'
    }
} finally {
    Remove-Item function:Invoke-RestMethod, function:Invoke-WebRequest, variable:global:calls, variable:global:documents
    Remove-Item Env:ACTIONS_ID_TOKEN_REQUEST_URL, Env:ACTIONS_ID_TOKEN_REQUEST_TOKEN, Env:GITHUB_RUN_ID
}
