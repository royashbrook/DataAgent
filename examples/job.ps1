Import-Module DataAgent -RequiredVersion 0.13.1 -ErrorAction Stop
Invoke-DataAgent "$PSScriptRoot/settings.json"
