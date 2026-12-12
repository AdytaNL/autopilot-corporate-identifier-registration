using namespace System.Net

param($Request, $TriggerMetadata)

. "$PSScriptRoot\..\shared\Exceptions.ps1"
. "$PSScriptRoot\..\shared\Logging.ps1"
. "$PSScriptRoot\..\shared\Security.ps1"
. "$PSScriptRoot\..\shared\Graph.ps1"
. "$PSScriptRoot\..\shared\Autopilot.ps1"
. "$PSScriptRoot\..\shared\Nonce.ps1"

$requestId = [guid]::NewGuid().Guid
$startedAt = Get-Date

$bodyDiag = Get-RequestBodyDiagnostics -Request $Request

Write-AppLog -Level 'Information' -RequestId $requestId -Message ([EventNames]::RequestReceived) -Properties @{
    bodyType = $bodyDiag.bodyType
    isString = $bodyDiag.isString
    length   = if ($null -ne $bodyDiag.length) { [int]$bodyDiag.length } else { -1 }
}

# --- Configuration check ---
try {
    Assert-RequiredSettings
}
catch [InfrastructureException] {
    Write-AppLog -Level 'Error' -RequestId $requestId -Message ([EventNames]::ConfigFailed) -Properties @{
        reason = $_.Exception.Message
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 500 -RequestId $requestId -Body @{
        success   = $false
        code      = 'internal_error'
        error     = 'Internal configuration error'
        requestId = $requestId
    })
    return
}

# --- Request parsing ---
# The runtime delivers the outer object as a hashtable.
# payload = the exact JSON string the client signed
# signature = HMAC SHA256 hex over that payload string
try {
    $parts         = Get-RequestParts -Request $Request
    $payloadString = $parts.payload
    $signature     = $parts.signature
    $payload       = Get-RequestPayload -PayloadString $payloadString
}
catch [ValidationException] {
    Write-AppLog -Level 'Warning' -RequestId $requestId -Message ([EventNames]::ParseFailed) -Properties @{
        reason = $_.Exception.Message
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 400 -RequestId $requestId -Body @{
        success   = $false
        code      = 'invalid_request'
        error     = 'Bad request'
        requestId = $requestId
    })
    return
}
catch [InfrastructureException] {
    Write-AppLog -Level 'Error' -RequestId $requestId -Message ([EventNames]::BodyTypeFailed) -Properties @{
        reason   = $_.Exception.Message
        bodyType = $bodyDiag.bodyType
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 500 -RequestId $requestId -Body @{
        success   = $false
        code      = 'internal_error'
        error     = 'Internal error'
        requestId = $requestId
    })
    return
}

# --- Validation + nonce (always HTTP 400) ---
try {
    Assert-ValidRequest -Payload $payload -PayloadString $payloadString -Signature $signature

    Assert-NonceNotUsed -Nonce $payload.nonce -SerialNumber $payload.serialNumber -RequestId $requestId

    Write-AppLog -Level 'Information' -RequestId $requestId -Message ([EventNames]::NonceAccepted) -Properties @{
        nonce = $payload.nonce
    }

    Write-AppLog -Level 'Information' -RequestId $requestId -Message ([EventNames]::RequestValidated) -Properties @{
        manufacturer = $payload.manufacturer
        model        = $payload.model
        serial       = $payload.serialNumber
    }
}
catch [ValidationException] {
    Write-AppLog -Level 'Warning' -RequestId $requestId -Message ([EventNames]::ValidationFailed) -Properties @{
        reason = $_.Exception.Message
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 400 -RequestId $requestId -Body @{
        success   = $false
        code      = 'invalid_request'
        error     = 'Bad request'
        requestId = $requestId
    })
    return
}
catch [ReplayException] {
    Write-AppLog -Level 'Warning' -RequestId $requestId -Message ([EventNames]::NonceReplayed) -Properties @{
        reason = $_.Exception.Message
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 400 -RequestId $requestId -Body @{
        success   = $false
        code      = 'replayed_nonce'
        error     = 'Bad request'
        requestId = $requestId
    })
    return
}
catch [InfrastructureException] {
    Write-AppLog -Level 'Error' -RequestId $requestId -Message ([EventNames]::InfraFailed) -Properties @{
        reason = $_.Exception.Message
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 500 -RequestId $requestId -Body @{
        success   = $false
        code      = 'internal_error'
        error     = 'Internal error'
        requestId = $requestId
    })
    return
}
catch {
    Write-AppLog -Level 'Error' -RequestId $requestId -Message ([EventNames]::UnexpectedFailed) -Properties @{
        reason    = $_.Exception.Message
        exception = $_.Exception.GetType().FullName
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 500 -RequestId $requestId -Body @{
        success   = $false
        code      = 'internal_error'
        error     = 'Internal error'
        requestId = $requestId
    })
    return
}

# --- Processing ---
try {
    $graphToken   = Get-ManagedIdentityGraphToken
    $serialNumber = Normalize-SerialNumber $payload.serialNumber
    $identifier   = Get-CorporateIdentifierString `
        -Manufacturer $payload.manufacturer `
        -Model $payload.model `
        -SerialNumber $serialNumber

    # Check whether the corporate identifier already exists (canonical manufacturer+model+serial)
    $existingRecord = Find-CorporateIdentifier `
        -AccessToken $graphToken `
        -Manufacturer $payload.manufacturer `
        -Model $payload.model `
        -SerialNumber $payload.serialNumber `
        -RequestId $requestId

    $existingState = Get-ImportedRecordState -ImportedRecord $existingRecord

    if ($existingState -eq 'success') {
        $duration = [math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1)

        Write-AppLog -Level 'Information' -RequestId $requestId -Message ([EventNames]::LookupImported) -Properties @{
            searchedIdentifier   = $identifier
            foundIdentifier      = [string]$existingRecord.importedDeviceIdentifier
            foundIdentityType    = [string]$existingRecord.importedDeviceIdentityType
            foundEnrollmentState = [string]$existingRecord.enrollmentState
            state                = $existingState
        }

        Write-AppLog -Level 'Information' -RequestId $requestId -Message ([EventNames]::RequestCompleted) -Properties @{
            identifier  = [string]$existingRecord.importedDeviceIdentifier
            success     = $true
            durationSec = $duration
            code        = 'autopilot_already_imported'
        }

        Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 200 -RequestId $requestId -Body @{
            success    = $true
            code       = 'autopilot_already_imported'
            state      = 'success'
            identifier = [string]$existingRecord.importedDeviceIdentifier
            requestId  = $requestId
        })
        return
    }

    Write-AppLog -Level 'Information' -RequestId $requestId -Message ([EventNames]::ImportStarted) -Properties @{
        identifier = $identifier
    }

    # Register a new corporate identifier
    $import = New-CorporateIdentifierImport `
        -AccessToken $graphToken `
        -Payload $payload `
        -RequestId $requestId

    # Graph returns one result per identifier; status = false means it was not imported.
    # That also happens when the identifier already exists but the lookup above did not see it
    # yet (a registration a few seconds earlier: new identifiers take a few seconds to appear).
    # Look again for up to about 10 seconds before calling it a failure.
    if ($null -ne $import -and $null -ne $import.status -and -not [bool]$import.status) {
        $recheck = $null
        for ($i = 1; $i -le 5 -and -not $recheck; $i++) {
            Start-Sleep -Seconds 2
            $recheck = Find-CorporateIdentifier `
                -AccessToken $graphToken `
                -Manufacturer $payload.manufacturer `
                -Model $payload.model `
                -SerialNumber $payload.serialNumber `
                -RequestId $requestId
        }
        if ((Get-ImportedRecordState -ImportedRecord $recheck) -ne 'success') {
            throw [InfrastructureException]::new("Graph did not import identifier '$identifier' (status false)")
        }
        # It was there after all: registered by a request a moment earlier.
        Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 200 -RequestId $requestId -Body @{
            success    = $true
            code       = 'autopilot_already_imported'
            state      = 'success'
            identifier = [string]$recheck.importedDeviceIdentifier
            requestId  = $requestId
        })
        return
    }

    $duration = [math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1)

    # The corporate identifier import is synchronous: no poll loop needed
    $resultBody = Get-ImportResultBody `
        -Identifier $identifier `
        -RequestId $requestId

    Write-AppLog -Level 'Information' -RequestId $requestId -Message ([EventNames]::RequestCompleted) -Properties @{
        identifier  = $identifier
        success     = $true
        durationSec = $duration
        code        = 'autopilot_import_completed'
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 200 -RequestId $requestId -Body $resultBody)
}
catch [ValidationException] {
    Write-AppLog -Level 'Warning' -RequestId $requestId -Message ([EventNames]::ValidationFailed) -Properties @{
        reason = $_.Exception.Message
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 400 -RequestId $requestId -Body @{
        success   = $false
        code      = 'invalid_request'
        error     = 'Bad request'
        requestId = $requestId
    })
}
catch [InfrastructureException] {
    Write-AppLog -Level 'Error' -RequestId $requestId -Message ([EventNames]::InfraFailed) -Properties @{
        reason = $_.Exception.Message
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 500 -RequestId $requestId -Body @{
        success   = $false
        code      = 'internal_error'
        error     = 'Internal error'
        requestId = $requestId
    })
}
catch {
    Write-AppLog -Level 'Error' -RequestId $requestId -Message ([EventNames]::UnexpectedFailed) -Properties @{
        reason    = $_.Exception.Message
        exception = $_.Exception.GetType().FullName
    }

    Push-OutputBinding -Name Response -Value (New-JsonResponse -StatusCode 500 -RequestId $requestId -Body @{
        success   = $false
        code      = 'internal_error'
        error     = 'Internal error'
        requestId = $requestId
    })
}