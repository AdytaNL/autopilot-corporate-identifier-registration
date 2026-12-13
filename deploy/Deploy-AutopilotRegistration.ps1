#Requires -Version 7.2
<#
.SYNOPSIS
    Sets up the Autopilot corporate identifier registration end to end:
    Azure resources, permissions, app settings, code, a smoke test, the filled-in
    client script and (optionally) the Intune platform script with its assignment.

.DESCRIPTION
    Run this once from an admin workstation. It is safe to run again: existing
    resources are reused, the shared secret is kept unless -RotateSecret is given.

    What it does:
      1. Checks the tools (Azure CLI, Microsoft.Graph.Authentication module).
      2. Signs in to Azure (az login) and Microsoft Graph (Connect-MgGraph).
      3. Registers the needed resource providers (new subscriptions start without them)
         and creates the resource group, Storage Account and nonce table.
      4. Creates the Function App (Flex Consumption, PowerShell 7.6) with a
         system-assigned managed identity and Application Insights.
      5. Grants the managed identity:
           - Graph application permission DeviceManagementServiceConfig.ReadWrite.All
           - Storage Table Data Contributor on the Storage Account
      6. Sets the app settings (shared secret, storage, table).
      7. Deploys the function code from ..\function.
      8. Smoke test: sends a request with a wrong signature and expects HTTP 400
         (proves the function runs and is configured, without registering anything).
         The storage role can take up to 10 minutes, a new Graph permission up to
         several hours (managed identity token cache), before the first real device test.
      9. Writes a filled-in copy of the client script to -OutputFolder.
     10. With -AssignToGroupName: uploads that copy as an Intune platform script
         (SYSTEM, 64-bit), adds the group to its assignments, and deletes the local
         copy (the script then only lives in Intune).

    Rights needed by the account that runs it:
      - Azure: Owner (or Contributor + User Access Administrator) on the subscription
        or resource group.
      - Entra ID: Privileged Role Administrator or Global Administrator (to grant the
        Graph application permission to the managed identity).
      - Intune: Intune Administrator (only with -AssignToGroupName).

    Tools: PowerShell 7.2+, Azure CLI 2.60+, module Microsoft.Graph.Authentication.
    When Graph asks for consent, consent for yourself only; do not tick
    "Consent on behalf of your organization".

.EXAMPLE
    .\Deploy-AutopilotRegistration.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id>

.EXAMPLE
    .\Deploy-AutopilotRegistration.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> `
        -AssignToGroupName 'Autopilot device preparation devices'
#>
param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$SubscriptionId,

    [string]$Location          = 'westeurope',
    [string]$ResourceGroupName = 'rg-autopilot-registration',
    [ValidatePattern('^[a-z0-9]{3,10}$')][string]$NamePrefix = 'apreg',
    [string]$FunctionAppName   = '',
    [string]$StorageAccountName = '',
    [string]$NonceTableName    = 'AutopilotNonces',

    [string]$AssignToGroupName = '',
    [string]$PlatformScriptName = 'Autopilot - Register corporate identifier',
    [string]$OutputFolder      = (Join-Path $HOME 'AutopilotRegistration'),

    [switch]$RotateSecret
)

# -----------------------------------------------------------------------
# Variables
# -----------------------------------------------------------------------
$RepoRoot             = Split-Path -Parent $PSScriptRoot
$FunctionFolder       = Join-Path $RepoRoot 'function'
$ClientTemplate       = Join-Path $RepoRoot 'client\Register-CorporateIdentifier.ps1'
$GraphAppId           = '00000003-0000-0000-c000-000000000000'
$GraphAppRoleValue    = 'DeviceManagementServiceConfig.ReadWrite.All'
$StorageRoleName      = 'Storage Table Data Contributor'
$Runtime              = 'powershell'
$RuntimeVersion       = '7.6'
$FunctionRoute        = 'api/autopilot/register'
$PropagationWaitSec   = 180
$SmokeTestAttempts    = 12
$SmokeTestDelaySec    = 15
$ConnectedGraph       = $false
$ResourceProviders    = @('Microsoft.Storage', 'Microsoft.Web', 'Microsoft.Insights', 'Microsoft.OperationalInsights')
$ProviderWaitSec      = 600

# Stable default names: prefix + short hash of the subscription, so a re-run finds them again.
$Suffix = ([System.BitConverter]::ToString(
    [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes("$SubscriptionId|$ResourceGroupName"))
) -replace '-', '').Substring(0, 6).ToLowerInvariant()
if (-not $FunctionAppName)    { $FunctionAppName    = "func-$NamePrefix-$Suffix" }
if (-not $StorageAccountName) { $StorageAccountName = "st$NamePrefix$Suffix" }

# -----------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------
$FixedLogName = 'Deploy-AutopilotRegistration'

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

# -----------------------------------------------------------------------
# Helper functions
# -----------------------------------------------------------------------
function Invoke-Az {
    # Runs an Azure CLI command, stops on a non-zero exit code, returns parsed JSON (or $null).
    param([Parameter(Mandatory)][string[]]$Arguments, [switch]$AllowFailure)
    $output = & az @Arguments --only-show-errors 2>&1
    $exit   = $LASTEXITCODE
    $text   = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $err    = ($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) -join "`n"
    if ($exit -ne 0) {
        if ($AllowFailure) { return $null }
        throw "az $($Arguments[0..1] -join ' ') failed (exit $exit): $err"
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return $text | ConvertFrom-Json -Depth 20 } catch { return $text.Trim() }
}

function Invoke-GraphGetAll {
    # GET with paging; returns all items of a collection.
    param([Parameter(Mandatory)][string]$Uri)
    $items = @()
    $next  = $Uri
    while ($next) {
        $page   = Invoke-MgGraphRequest -Method GET -Uri $next -ErrorAction Stop
        $items += @($page.value)
        $next   = $page.'@odata.nextLink'
    }
    return $items
}

function Stop-Deployment {
    param([string]$Message)
    Log-Error $Message
    Log-Error "Log file: $LogFile"
    exit 1
}

function New-SharedSecret {
    return [Convert]::ToBase64String([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
}

function Get-HmacHex {
    param([string]$Secret, [string]$Text)
    $hmac = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($Secret))
    try {
        return ($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') }) -join ''
    } finally {
        $hmac.Dispose()
    }
}

# -----------------------------------------------------------------------
# 1. Tools
# -----------------------------------------------------------------------
Log-Info "=== Deploy-AutopilotRegistration started ==="
Log-Info "Resource group : $ResourceGroupName ($Location)"
Log-Info "Function App   : $FunctionAppName"
Log-Info "Storage Account: $StorageAccountName (table $NonceTableName)"

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    Stop-Deployment "Azure CLI not found. Install it first: winget install -e --id Microsoft.AzureCLI"
}
if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
    Stop-Deployment "Module Microsoft.Graph.Authentication not found. Install it first: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser"
}
foreach ($path in @($FunctionFolder, $ClientTemplate)) {
    if (-not (Test-Path -LiteralPath $path)) { Stop-Deployment "Not found: $path. Run the script from the deploy folder of the repository." }
}

try {
    # -------------------------------------------------------------------
    # 2. Sign in
    # -------------------------------------------------------------------
    $account = Invoke-Az -Arguments @('account', 'show', '-o', 'json') -AllowFailure
    if (-not $account -or $account.tenantId -ne $TenantId) {
        Log-Info "Signing in to Azure (tenant $TenantId)..."
        # Run az login directly (not captured) so its browser prompt and messages stay visible,
        # and skip the interactive subscription picker: the subscription is set below.
        $env:AZURE_CORE_LOGIN_EXPERIENCE_V2 = 'off'
        & az login --tenant $TenantId --only-show-errors -o none
        if ($LASTEXITCODE -ne 0) { Stop-Deployment "Azure sign-in failed." }
    }
    Invoke-Az -Arguments @('account', 'set', '--subscription', $SubscriptionId) | Out-Null
    Log-Info "Azure subscription set: $SubscriptionId"

    $graphScopes = @('AppRoleAssignment.ReadWrite.All', 'Application.Read.All')
    if ($AssignToGroupName) { $graphScopes += @('Group.Read.All', 'DeviceManagementScripts.ReadWrite.All') }
    # Reuse an existing Graph session for this tenant; only a session this script opened
    # is closed again at the end.
    $mgContext = Get-MgContext
    # A ReadWrite permission includes its Read counterpart; app-only sessions list their application permissions here too.
    $missingScopes = @($graphScopes | Where-Object { $mgContext -and $mgContext.Scopes -notcontains $_ -and $mgContext.Scopes -notcontains ($_ -replace '\.Read\.', '.ReadWrite.') })
    if (-not $mgContext -or $mgContext.TenantId -ne $TenantId -or $missingScopes) {
        Log-Info "Signing in to Microsoft Graph (scopes: $($graphScopes -join ', '))..."
        Connect-MgGraph -TenantId $TenantId -Scopes $graphScopes -NoWelcome -ErrorAction Stop
        $script:ConnectedGraph = $true
    } else {
        Log-Info "Using the existing Microsoft Graph session ($(if ($mgContext.Account) { $mgContext.Account } else { "app $($mgContext.AppName)" }))."
    }

    # -------------------------------------------------------------------
    # 3. Resource group, Storage Account, table
    # -------------------------------------------------------------------
    # A new subscription has most resource providers unregistered; Azure then answers
    # "SubscriptionNotFound" on storage and function calls. Register them and wait.
    foreach ($provider in $ResourceProviders) {
        $state = Invoke-Az -Arguments @('provider', 'show', '--namespace', $provider, '--query', 'registrationState', '-o', 'tsv')
        if ($state -ne 'Registered') {
            Log-Info "Registering resource provider $provider (state: $state)..."
            Invoke-Az -Arguments @('provider', 'register', '--namespace', $provider, '-o', 'none') | Out-Null
        }
    }
    $deadline = (Get-Date).AddSeconds($ProviderWaitSec)
    do {
        $pending = @($ResourceProviders | Where-Object {
            (Invoke-Az -Arguments @('provider', 'show', '--namespace', $_, '--query', 'registrationState', '-o', 'tsv')) -ne 'Registered'
        })
        if ($pending.Count -gt 0) {
            if ((Get-Date) -gt $deadline) { Stop-Deployment "Resource providers still not registered after $ProviderWaitSec seconds: $($pending -join ', '). Run the script again later." }
            Log-Info "Waiting for resource providers: $($pending -join ', ')"
            Start-Sleep -Seconds 15
        }
    } while ($pending.Count -gt 0)
    Log-Info "Resource providers registered."

    # Create the resource group only when it does not exist: a re-run with another -Location
    # (for example after "region not accepting new customers") keeps the existing group.
    if ((Invoke-Az -Arguments @('group', 'exists', '--name', $ResourceGroupName)) -ne $true) {
        Invoke-Az -Arguments @('group', 'create', '--name', $ResourceGroupName, '--location', $Location, '-o', 'none') | Out-Null
    }
    Log-Info "Resource group ready."

    $storage = Invoke-Az -Arguments @('storage', 'account', 'show', '--name', $StorageAccountName, '--resource-group', $ResourceGroupName, '-o', 'json') -AllowFailure
    if (-not $storage) {
        $nameCheck = Invoke-Az -Arguments @('storage', 'account', 'check-name', '--name', $StorageAccountName, '-o', 'json')
        if (-not $nameCheck.nameAvailable) {
            Stop-Deployment "Storage account name '$StorageAccountName' is not available ($($nameCheck.reason)). Pass -StorageAccountName with another name."
        }
        Log-Info "Creating Storage Account..."
        $storage = Invoke-Az -Arguments @('storage', 'account', 'create', '--name', $StorageAccountName, '--resource-group', $ResourceGroupName,
            '--location', $Location, '--sku', 'Standard_LRS', '--kind', 'StorageV2', '--min-tls-version', 'TLS1_2',
            '--allow-blob-public-access', 'false', '-o', 'json')
    }
    Log-Info "Storage Account ready."

    Invoke-Az -Arguments @('storage', 'table', 'create', '--name', $NonceTableName, '--account-name', $StorageAccountName, '--auth-mode', 'key', '-o', 'none') | Out-Null
    Log-Info "Table '$NonceTableName' ready."

    # -------------------------------------------------------------------
    # 4. Function App with managed identity
    # -------------------------------------------------------------------
    $app = Invoke-Az -Arguments @('functionapp', 'show', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '-o', 'json') -AllowFailure
    if (-not $app) {
        Log-Info "Creating Function App (Flex Consumption, $Runtime $RuntimeVersion)..."
        Invoke-Az -Arguments @('functionapp', 'create', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName,
            '--storage-account', $StorageAccountName, '--flexconsumption-location', $Location,
            '--runtime', $Runtime, '--runtime-version', $RuntimeVersion, '-o', 'none') | Out-Null
        $app = Invoke-Az -Arguments @('functionapp', 'show', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '-o', 'json')
    }
    # Flex Consumption apps return the host name under properties; other plans at the top level.
    $hostName = if ($app.defaultHostName) { $app.defaultHostName } else { $app.properties.defaultHostName }
    if (-not $hostName) { Stop-Deployment "Could not read the host name of Function App '$FunctionAppName'." }
    Log-Info "Function App ready: $hostName"

    $identity = Invoke-Az -Arguments @('functionapp', 'identity', 'assign', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '-o', 'json')
    $principalId = $identity.principalId
    if (-not $principalId) { Stop-Deployment "No managed identity principal ID returned." }
    Log-Info "Managed identity: $principalId"

    # -------------------------------------------------------------------
    # 5. Permissions for the managed identity
    # -------------------------------------------------------------------
    Log-Info "Waiting until the managed identity is visible in Entra ID..."
    $deadline = (Get-Date).AddSeconds($PropagationWaitSec)
    $miSp = $null
    while (-not $miSp -and (Get-Date) -lt $deadline) {
        try { $miSp = Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals/$principalId" -ErrorAction Stop } catch { Start-Sleep -Seconds 10 }
    }
    if (-not $miSp) { Stop-Deployment "Managed identity not visible in Entra ID after $PropagationWaitSec seconds. Run the script again in a few minutes." }

    $graphSp = (Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals?`$filter=appId eq '$GraphAppId'" -ErrorAction Stop).value | Select-Object -First 1
    $role    = $graphSp.appRoles | Where-Object { $_.value -eq $GraphAppRoleValue -and $_.allowedMemberTypes -contains 'Application' }
    if (-not $role) { Stop-Deployment "Graph app role $GraphAppRoleValue not found." }

    $existing = (Invoke-MgGraphRequest -Method GET -Uri "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -ErrorAction Stop).value |
        Where-Object { $_.appRoleId -eq $role.id -and $_.resourceId -eq $graphSp.id }
    if ($existing) {
        Log-Info "Graph permission $GraphAppRoleValue already granted."
    } else {
        Invoke-MgGraphRequest -Method POST -Uri "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -Body @{
            principalId = $principalId
            resourceId  = $graphSp.id
            appRoleId   = $role.id
        } -ErrorAction Stop | Out-Null
        Log-Info "Graph permission $GraphAppRoleValue granted."
    }

    $storageId = $storage.id
    $roleAssignments = # --assignee looks the identity up in Entra ID, which can lag behind; filter on the principal ID instead.
    Invoke-Az -Arguments @('role', 'assignment', 'list', '--scope', $storageId, '--role', $StorageRoleName, '--query', "[?principalId=='$principalId']", '-o', 'json')
    if ($roleAssignments -and @($roleAssignments).Count -gt 0) {
        Log-Info "Role '$StorageRoleName' already assigned."
    } else {
        Invoke-Az -Arguments @('role', 'assignment', 'create', '--assignee-object-id', $principalId, '--assignee-principal-type', 'ServicePrincipal',
            '--role', $StorageRoleName, '--scope', $storageId, '-o', 'none') | Out-Null
        Log-Info "Role '$StorageRoleName' assigned on the Storage Account."
    }

    # -------------------------------------------------------------------
    # 6. App settings
    # -------------------------------------------------------------------
    $settings = Invoke-Az -Arguments @('functionapp', 'config', 'appsettings', 'list', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '-o', 'json')
    $currentSecret = ($settings | Where-Object { $_.name -eq 'AUTOPILOT_SHARED_SECRET' }).value
    if ($currentSecret -and -not $RotateSecret) {
        $sharedSecret = $currentSecret
        Log-Info "Keeping the existing shared secret (use -RotateSecret to replace it)."
    } else {
        $sharedSecret = New-SharedSecret
        Log-Info "New shared secret generated."
    }

    # Pass the settings through a temporary file, so the secret never appears on a command line
    # (process auditing would otherwise log it).
    $settingsFile = Join-Path ([System.IO.Path]::GetTempPath()) "apreg-settings-$([guid]::NewGuid().Guid).json"
    try {
        @{
            AUTOPILOT_SHARED_SECRET    = $sharedSecret
            NONCE_STORAGE_ACCOUNT_NAME = $StorageAccountName
            NONCE_TABLE_NAME           = $NonceTableName
        } | ConvertTo-Json | Set-Content -LiteralPath $settingsFile -Encoding utf8
        Invoke-Az -Arguments @('functionapp', 'config', 'appsettings', 'set', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName,
            '--settings', "@$settingsFile", '-o', 'none') | Out-Null
    } finally {
        Remove-Item -LiteralPath $settingsFile -Force -ErrorAction SilentlyContinue
    }
    Log-Info "App settings set."

    # -------------------------------------------------------------------
    # 7. Deploy the code
    # -------------------------------------------------------------------
    $zip = Join-Path ([System.IO.Path]::GetTempPath()) "autopilot-registration-$([guid]::NewGuid().Guid).zip"
    Compress-Archive -Path (Join-Path $FunctionFolder '*') -DestinationPath $zip -Force
    try {
        Log-Info "Deploying function code..."
        Invoke-Az -Arguments @('functionapp', 'deployment', 'source', 'config-zip', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '--src', $zip, '-o', 'none') | Out-Null
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
    Log-Info "Code deployed."

    # The key is only readable once the host has started; retry like the smoke test.
    $functionKey = $null
    for ($i = 1; $i -le $SmokeTestAttempts -and -not $functionKey; $i++) {
        $functionKey = Invoke-Az -Arguments @('functionapp', 'keys', 'list', '--name', $FunctionAppName, '--resource-group', $ResourceGroupName, '--query', 'functionKeys.default', '-o', 'tsv') -AllowFailure
        if (-not $functionKey) {
            Log-Info "Function key not available yet (attempt $i of $SmokeTestAttempts). Waiting $SmokeTestDelaySec seconds."
            Start-Sleep -Seconds $SmokeTestDelaySec
        }
    }
    if (-not $functionKey) { Stop-Deployment "Could not read the default function key." }
    $functionUrl = "https://$hostName/$FunctionRoute"

    # -------------------------------------------------------------------
    # 8. Smoke test (wrong signature, expect HTTP 400, nothing is registered)
    # -------------------------------------------------------------------
    $payload = '{"manufacturer":"SmokeTest","model":"SmokeTest","serialNumber":"SMOKETEST",' +
               '"timestampUtc":"' + [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture) + 'Z","nonce":"' + [guid]::NewGuid().Guid + '"}'
    $body = @{ payload = $payload; signature = (Get-HmacHex -Secret (New-SharedSecret) -Text $payload) } | ConvertTo-Json -Compress
    $smokeOk = $false
    for ($i = 1; $i -le $SmokeTestAttempts -and -not $smokeOk; $i++) {
        try {
            Invoke-RestMethod -Method Post -Uri $functionUrl -Headers @{ 'x-functions-key' = $functionKey } -ContentType 'application/json' -Body $body -ErrorAction Stop | Out-Null
            Log-Warning "Smoke test: request with a wrong signature was accepted. Check the function."
            break
        } catch {
            $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
            $detail = $_.ErrorDetails.Message
            if ($status -eq 400 -and $detail -match 'invalid_request') {
                $smokeOk = $true
                Log-Info "Smoke test passed: function is running, configured, and rejects a wrong signature."
            } else {
                Log-Info "Smoke test attempt $i of $SmokeTestAttempts : HTTP $status. Waiting $SmokeTestDelaySec seconds (the app may still be starting)."
                Start-Sleep -Seconds $SmokeTestDelaySec
            }
        }
    }
    if (-not $smokeOk) { Stop-Deployment "Smoke test did not pass. Check the function in the Azure portal (Log stream / Application Insights)." }
    Log-Info "Note: the storage role can take up to 10 minutes and the Graph permission up to several hours to become active (docs/SETUP.md, step 8)."

    # -------------------------------------------------------------------
    # 9. Client script with the settings filled in
    # -------------------------------------------------------------------
    if (-not (Test-Path -LiteralPath $OutputFolder)) { New-Item -Path $OutputFolder -ItemType Directory -Force | Out-Null }
    $client = Get-Content -LiteralPath $ClientTemplate -Raw
    $values = [ordered]@{ FunctionUrl = $functionUrl; FunctionKey = $functionKey; SharedSecret = $sharedSecret }
    foreach ($name in $values.Keys) {
        $pattern = "(?m)^(\`$$name\s*=\s*)'[^']*'"
        if ($client -notmatch $pattern) { Stop-Deployment "Setting `$$name not found in the client template." }
        $escaped = $values[$name].Replace("'", "''")
        $client = [regex]::Replace($client, $pattern, { param($m) $m.Groups[1].Value + "'" + $escaped + "'" })
    }
    $clientPath = Join-Path $OutputFolder 'Register-CorporateIdentifier.ps1'
    [System.IO.File]::WriteAllText($clientPath, $client, [System.Text.UTF8Encoding]::new($false))
    Log-Info "Client script written: $clientPath"
    Log-Warning "That file contains the function key and the shared secret. Keep it out of source control."

    # -------------------------------------------------------------------
    # 10. Intune platform script (optional)
    # -------------------------------------------------------------------
    if ($AssignToGroupName) {
        $groupFilter = [uri]::EscapeDataString("displayName eq '$($AssignToGroupName.Replace("'", "''"))'")
        $groups = @((Invoke-MgGraphRequest -Method GET -Uri "/v1.0/groups?`$filter=$groupFilter&`$select=id,displayName").value)
        if ($groups.Count -ne 1) { Stop-Deployment "Expected exactly one group named '$AssignToGroupName', found $($groups.Count)." }
        $groupId = $groups[0].id

        $scriptBody = @{
            '@odata.type'         = '#microsoft.graph.deviceManagementScript'
            displayName           = $PlatformScriptName
            description           = 'Registers the device as a corporate identifier through the registration function.'
            scriptContent         = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($clientPath))
            runAsAccount          = 'system'
            enforceSignatureCheck = $false
            fileName              = 'Register-CorporateIdentifier.ps1'
            runAs32Bit            = $false
        }
        # Match on the exact display name here; never rely on a server-side filter,
        # because a PATCH on the wrong script would overwrite someone else's script.
        $sameName = @(Invoke-GraphGetAll -Uri '/beta/deviceManagement/deviceManagementScripts?$select=id,displayName' |
            Where-Object { $_.displayName -ceq $PlatformScriptName })
        if ($sameName.Count -gt 1) { Stop-Deployment "More than one platform script is named '$PlatformScriptName'. Pass -PlatformScriptName with a unique name." }
        $existingScript = $sameName | Select-Object -First 1
        if ($existingScript) {
            Invoke-MgGraphRequest -Method PATCH -Uri "/beta/deviceManagement/deviceManagementScripts/$($existingScript.id)" -Body $scriptBody -ErrorAction Stop | Out-Null
            $scriptId = $existingScript.id
            Log-Info "Platform script updated: $PlatformScriptName"
        } else {
            $created  = Invoke-MgGraphRequest -Method POST -Uri '/beta/deviceManagement/deviceManagementScripts' -Body $scriptBody -ErrorAction Stop
            $scriptId = $created.id
            Log-Info "Platform script created: $PlatformScriptName"
        }

        # /assign replaces all assignments: keep the existing ones and add the group if missing.
        $assignments = @(Invoke-GraphGetAll -Uri "/beta/deviceManagement/deviceManagementScripts/$scriptId/assignments")
        if ($assignments | Where-Object { $_.target.groupId -eq $groupId -and $_.target.'@odata.type' -eq '#microsoft.graph.groupAssignmentTarget' }) {
            Log-Info "Platform script already assigned to group '$AssignToGroupName'."
        } else {
            $targets = @($assignments | ForEach-Object {
                @{ '@odata.type' = '#microsoft.graph.deviceManagementScriptAssignment'; target = $_.target }
            })
            $targets += @{
                '@odata.type' = '#microsoft.graph.deviceManagementScriptAssignment'
                target        = @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = $groupId }
            }
            Invoke-MgGraphRequest -Method POST -Uri "/beta/deviceManagement/deviceManagementScripts/$scriptId/assign" -Body @{
                deviceManagementScriptAssignments = $targets
            } -ErrorAction Stop | Out-Null
            Log-Info "Platform script assigned to group '$AssignToGroupName'."
        }

        Remove-Item -LiteralPath $clientPath -Force
        Log-Info "Local copy of the client script deleted; it now lives only in Intune."
        $clientPath = "(in Intune: $PlatformScriptName)"
    } else {
        Log-Info "No -AssignToGroupName given: upload $clientPath yourself as a platform script (see docs/SETUP.md, step 9)."
    }
}
catch {
    Stop-Deployment "Deployment stopped: $($_.Exception.Message)"
}
finally {
    if ($script:ConnectedGraph) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}

Log-Info "=== Done ==="
Log-Info "Function URL : $functionUrl"
Log-Info "Client script: $clientPath"
Log-Info "Log file     : $LogFile"
exit 0
