# a service that takes the connection and never answers, with the real web commands. it needs a loopback socket, so
# acceptance.ps1 -NoNetwork leaves it out
# a stub that was not cleaned up would answer here, and this would pass without a socket
Assert ((Get-Command Invoke-RestMethod).CommandType -eq 'Cmdlet' -and (Get-Command Invoke-WebRequest).CommandType -eq 'Cmdlet') 'store cosmos: the real web commands are back'
$cfg = StoreConfig 'store-hang'
$silent = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $silent.Start()
try {
    $env:ACTIONS_ID_TOKEN_REQUEST_URL = "http://127.0.0.1:$($silent.LocalEndpoint.Port)/token?v=1"; $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN = 'ask'
    $cfg.sent.adapter = 'cosmos'; $cfg.sent.filter = $false; $cfg.sent.required = $false
    $cfg.sent.args = @{ TenantId = 'tenant'; ClientId = 'client'; Endpoint = 'https://synthetic.documents.invalid/'; Database = 'feeds'; Container = 'sent'; Blob = 'https://synthetic.blob.invalid/sent'; Feed = 'demo'; Days = 14; Timeout = '2' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Refuses { Run 'store-hang' $cfg } 'the file was sent, but not recorded: .*Timeout of 2 seconds'
    Assert ($clock.Elapsed.TotalSeconds -lt 30 -and (Sent 'store-hang') -match 'three') 'store cosmos: a service that never answers does not hold the file'
    Assert ($silent.Pending()) 'store cosmos: the request got to the service'
    $caller = $silent.AcceptTcpClient()
    try { $asked = [IO.StreamReader]::new($caller.GetStream()).ReadLine() } finally { $caller.Dispose() }
    Assert ($asked -like 'GET /token?v=1&audience=*') 'store cosmos: and it was the token request that waited'
} finally { $silent.Stop(); Remove-Item Env:ACTIONS_ID_TOKEN_REQUEST_URL, Env:ACTIONS_ID_TOKEN_REQUEST_TOKEN }
