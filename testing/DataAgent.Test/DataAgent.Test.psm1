function Test-DataAgent {
    [CmdletBinding(DefaultParameterSetName='Fixture')]
    param(
        [Parameter(ParameterSetName='Fixture', Position=0)] [string] $FixturePath = "$PSScriptRoot/synthetic.csv",
        [Parameter(ParameterSetName='Job', Mandatory)] $Config,
        [Parameter(ParameterSetName='Job')] [ValidateNotNullOrEmpty()] [string] $Target
    )
    if ($PSCmdlet.ParameterSetName -eq 'Job') {
        $ErrorActionPreference = 'Stop'
        $directory = $MyInvocation.PSScriptRoot
        if ($Config -is [string]) {
            $file = Get-Item -LiteralPath $Config
            $Config = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -AsHashtable
            $directory = $file.DirectoryName
            if ($Config.directory) { $directory = [IO.Path]::GetFullPath($Config.directory, $directory) }
        } elseif ($Config.directory) { $directory = $Config.directory }
        if (!$directory) { $directory = (Get-Location).Path }

        # select the work, never the live routes, cleanup or sent receipts
        $job = @{ directory = $directory; src = $Config.src; fmt = $Config.fmt; file_format = $Config.file_format }
        if ($Target) {
            $targets = Get-Content -LiteralPath (Join-Path $directory 'test-targets.json') -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
            # names only: a list would take a number as the target
            if ($targets -isnot [Collections.IDictionary] -or !$targets.Contains($Target)) { throw "unknown test target: $Target" }
            if ($targets[$Target] -isnot [Collections.IDictionary] -or !$targets[$Target].adapter) { throw "unknown test target: $Target" }
            $job.dst = $targets[$Target]
        }
        Invoke-DataAgent $job
        return
    }
    $directory = [IO.Directory]::CreateTempSubdirectory('dataagent-test-').FullName
    $cfg = @{
        src = @{ adapter = 'csv'; args = @{ LiteralPath = (Resolve-Path -LiteralPath $FixturePath).ProviderPath } }
        fmt = @{ adapter = 'csv'; args = @{ Path = 'output.csv' } }
    }
    'param($Config); Invoke-DataAgent $Config' | Set-Content "$directory/job.ps1"
    & "$directory/job.ps1" $cfg
    Get-Item "$directory/output.csv"
}
Export-ModuleMember -Function Test-DataAgent
