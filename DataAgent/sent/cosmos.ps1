#requires -Version 7.5
param([string] $Phase, $Record, [hashtable] $Options)
# what was sent, one cosmos document per run and the file itself in blob storage. no key: the job's github
# token is traded for an entra one, so who may write is the federated credential's subject
# powershell waits forever by default, and a store that hangs would hold the file
# cast before the test: a '0' from an env: value is a true string, and 0 means forever
$limit = [int]$Options.Timeout; if ($limit -lt 1) { $limit = 60 }
$wait = @{ ConnectionTimeoutSeconds = $limit; OperationTimeoutSeconds = $limit }
function Get-Token([string] $Scope) {
    $ask = @{ Uri = "$env:ACTIONS_ID_TOKEN_REQUEST_URL&audience=api://AzureADTokenExchange"; Headers = @{ Authorization = "Bearer $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN" } }
    $body = @{
        client_id = $Options.ClientId; scope = $Scope; grant_type = 'client_credentials'; client_assertion = (Invoke-RestMethod @ask @wait).value
        client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
    }
    (Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$($Options.TenantId)/oauth2/v2.0/token" -Body $body @wait).access_token
}
$endpoint = $Options.Endpoint.TrimEnd('/')
function Send-Cosmos([string] $Body, [string] $ContentType, [hashtable] $Extra) {
    $headers = @{
        Authorization = [Uri]::EscapeDataString("type=aad&ver=1.0&sig=$(Get-Token "$endpoint/.default")")
        'x-ms-date' = [DateTime]::UtcNow.ToString('R'); 'x-ms-version' = '2018-12-31'
        'x-ms-documentdb-partitionkey' = ConvertTo-Json @($Options.Feed) -Compress
    } + $Extra
    Invoke-WebRequest -Method Post -Uri "$endpoint/dbs/$($Options.Database)/colls/$($Options.Container)/docs" -Headers $headers -Body $Body -ContentType $ContentType -MaximumRetryCount 3 -RetryIntervalSec 5 @wait
}

# without it nothing that went would be read back, and every row would go again
if ([int]$Options.Days -lt 1) { throw 'sent/cosmos needs Days, a whole number of at least 1.' }
function Read-Records([string] $Where, [string] $Since) {
    $query = @{
        query = "select * from c where c.feed = @feed and c.at >= @since and $Where"
        parameters = @(@{ name = '@feed'; value = $Options.Feed }, @{ name = '@since'; value = $Since })
    } | ConvertTo-Json -Depth 5 -Compress
    $page = @{ 'x-ms-documentdb-isquery' = 'true' }
    do {
        $response = Send-Cosmos $query 'application/query+json' $page
        ($response.Content | ConvertFrom-Json -DateKind String).Documents
        $page['x-ms-continuation'] = "$($response.Headers['x-ms-continuation'])"
    } while ($page['x-ms-continuation'])
}

if ($Phase -eq 'read') {
    # an open record needs every send after it, however old, or keys that went since would look unsent again
    $open = @(Read-Records 'c.status in ("sending", "failed")' '')
    $since = @($open.at; [DateTime]::UtcNow.AddDays(-[int]$Options.Days).ToString('o')) | Where-Object { $_ } | Sort-Object | Select-Object -First 1
    @($open; Read-Records 'c.status = "sent"' $since) | Where-Object { $_ } | Sort-Object at
    return
}

if ($Phase -eq 'sending') {
    $now = [DateTime]::UtcNow
    $Record.id = "$($Options.Feed)-$($now.ToString('yyyyMMddHHmmssfff'))"
    $Record.feed = $Options.Feed
    $Record.at = $now.ToString('o')
    $Record.run = $env:GITHUB_RUN_ID
    # the copy goes first: a record never points at a file that is not there
    $bearer = Get-Token 'https://storage.azure.com/.default'
    $Record.blobs = @(foreach ($file in $Record.files) {
        $blob = "$($Options.Feed)/$($Record.id)/$([Uri]::EscapeDataString((Split-Path $file -Leaf)))"
        $null = Invoke-WebRequest -Method Put -Uri "$($Options.Blob.TrimEnd('/'))/$blob" -InFile $file -ContentType 'application/octet-stream' -MaximumRetryCount 3 -RetryIntervalSec 5 @wait -Headers @{
            Authorization = "Bearer $bearer"; 'x-ms-version' = '2021-08-06'; 'x-ms-blob-type' = 'BlockBlob'
        }
        $blob
    })
}
$Record.status = $Phase
# an upsert, so a retried post is the same document
$null = Send-Cosmos ($Record | ConvertTo-Json -Depth 6 -Compress) 'application/json' @{ 'x-ms-documentdb-is-upsert' = 'True' }
