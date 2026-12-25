Import-Module DataAgent -RequiredVersion 0.13.0 -ErrorAction Stop
Invoke-DataAgent "$PSScriptRoot/settings.json"
