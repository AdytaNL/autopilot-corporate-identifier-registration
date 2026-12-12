function Assert-NonceNotUsed {
    param($Nonce, $SerialNumber, $RequestId)
    Add-NonceEntity -Nonce $Nonce -Serial $SerialNumber -RequestId $RequestId
}

function Get-StatusCodeFromException {
    param($Exception)

    if ($null -eq $Exception) {
        return $null
    }

    if ($Exception -is [Microsoft.PowerShell.Commands.HttpResponseException] -and $null -ne $Exception.Response) {
        return [int]$Exception.Response.StatusCode
    }

    if ($null -ne $Exception.Response -and $null -ne $Exception.Response.StatusCode) {
        return [int]$Exception.Response.StatusCode
    }

    if ($null -ne $Exception.InnerException) {
        return Get-StatusCodeFromException -Exception $Exception.InnerException
    }

    return $null
}

function Add-NonceEntity {
    param($Nonce, $Serial, $RequestId)

    # The nonce becomes the RowKey: accept only a GUID, so characters that Table Storage
    # forbids in keys (/ \ # ?) are rejected as a bad request instead of a storage error.
    $parsedNonce = [guid]::Empty
    if (-not [guid]::TryParse([string]$Nonce, [ref]$parsedNonce)) {
        throw [ValidationException]::new('Nonce must be a GUID')
    }

    $token   = Get-ManagedIdentityStorageToken
    $account = $env:NONCE_STORAGE_ACCOUNT_NAME
    $table   = $env:NONCE_TABLE_NAME

    $body = @{
        PartitionKey = 'NONCE'
        RowKey       = $Nonce
        SerialNumber = if ($Serial) { $Serial } else { '' }
        RequestId    = $RequestId
    }

    try {
        Invoke-RestMethod -Method Post -Uri "https://$account.table.core.windows.net/$table" -Headers @{
            Authorization              = "Bearer $token"
            Accept                     = 'application/json;odata=nometadata'
            'x-ms-version'             = '2019-02-02'
            'X-Request-Id'             = $RequestId
            'client-request-id'        = $RequestId
            'return-client-request-id' = 'true'
        } -Body ($body | ConvertTo-Json -Compress) -ContentType 'application/json' | Out-Null
    }
    catch {
        $statusCode = Get-StatusCodeFromException -Exception $_.Exception
        if ($statusCode -eq 409) {
            throw [ReplayException]::new("Nonce already used: $Nonce")
        }

        throw [InfrastructureException]::new("Storage error (HTTP $statusCode): $($_.Exception.Message)")
    }
}
