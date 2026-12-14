#Requires -Version 5.1
<#
.SYNOPSIS
    Registers this device as a corporate device identifier in Intune
    (Windows Autopilot device preparation) through the registration function.

.DESCRIPTION
    Reads manufacturer, model and serial number from WMI, signs the request with
    HMAC-SHA256 and posts it to the Azure Function. The function validates the
    request and imports the identifier with its own managed identity.
    The device never holds Graph or Intune credentials.

    Deploy as an Intune platform script (run as SYSTEM, 64-bit) assigned to the
    device group of your Autopilot device preparation policy.

.NOTES
    Fill in the three settings below. Keep the shared secret and function key out
    of source control: paste them only into the script you upload to Intune.
#>

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
$FunctionUrl  = 'https://<your-function-app>.azurewebsites.net/api/autopilot/register'
$FunctionKey  = '<function-key>'
$SharedSecret = '<shared-secret>'          # same value as AUTOPILOT_SHARED_SECRET
$MaxRetries   = 5
$RetryDelay   = 30
$RequestTimeoutSec = 240   # per attempt; Azure Functions end an HTTP request after 230 s

# -----------------------------------------------------------------------
# Logging (Intune-aware: fixed log name when Intune runs the script under a GUID name)
# -----------------------------------------------------------------------
$FixedLogName = 'Register-CorporateIdentifier'

function Test-IsSystemContext {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        return $identity.IsSystem
    } catch {
        return $false
    }
}

$IsSystem = Test-IsSystemContext

function Test-IsInteractiveSession {
    try {
        return (
            -not $IsSystem -and
            [Environment]::UserInteractive -and
            -not [Console]::IsOutputRedirected
        )
    } catch {
        return $false
    }
}

$IsInteractiveSession = Test-IsInteractiveSession

$ScriptName = if ($PSCommandPath) {
    [System.IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
} elseif ($MyInvocation.ScriptName) {
    [System.IO.Path]::GetFileNameWithoutExtension($MyInvocation.ScriptName)
} else {
    'UnknownScript'
}

$GuidLikePattern          = '^(?:[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|[0-9a-fA-F]{32})(?:_.+)?$'
$AllZeroGuidPrefixPattern = '^00000000-0000-0000-0000-000000000000_.+$'
$NumericIdPattern         = '^\d+$'

$IsGeneratedName = ($ScriptName -match $GuidLikePattern) -or
                   ($ScriptName -match $AllZeroGuidPrefixPattern) -or
                   ($ScriptName -match $NumericIdPattern)

$BadNames = @('detect','remediate','detection','remediation','install','uninstall','script')
if ($IsGeneratedName -or $ScriptName -eq 'UnknownScript' -or $ScriptName.ToLowerInvariant() -in $BadNames) {
    $ScriptName = $FixedLogName
}

if ($IsSystem -or [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    $LogDir = Join-Path $env:ProgramData 'Microsoft\IntuneManagementExtension\Logs'
} else {
    $LogDir = Join-Path $env:LOCALAPPDATA 'Microsoft\IntuneManagementExtension\Logs'
}

if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}

$LogFile = Join-Path $LogDir "$ScriptName.log"

function Write-Log {
    param(
        [Parameter(Mandatory)][ValidateSet('INFO','WARNING','ERROR')][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )
    $Timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $Context = if ($IsSystem) { 'SYSTEM' } else { $env:USERNAME }
    $Line = "$Timestamp [$Level] [$Context] $Message"
    $Line | Out-File -FilePath $LogFile -Append -Encoding utf8
    if ($IsInteractiveSession) {
        switch ($Level) {
            'INFO'    { Write-Host $Line }
            'WARNING' { Write-Host $Line -ForegroundColor Yellow }
            'ERROR'   { Write-Host $Line -ForegroundColor Red }
        }
    }
}
function Log-Info    { param([string]$Message) Write-Log -Level 'INFO'    -Message $Message }
function Log-Warning { param([string]$Message) Write-Log -Level 'WARNING' -Message $Message }
function Log-Error   { param([string]$Message) Write-Log -Level 'ERROR'   -Message $Message }

# ---------------------------------------------------------------------------
# 64-bit enforcement
# ---------------------------------------------------------------------------
# Scripts can run as 32-bit in some deployment contexts (platform scripts, manual runs).
# Relaunch in 64-bit PowerShell so registry access never lands in WOW6432Node.
function Ensure-64Bit {
    # Existence check (no AMD64 comparison) covers both x64 and ARM64.
    if ($env:PROCESSOR_ARCHITEW6432) {
        Log-Info "Detected 32-bit PowerShell on 64-bit OS - restarting in 64-bit host."
        $argList = @('-NoProfile', '-NonInteractive', '-NoLogo', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
        try {
            # Direct call: waits for this process only, not for anything it starts.
            & "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\PowerShell.exe" @argList
            exit $LASTEXITCODE
        } catch {
            Log-Error "Failed to restart in 64-bit PowerShell: $($_.Exception.Message)"
            exit 1
        }
    }
}
Ensure-64Bit

# ---------------------------------------------------------------------------
# Settings check
# ---------------------------------------------------------------------------
foreach ($setting in @($FunctionUrl, $FunctionKey, $SharedSecret)) {
    if ([string]::IsNullOrWhiteSpace($setting) -or $setting -match '<[^>]+>') {
        Log-Error "Settings are not filled in. Edit the Settings block at the top of this script."
        exit 1
    }
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------
Log-Info "=== Register-CorporateIdentifier started ==="
Log-Info "Script : $PSCommandPath"
Log-Info "Context: $(if ($IsSystem) { 'SYSTEM' } else { $env:USERNAME })"

# ---------------------------------------------------------------------------
# WMI - read device identifiers
# ---------------------------------------------------------------------------
Log-Info "Reading device identifiers from WMI..."

try {
    $manufacturer = (Get-WmiObject Win32_ComputerSystem).Manufacturer
    $model        = (Get-WmiObject Win32_ComputerSystem).Model
    $serialNumber = (Get-WmiObject Win32_BIOS).SerialNumber
}
catch {
    Log-Error "WMI query failed: $($_.Exception.Message)"
    exit 1
}

if ([string]::IsNullOrWhiteSpace($manufacturer)) { Log-Error "Manufacturer is empty"; exit 1 }
if ([string]::IsNullOrWhiteSpace($model))        { Log-Error "Model is empty";        exit 1 }
if ([string]::IsNullOrWhiteSpace($serialNumber)) { Log-Error "SerialNumber is empty"; exit 1 }

$badSerials = @(
    'DEFAULT STRING', 'TO BE FILLED BY O.E.M.', 'TO BE FILLED BY O.E.M',
    'UNKNOWN', 'NONE', 'N/A', 'NA', 'NOT SPECIFIED', 'SYSTEM SERIAL NUMBER'
)
if ($serialNumber.Trim().ToUpperInvariant() -in $badSerials) {
    Log-Error "SerialNumber is an OEM placeholder: '$serialNumber'"
    exit 1
}

Log-Info "Manufacturer : $manufacturer"
Log-Info "Model        : $model"
Log-Info "SerialNumber : $serialNumber"

# ---------------------------------------------------------------------------
# Register with retry
# ---------------------------------------------------------------------------
$attempt = 0
$success = $false

while ($attempt -lt $MaxRetries -and -not $success) {
    $attempt++
    Log-Info "Attempt $attempt of $MaxRetries..."

    try {
        $timestamp = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) + 'Z'
        $nonce     = [guid]::NewGuid().Guid

        # ConvertTo-Json escapes quotes and backslashes in WMI values; the signature
        # covers this exact string, so the server verifies what was sent.
        $payload = [ordered]@{
            manufacturer = $manufacturer
            model        = $model
            serialNumber = $serialNumber
            timestampUtc = $timestamp
            nonce        = $nonce
        } | ConvertTo-Json -Compress

        $hmac      = [System.Security.Cryptography.HMACSHA256]::new(
                         [System.Text.Encoding]::UTF8.GetBytes($SharedSecret))
        $hashBytes = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($payload))
        $signature = ($hashBytes | ForEach-Object { $_.ToString('x2') }) -join ''
        $hmac.Dispose()

        $body = (@{ payload = $payload; signature = $signature } | ConvertTo-Json -Compress)

        $headers = @{
            'x-functions-key' = $FunctionKey
            'Content-Type'    = 'application/json; charset=utf-8'
        }

        $response = Invoke-RestMethod `
            -Uri     $FunctionUrl `
            -Method  Post `
            -Headers $headers `
            -Body    ([System.Text.Encoding]::UTF8.GetBytes($body)) `
            -TimeoutSec $RequestTimeoutSec `
            -ErrorAction Stop

        $code       = $response.code
        $requestId  = $response.requestId
        $identifier = $response.identifier

        Log-Info "Response code      : $code"
        Log-Info "Response requestId : $requestId"
        Log-Info "Identifier         : $identifier"

        if ($code -eq 'autopilot_import_completed') {
            Log-Info "Device registered as corporate identifier."
            $success = $true
        }
        elseif ($code -eq 'autopilot_already_imported') {
            Log-Info "Device was already registered - nothing to do."
            $success = $true
        }
        else {
            Log-Warning "Unexpected response code: $code"
            if ($attempt -lt $MaxRetries) { Start-Sleep -Seconds $RetryDelay }
        }
    }
    catch {
        $statusCode = $null
        if ($_.Exception.Response) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }

        $responseBody = ''
        try {
            $reader = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
            $responseBody = $reader.ReadToEnd()
        } catch { }

        # 4xx: the request or the function key is wrong; retrying gives the same answer.
        # 408 (timeout) and 429 (throttled) are worth another attempt.
        if ($statusCode -ge 400 -and $statusCode -lt 500 -and $statusCode -notin 408, 429) {
            Log-Error "HTTP $statusCode - request rejected, no retry. Body: $responseBody"
            break
        }

        Log-Warning "Attempt $attempt failed (HTTP $statusCode): $($_.Exception.Message)"
        if ($responseBody) { Log-Warning "Response body: $responseBody" }

        if ($attempt -lt $MaxRetries) {
            Log-Info "Waiting $RetryDelay seconds before the next attempt..."
            Start-Sleep -Seconds $RetryDelay
        }
    }
}

if (-not $success) {
    Log-Error "Registration failed after $attempt attempt(s)."
    exit 1
}

Log-Info "=== Register-CorporateIdentifier completed ==="
exit 0
