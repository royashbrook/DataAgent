$cfg = Config 'days'
Import-Module "$root/modules/SqlServer/SqlServer.psd1" -Force
Assert ((Get-Module SqlServer).ModuleBase -eq (Join-Path $root 'modules/SqlServer')) 'staged SQL preview uses the local stub'
$cfg.directory = Join-Path $root 'days'
$cfg.src = @{ adapter = 'sql'; args = @{
    ConnectionString = 'synthetic connection'; InputFile = "$repo/testing/DataAgent.Test/synthetic.csv"
    Variable = @('Region=west', 'FromDay=auto', 'UntilDay=auto')
} }
$cfg.dst = @{ adapter = './live.ps1' }
'param($Data,$Options); throw "live destination"' | Set-Content "$root/days/live.ps1"
function Variables { (& (Get-Module -All SqlServer) { $script:seen.Variable }) -join ',' }
$null = Test-DataAgent -Config $cfg -Day 20240229
Assert ((Variables) -eq 'Region=west,FromDay=20240229,UntilDay=20240301') 'one leap day, next day exclusive'
$cfg | ConvertTo-Json -Depth 8 | Set-Content "$root/days/job.json"
$null = Test-DataAgent -Config "$root/days/job.json" -Day 20261230 -Through 20261231
Assert ((Variables) -eq 'Region=west,FromDay=20261230,UntilDay=20270101') 'inclusive last day across a year'
$null = Test-DataAgent -Config $cfg
Assert ((Variables) -eq 'Region=west,FromDay=auto,UntilDay=auto') 'no dates keeps original variables and caller'
Refuses { Test-DataAgent -Config $cfg -Day 20260229 } 'ParseExact'
Refuses { Test-DataAgent -Config $cfg -Day '20261223;bad' } 'ParseExact'
Refuses { Test-DataAgent -Config $cfg -Day 20260102 -Through 20260101 } 'before'
Refuses { Test-DataAgent -Config $cfg -Through 20260101 } 'requires'
Refuses { Test-DataAgent -Config $cfg -Day '' } 'empty'
Refuses { Test-DataAgent -Config $cfg -Day 20261223 -Through '' } 'empty'
$cfg.src.args.Variable = @('Region=west')
Refuses { Test-DataAgent -Config $cfg -Day 20260101 } 'FromDay'
$cfg.src.args.Variable = @('FromDay=auto')
Refuses { Test-DataAgent -Config $cfg -Day 20260101 } 'UntilDay'
$cfg.src.args.Variable = @('FromDay=auto','UntilDay=auto')
$cfg.src.args.DisableVariables = $true
Refuses { Test-DataAgent -Config $cfg -Day 20260101 } 'variables enabled'
$cfg.src.args.Remove('DisableVariables')
$cfg.src.args.Variable = @('FromDay=auto','FromDay=auto','UntilDay=auto')
Refuses { Test-DataAgent -Config $cfg -Day 20260101 } 'FromDay'
# a value from the environment is filled in after the check, so it could set the day again
$env:DATAAGENT_TEST_EXTRA = 'FromDay=20260101'
try {
    foreach ($extra in 'env:DATAAGENT_TEST_EXTRA', ' FromDay = 20260101', @('A=1', 'FromDay=20260101'), 0, $false, $null) {
        $cfg.src.args.Variable = @('Region=trap', 'FromDay=auto', 'UntilDay=auto') + , $extra
        Refuses { Test-DataAgent -Config $cfg -Day 20260101 } $(if ("$extra" -like ' *') { 'FromDay' } else { 'plain' })
    }
    $cfg.src.args.Variable = 'env:DATAAGENT_TEST_EXTRA'
    Refuses { Test-DataAgent -Config $cfg -Day 20260101 } 'plain'
    Assert ((Variables) -notmatch 'trap') 'a refused day never reaches the query'
    $cfg.src.args.Variable = @('env:DATAAGENT_TEST_EXTRA')
    $null = Test-DataAgent -Config $cfg
    Assert ((Variables) -eq 'FromDay=20260101') 'without a day an env variable still works'
    $cfg.src.args.Variable = @('Region=west', 'FromDay=auto', 'UntilDay=auto')
    $null = Test-DataAgent -Config $cfg
} finally { $env:DATAAGENT_TEST_EXTRA = $null }
$cfg.src.adapter = 'csv'
Refuses { Test-DataAgent -Config $cfg -Day 20260101 } 'sql'
Assert ((Variables) -eq 'Region=west,FromDay=auto,UntilDay=auto') 'bad dates or unsupported jobs never query'
