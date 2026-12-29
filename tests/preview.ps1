# exercise the staged packages, not a copy of the routing logic
$cfg = Config 'job-preview'
$dir = $cfg.directory = Join-Path $root 'job-preview'
$cfg.dst = @(
    @{ adapter = './live.ps1'; args = @{} }
    @{ adapter = 'email'; args = @{ secret = 'env:DATAAGENT_UNUSED_PREVIEW_SECRET' } }
)
$cfg.sent = @{ key = 'Id'; keep_days = 2 }
'param($Data,$Options); throw "live destination"' | Set-Content "$dir/live.ps1"
'param($Data,$Options); $Options.Label | Add-Content target.txt' | Set-Content "$dir/test.ps1"
$null = New-Item -ItemType Directory "$dir/sent"
'1' | Set-Content ("$dir/sent/{0:yyyyMMdd}000000.txt" -f (Get-Date))
'2' | Set-Content "$dir/sent/20000101000000.txt"
'keep' | Set-Content "$dir/old.csv"
(Get-Item "$dir/old.csv").LastWriteTime = (Get-Date).AddDays(-90)
$null = Test-DataAgent -Config $cfg
Assert ((Get-FileHash "$dir/output.csv").Hash -eq (Get-FileHash "$root/native.csv").Hash) 'preview runs the real formatter without filtering sent rows'
Assert ((Test-Path "$dir/old.csv") -and !(Test-Path "$dir/target.txt")) 'preview skips purge and all destinations'
Assert ($cfg.dst.Count -eq 2 -and $cfg.sent.key -eq 'Id') 'preview keeps the caller config'

$cfg.directory = 'job-preview'
$cfg | ConvertTo-Json -Depth 8 | Set-Content "$root/job.json"
@{
    qa = @{ adapter = './test.ps1'; args = @{ Label = 'qa' } }
    unused = @{ adapter = './live.ps1'; args = @{} }
    multiple = @(@{ adapter = './live.ps1' }, @{ adapter = './live.ps1' })
} | ConvertTo-Json -Depth 8 | Set-Content "$dir/test-targets.json"
$null = Test-DataAgent -Config "$root/job.json" -Target qa
Assert ((Get-Content "$dir/target.txt" -Raw).Trim() -eq 'qa') 'only the named test destination runs once'
Assert ((Get-ChildItem "$dir/sent").Count -eq 2 -and (Test-Path "$dir/sent/20000101000000.txt")) 'test delivery neither prunes nor writes receipts'
Refuses { Test-DataAgent -Config "$root/job.json" -Target missing } 'unknown test target'
Refuses { Test-DataAgent -Config "$root/job.json" -Target multiple } 'unknown test target'
Assert (@(Get-Content "$dir/target.txt").Count -eq 1) 'an unknown target cannot fall back'
# a list has no names, so a number must not pick from it, and a map inside a list is still a list
$named = Get-Content "$dir/test-targets.json" -Raw
Remove-Item "$dir/output.csv"
foreach ($list in '[{"adapter":"./test.ps1","args":{"Label":"a"}},{"adapter":"./test.ps1","args":{"Label":"b"}}]', "[$named]") {
    $list | Set-Content "$dir/test-targets.json"
    foreach ($name in '0', '-1', '1', 'qa') { Refuses { Test-DataAgent -Config "$root/job.json" -Target $name } 'unknown test target' }
}
$named | Set-Content "$dir/test-targets.json"
Refuses { Test-DataAgent -Config "$root/job.json" -Target 0 } 'unknown test target'
Assert (!(Test-Path "$dir/output.csv") -and @(Get-Content "$dir/target.txt").Count -eq 1) 'a list of targets runs no source and sends nothing'
$cfg.directory = $dir
$cfg.src.args.LiteralPath = "$dir/empty.csv"
'Id,Description,Quantity' | Set-Content "$dir/empty.csv"
$log = Test-DataAgent -Config $cfg -Target qa
Assert (($log -match 'No data available') -and @(Get-Content "$dir/target.txt").Count -eq 1) 'empty input does not send a stale file'
