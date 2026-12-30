param([string[]] $Data, [hashtable] $Options)
if ($Data.Count -ne 1) { throw 'email requires one file; multiple attachments are not supported' }
Import-Module Send-FileViaEmail -RequiredVersion 2.1.0.0 -ErrorAction Stop
# the helper logs in and sends in one call. a web error names the address it was calling, and a login that failed posted no message
try { Send-FileViaEmail -file $Data[0] @Options }
catch { if ($_.TargetObject.RequestUri.Host -eq 'login.microsoftonline.com') { $_.Exception.Data['NothingSent'] = $true }; throw }
