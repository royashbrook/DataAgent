#requires -Version 7.5
param([string] $Phase, $Record, [hashtable] $Options)
# what was sent, one cosmos document per run and the file itself in blob storage. no key: the job's github
# token is traded for an entra one, so who may write is the federated credential's subject
function Get-Token([string] $Scope) {
    $ask = @{ Uri = "$env:ACTIONS_ID_TOKEN_REQUEST_URL&audience=api://AzureADTokenExchange"; Headers = @{ Authorization = "Bearer $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN" } }
    $body = @{
        client_id = $Options.ClientId; scope = $Scope; grant_type = 'client_credentials'; client_assertion = (Invoke-RestMethod @ask).value
        client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
    }
    (Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$($Options.TenantId)/oauth2/v2.0/token" -Body $body).access_token
}
$endpoint = $Options.Endpoint.TrimEnd('/')
function Send-Cosmos([string] $Body, [string] $ContentType, [hashtable] $Extra) {
    $headers = @{
        Authorization = [Uri]::EscapeDataString("type=aad&ver=1.0&sig=$(Get-Token "$endpoint/.default")")
        'x-ms-date' = [DateTime]::UtcNow.ToString('R'); 'x-ms-version' = '2018-12-31'
        'x-ms-documentdb-partitionkey' = ConvertTo-Json @($Options.Feed) -Compress
    } + $Extra
    Invoke-WebRequest -Method Post -Uri "$endpoint/dbs/$($Options.Database)/colls/$($Options.Container)/docs" -Headers $headers -Body $Body -ContentType $ContentType -MaximumRetryCount 3 -RetryIntervalSec 5
}

if ($Phase -eq 'read') {
    $query = @{
        # what went inside the days, and anything still on sending however old it is
        query = 'select c.status, c.rows from c where c.feed = @feed and (c.status = "sending" or (c.status = "sent" and c.at >= @since)) order by c.at'
        parameters = @(@{ name = '@feed'; value = $Options.Feed }, @{ name = '@since'; value = [DateTime]::UtcNow.AddDays(-[int]$Options.Days).ToString('o') })
    } | ConvertTo-Json -Depth 5 -Compress
    $page = @{ 'x-ms-documentdb-isquery' = 'true' }
    do {
        $response = Send-Cosmos $query 'application/query+json' $page
        ($response.Content | ConvertFrom-Json -DateKind String).Documents
        $page['x-ms-continuation'] = "$($response.Headers['x-ms-continuation'])"
    } while ($page['x-ms-continuation'])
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
        $null = Invoke-WebRequest -Method Put -Uri "$($Options.Blob.TrimEnd('/'))/$blob" -InFile $file -ContentType 'application/octet-stream' -MaximumRetryCount 3 -RetryIntervalSec 5 -Headers @{
            Authorization = "Bearer $bearer"; 'x-ms-version' = '2021-08-06'; 'x-ms-blob-type' = 'BlockBlob'
        }
        $blob
    })
}
$Record.status = $Phase
# an upsert, so a retried post is the same document
$null = Send-Cosmos ($Record | ConvertTo-Json -Depth 6 -Compress) 'application/json' @{ 'x-ms-documentdb-is-upsert' = 'True' }
