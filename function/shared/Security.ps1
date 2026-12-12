function New-JsonResponse {
    param($StatusCode, $Body, $RequestId = '')

    $headers = @{ 'Content-Type' = 'application/json' }
    if ($RequestId) {
        $headers['X-Request-Id'] = $RequestId
    }

    [HttpResponseContext]@{
        StatusCode = $StatusCode
        Headers    = $headers
        Body       = ($Body | ConvertTo-Json -Depth 10)
    }
}

function Get-RequestBodyDiagnostics {
    param($Request)

    $bodyType = if ($null -eq $Request.Body) { '<null>' } else { $Request.Body.GetType().FullName }
    $isString  = $Request.Body -is [string]
    $length    = if ($isString) { $Request.Body.Length } else { $null }

    return @{
        bodyType = $bodyType
        isString = $isString
        length   = $length
    }
}

function Get-RequestParts {
    # Reads the two fields from the wrapper object the runtime delivers as hashtable/PSObject.
    # The runtime deserialises JSON automatically; this relies on that explicitly.
    # payload   = the exact JSON string the client signed
    # signature = HMAC SHA256 hex over that payload string
    param($Request)

    $body = $Request.Body

    if ($null -eq $body) {
        throw [ValidationException]::new('Request body is empty')
    }

    # Supports both hashtable (OrderedHashtable) and PSCustomObject
    $payload   = if ($body -is [hashtable] -or $body -is [System.Collections.Specialized.OrderedDictionary]) {
        $body['payload']
    } else {
        $body.payload
    }

    $signature = if ($body -is [hashtable] -or $body -is [System.Collections.Specialized.OrderedDictionary]) {
        $body['signature']
    } else {
        $body.signature
    }

    if ([string]::IsNullOrWhiteSpace($payload)) {
        throw [ValidationException]::new('Missing or empty payload field')
    }
    if ([string]::IsNullOrWhiteSpace($signature)) {
        throw [ValidationException]::new('Missing or empty signature field')
    }

    return @{
        payload   = [string]$payload
        signature = [string]$signature
    }
}

function Get-RequestPayload {
    # Parses the payload string (exactly as the client signed it) into an object.
    param([string]$PayloadString)

    try {
        return $PayloadString | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw [ValidationException]::new('Payload field is not valid JSON')
    }
}

function Assert-RequiredSettings {
    if ([string]::IsNullOrWhiteSpace($env:AUTOPILOT_SHARED_SECRET))    { throw [InfrastructureException]::new('Missing or empty AUTOPILOT_SHARED_SECRET') }
    if ([string]::IsNullOrWhiteSpace($env:NONCE_STORAGE_ACCOUNT_NAME)) { throw [InfrastructureException]::new('Missing or empty NONCE_STORAGE_ACCOUNT_NAME') }
    if ([string]::IsNullOrWhiteSpace($env:NONCE_TABLE_NAME))           { throw [InfrastructureException]::new('Missing or empty NONCE_TABLE_NAME') }
}

function Assert-ValidRequest {
    # Validates the payload string and signature.
    # payload is the exact string the client computed the HMAC over.
    # Autopilot device preparation uses manufacturer + model + serialNumber.
    param($Payload, [string]$PayloadString, [string]$Signature)

    $payloadBytes = [System.Text.Encoding]::UTF8.GetByteCount($PayloadString)
    if ($payloadBytes -gt 50000) {
        throw [ValidationException]::new('Payload too large')
    }

    if (-not $Payload.manufacturer)  { throw [ValidationException]::new('Missing manufacturer') }
    if (-not $Payload.model)         { throw [ValidationException]::new('Missing model') }
    if (-not $Payload.serialNumber)  { throw [ValidationException]::new('Missing serialNumber') }
    if (-not $Payload.timestampUtc)  { throw [ValidationException]::new('Missing timestampUtc') }
    if (-not $Payload.nonce)         { throw [ValidationException]::new('Missing nonce') }

    Assert-ValidNonce           -Value $Payload.nonce
    Assert-ValidSignatureFormat -Value $Signature
    Assert-ValidTimestamp       -TimestampUtc $Payload.timestampUtc
    Assert-ValidSignature       -PayloadString $PayloadString -Signature $Signature
}

function Assert-ValidNonce {
    param($Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        throw [ValidationException]::new('nonce is empty')
    }
    if ($Value.Length -gt 128) {
        throw [ValidationException]::new('nonce exceeds maximum length (128 chars)')
    }
}

function Assert-ValidSignatureFormat {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        throw [ValidationException]::new('Signature is empty')
    }
    if ($Value.Length -ne 64) {
        throw [ValidationException]::new("Signature must be exactly 64 hex characters (got $($Value.Length))")
    }
    if ($Value -notmatch '^[0-9a-fA-F]{64}$') {
        throw [ValidationException]::new('Signature contains non-hex characters')
    }
}

function Assert-ValidTimestamp {
    param($TimestampUtc)

    # DateTimeOffset.TryParse is more robust than TryParseExact on Linux hosts.
    # Accepts all ISO 8601 UTC variants including the Z suffix.
    $parsed = [DateTimeOffset]::MinValue
    $ok     = [DateTimeOffset]::TryParse(
        $TimestampUtc,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::AssumeUniversal,
        [ref]$parsed
    )

    if (-not $ok) {
        throw [ValidationException]::new('Invalid timestampUtc. Expected ISO 8601 UTC, e.g. 2024-01-15T10:30:00Z')
    }

    $diff = [math]::Abs(([DateTimeOffset]::UtcNow - $parsed).TotalMinutes)
    if ($diff -gt 15) {
        throw [ValidationException]::new("Request timestamp outside allowed window (diff: $([math]::Round($diff, 1)) min)")
    }
}

function Assert-ValidSignature {
    # The HMAC is computed over the exact payload string the client signed.
    # Deterministic because the client builds the string itself and sends it in the payload field.
    param([string]$PayloadString, [string]$Signature)

    $secret = $env:AUTOPILOT_SHARED_SECRET
    $hmac   = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($secret))

    try {
        $expectedBytes = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($PayloadString))
        $sig           = $Signature.ToUpperInvariant()
        $receivedBytes = [byte[]]::new(32)

        for ($i = 0; $i -lt 64; $i += 2) {
            $receivedBytes[$i / 2] = [Convert]::ToByte($sig.Substring($i, 2), 16)
        }

        $valid = [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals($expectedBytes, $receivedBytes)
    }
    finally {
        $hmac.Dispose()
    }

    if (-not $valid) {
        throw [ValidationException]::new('Invalid signature')
    }
}

function Normalize-SerialNumber {
    param($Serial)

    if (-not $Serial) { return $null }

    $trimmed = ([string]$Serial).Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) { return $null }

    $normalized = $trimmed.ToUpperInvariant()
    $bad = @(
        'DEFAULT STRING', 'TO BE FILLED BY O.E.M.', 'TO BE FILLED BY O.E.M',
        'UNKNOWN', 'NONE', 'N/A', 'NA', 'NOT SPECIFIED', 'SYSTEM SERIAL NUMBER'
    )

    if ($bad -contains $normalized) { return $null }
    return $normalized
}
