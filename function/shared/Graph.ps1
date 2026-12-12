function Get-ManagedIdentityGraphToken {
    $endpoint = [string]$env:IDENTITY_ENDPOINT
    $uri      = $endpoint + '?resource=https://graph.microsoft.com&api-version=2019-08-01'
    $headers  = @{ 'X-IDENTITY-HEADER' = [string]$env:IDENTITY_HEADER }

    (Invoke-RestMethod -Uri $uri -Headers $headers).access_token
}

function Get-ManagedIdentityStorageToken {
    $endpoint = [string]$env:IDENTITY_ENDPOINT
    $uri      = $endpoint + '?resource=https://storage.azure.com/&api-version=2019-08-01'
    $headers  = @{ 'X-IDENTITY-HEADER' = [string]$env:IDENTITY_HEADER }

    (Invoke-RestMethod -Uri $uri -Headers $headers).access_token
}

function Invoke-GraphPost {
    param($Uri, $Body, $Token, $RequestId = '')

    $headers = @{ Authorization = "Bearer $Token" }

    if ($RequestId) {
        $headers['X-Request-Id']             = $RequestId
        $headers['client-request-id']        = $RequestId
        $headers['return-client-request-id'] = 'true'
    }

    Write-AppLog -Level 'Information' -RequestId $RequestId -Message ([EventNames]::GraphRequest) -Properties @{
        uri    = $Uri
        method = 'POST'
    }

    try {
        $response = Invoke-RestMethod -Method Post -Uri $Uri -Headers $headers `
            -Body ($Body | ConvertTo-Json -Depth 10) -ContentType 'application/json' `
            -ResponseHeadersVariable responseHeaders

        $graphRequestId = if ($responseHeaders -and $responseHeaders['request-id']) {
            [string]$responseHeaders['request-id'][0]
        } else { '' }

        Write-AppLog -Level 'Information' -RequestId $RequestId -Message ([EventNames]::GraphResponse) -Properties @{
            uri            = $Uri
            graphRequestId = $graphRequestId
        }

        return $response
    }
    catch {
        $statusCode = $null
        if ($_.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException] -and $_.Exception.Response) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }

        Write-AppLog -Level 'Error' -RequestId $RequestId -Message ([EventNames]::GraphResponse) -Properties @{
            uri        = $Uri
            statusCode = if ($null -ne $statusCode) { $statusCode } else { -1 }
            error      = $_.Exception.Message
        }

        throw [InfrastructureException]::new("Graph POST failed (HTTP $statusCode) on $Uri : $($_.Exception.Message)")
    }
}
