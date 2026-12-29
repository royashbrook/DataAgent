Import-Module DataAgent -RequiredVersion 0.14.0 -ErrorAction Stop
Invoke-DataAgent "$PSScriptRoot/settings.json"
