Import-Module DataAgent -RequiredVersion 0.15.0 -ErrorAction Stop
Invoke-DataAgent "$PSScriptRoot/settings.json"
