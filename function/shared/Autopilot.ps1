function Normalize-CorporateIdentifierPart {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return ''
    }

    return ([regex]::Replace($Value.ToUpperInvariant(), '[^A-Z0-9]', ''))
}

function Get-CorporateIdentifierString {
    param($Manufacturer, $Model, $SerialNumber)

    $normalizedManufacturer = Normalize-CorporateIdentifierPart $Manufacturer
    $normalizedModel        = Normalize-CorporateIdentifierPart $Model
    $normalizedSerial       = Normalize-CorporateIdentifierPart (Normalize-SerialNumber $SerialNumber)

    if ([string]::IsNullOrWhiteSpace($normalizedManufacturer) -or
        [string]::IsNullOrWhiteSpace($normalizedModel) -or
        [string]::IsNullOrWhiteSpace($normalizedSerial)) {
        return $null
    }

    return "$normalizedManufacturer,$normalizedModel,$normalizedSerial"
}

function Find-CorporateIdentifier {
    param(
        $AccessToken,
        [string]$Manufacturer,
        [string]$Model,
        [string]$SerialNumber,
        [string]$RequestId = ''
    )

    $expectedIdentifier = Get-CorporateIdentifierString `
        -Manufacturer $Manufacturer `
        -Model $Model `
        -SerialNumber $SerialNumber

    if ([string]::IsNullOrWhiteSpace($expectedIdentifier)) {
        return $null
    }

    $body = @{
        importedDeviceIdentities = @(
            @{
                importedDeviceIdentityType = 'manufacturerModelSerial'
                importedDeviceIdentifier   = $expectedIdentifier
            }
        )
    }

    $result = Invoke-GraphPost `
        -Uri 'https://graph.microsoft.com/beta/deviceManagement/importedDeviceIdentities/searchExistingIdentities' `
        -Body $body `
        -Token $AccessToken `
        -RequestId $RequestId

    return @($result.value) | Select-Object -First 1
}

function Get-ImportedRecordState {
    param($ImportedRecord)

    if ($null -eq $ImportedRecord) {
        return 'none'
    }

    return 'success'
}

function New-CorporateIdentifierImport {
    param($AccessToken, $Payload, $RequestId = '')

    $identifier = Get-CorporateIdentifierString `
        -Manufacturer $Payload.manufacturer `
        -Model $Payload.model `
        -SerialNumber $Payload.serialNumber

    if ([string]::IsNullOrWhiteSpace($identifier)) {
        throw [ValidationException]::new('Unable to build a valid corporate identifier')
    }

    $body = @{
        importedDeviceIdentities = @(
            @{
                importedDeviceIdentityType = 'manufacturerModelSerial'
                importedDeviceIdentifier   = $identifier
            }
        )
        overwriteImportedDeviceIdentities = $false
    }

    $result = Invoke-GraphPost `
        -Uri 'https://graph.microsoft.com/beta/deviceManagement/importedDeviceIdentities/importDeviceIdentityList' `
        -Body $body `
        -Token $AccessToken `
        -RequestId $RequestId

    if ($result.value) { return $result.value[0] }
    if ($result -is [array]) { return $result[0] }

    return $result
}

function Get-ImportResultBody {
    param($Identifier, $RequestId)

    return @{
        success    = $true
        code       = 'autopilot_import_completed'
        state      = 'success'
        identifier = $Identifier
        requestId  = $RequestId
    }
}