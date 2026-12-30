Import-Module DataAgent -RequiredVersion 0.14.1 -ErrorAction Stop
Invoke-DataAgent "$PSScriptRoot/settings.json"
