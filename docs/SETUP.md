# Setup

There are two ways to set this up. Both end in the same place.

- **Option A: one script.** Run `deploy/Deploy-AutopilotRegistration.ps1`. It creates and configures
  everything, tests it, and can upload the client script to Intune for you.
- **Option B: by hand.** Follow the steps below if you want to see and control every step, or if your
  organisation requires changes to go through its own tooling.

## Before you start (both options)

| You need | Why |
|---|---|
| An Azure subscription | For the Function App and the Storage Account |
| Owner (or Contributor + User Access Administrator) on that subscription | To register resource providers, create resources and assign the storage role |
| Privileged Role Administrator or Global Administrator in Entra ID | To grant a Graph application permission to the managed identity |
| Intune Administrator | To upload and assign the platform script |
| PowerShell 7.2 or later, [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) 2.60 or later and the module `Microsoft.Graph.Authentication` | The tools the steps use |
| An Entra ID device group for the client script | Normally the device group of your Autopilot device preparation profile |

```powershell
winget install -e --id Microsoft.AzureCLI
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
```

Downloaded the repository as a zip? Unblock the files first, or Windows refuses to run the scripts:

```powershell
Get-ChildItem -Recurse | Unblock-File
```

**What it costs.** Flex Consumption is billed per use. Its on-demand meters include a monthly free
grant of 100,000 GB-s and 250,000 executions per subscription
([Azure Functions pricing](https://azure.microsoft.com/pricing/details/functions/)). Table Storage is
billed per GB stored and per 10,000 transactions
([Table Storage pricing](https://azure.microsoft.com/pricing/details/storage/tables/)). Application
Insights logs go to Log Analytics, where the first 5 GB per billing account per month are free
([Azure Monitor pricing](https://azure.microsoft.com/pricing/details/monitor/)). Check the
[Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/) for your region.

---

# Option A: one script

1. Download or clone this repository.
2. Open PowerShell 7 in the `deploy` folder and run:

```powershell
.\Deploy-AutopilotRegistration.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> `
    -AssignToGroupName '<device group name>'
```

3. Sign in twice when asked: once for Azure, once for Microsoft Graph. Consent to the listed
   permissions for yourself only; leave "Consent on behalf of your organization" unticked.
4. Wait for `=== Done ===`. The script has then:
   - created the resource group, Storage Account, nonce table and Function App;
   - granted the managed identity its Graph permission and storage role;
   - set the app settings with a newly generated shared secret;
   - deployed the code and checked that the function rejects a wrongly signed request;
   - written a filled-in client script to `%USERPROFILE%\AutopilotRegistration`;
   - uploaded it to Intune as a platform script (SYSTEM, 64-bit), added your group to its
     assignments (existing assignments stay), and deleted the local copy.

5. In your device preparation profile, select the platform script under the scripts allowed during
   deployment (step 9.4 below). The deploy script does not change the profile.

Leave out `-AssignToGroupName` if you prefer to upload the client script yourself (step 9 below).

| Optional parameter | Default |
|---|---|
| `-Location` | `westeurope` |
| `-ResourceGroupName` | `rg-autopilot-registration` |
| `-NamePrefix` | `apreg` (names become `func-apreg-<hash>` and `stapreg<hash>`) |
| `-FunctionAppName`, `-StorageAccountName` | derived from the prefix |
| `-PlatformScriptName` | `Autopilot - Register corporate identifier` |
| `-OutputFolder` | `%USERPROFILE%\AutopilotRegistration` |
| `-RotateSecret` | keep the current secret; with this switch a new one is set (upload the new client script afterwards) |

Running the script again is safe: it reuses what exists and updates the rest. The log is written to
`%LOCALAPPDATA%\Microsoft\IntuneManagementExtension\Logs\Deploy-AutopilotRegistration.log`.

The filled-in client script contains the function key and the shared secret. Keep it out of source
control.

Then go to [Check that it works](#check-that-it-works).

---

# Option B: by hand

All names below are examples. Use your own resource group, region and names.

```powershell
$rg       = 'rg-autopilot-registration'
$location = 'westeurope'
$storage  = 'stautopilotreg001'        # globally unique, lower case
$table    = 'AutopilotNonces'
$app      = 'func-autopilot-registration-001'
```

## 1. Storage Account and table

```powershell
az group create --name $rg --location $location
az storage account create --name $storage --resource-group $rg --location $location --sku Standard_LRS --min-tls-version TLS1_2
az storage table create --name $table --account-name $storage --auth-mode key
```

The table stores one row per used nonce. The function inserts with a POST; an existing row returns
409 Conflict, which the function treats as a replay.

## 2. Function App

Create a Function App on the **Flex Consumption** plan with the **PowerShell 7.6** runtime.
Application Insights is created with it.

```powershell
az functionapp create --name $app --resource-group $rg --storage-account $storage `
    --flexconsumption-location $location --runtime powershell --runtime-version 7.6
```

The code has no module dependencies, so there is no `requirements.psd1` and no managed dependencies.

## 3. Managed identity

```powershell
az functionapp identity assign --name $app --resource-group $rg
$principalId = az functionapp identity show --name $app --resource-group $rg --query principalId -o tsv
```

## 4. Graph permission for the managed identity

The portal cannot grant application permissions to a managed identity, so do it with Graph
PowerShell (as a Global Administrator or Privileged Role Administrator). A new managed identity can
take a minute to appear in Entra ID; if the last command returns 404, wait and run it again.

```powershell
Connect-MgGraph -Scopes 'AppRoleAssignment.ReadWrite.All','Application.Read.All'

$graphSp = (Invoke-MgGraphRequest GET "/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'").value[0]
$role    = $graphSp.appRoles | Where-Object { $_.value -eq 'DeviceManagementServiceConfig.ReadWrite.All' }

Invoke-MgGraphRequest POST "/v1.0/servicePrincipals/$principalId/appRoleAssignments" -Body @{
    principalId = $principalId
    resourceId  = $graphSp.id
    appRoleId   = $role.id
}
```

## 5. Storage permission for the managed identity

```powershell
$storageId = az storage account show --name $storage --resource-group $rg --query id -o tsv
az role assignment create --assignee-object-id $principalId --assignee-principal-type ServicePrincipal `
    --role 'Storage Table Data Contributor' --scope $storageId
```

## 6. App settings

Generate a shared secret (at least 32 random bytes) and store the same value in the client later.
The secret ends up on the command line here; if your organisation audits command lines, use
`--settings @settings.json` with a temporary file instead (the deploy script does that).

```powershell
$secret = [Convert]::ToBase64String([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32))

az functionapp config appsettings set --name $app --resource-group $rg --settings `
    "AUTOPILOT_SHARED_SECRET=$secret" `
    "NONCE_STORAGE_ACCOUNT_NAME=$storage" `
    "NONCE_TABLE_NAME=$table"
```

| Setting | Meaning |
|---|---|
| `AUTOPILOT_SHARED_SECRET` | HMAC key shared with the client script |
| `NONCE_STORAGE_ACCOUNT_NAME` | Storage Account for the nonce table |
| `NONCE_TABLE_NAME` | Table name |

For production, consider a Key Vault reference for `AUTOPILOT_SHARED_SECRET`.

## 7. Deploy

Run this from the root folder of the repository.

```powershell
Compress-Archive -Path .\function\* -DestinationPath .\function.zip -Force
az functionapp deployment source config-zip --name $app --resource-group $rg --src .\function.zip
$key = az functionapp keys list --name $app --resource-group $rg --query functionKeys.default -o tsv
```

## 8. Test without a device

Run this from any machine, with the values from steps 6 and 7. Use a test serial number and run the whole
block twice: the first run imports it, the second reports it as already known (running only the last
line again sends the same nonce and returns `replayed_nonce`). Delete the test identifier in Intune
afterwards (Devices > Enrollment > Corporate device identifiers).

```powershell
$url = "https://$(az functionapp list --resource-group $rg --query "[?name=='$app'].defaultHostName" -o tsv)/api/autopilot/register"
$payload = '{"manufacturer":"Contoso","model":"Test Model","serialNumber":"TEST-0001","timestampUtc":"' +
           [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss') + 'Z","nonce":"' + [guid]::NewGuid() + '"}'
$hmac = [System.Security.Cryptography.HMACSHA256]::new([Text.Encoding]::UTF8.GetBytes($secret))
$sig  = ($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes($payload)) | ForEach-Object { $_.ToString('x2') }) -join ''
Invoke-RestMethod -Method Post -Uri $url -Headers @{ 'x-functions-key' = $key } -ContentType 'application/json' `
    -Body (@{ payload = $payload; signature = $sig } | ConvertTo-Json -Compress)
```

Expected: `autopilot_import_completed`, then `autopilot_already_imported`. Until the new permissions
are active, the first call may return `internal_error`. An Azure role assignment, such as the storage
role, can take up to 10 minutes to take effect
([Microsoft Learn](https://learn.microsoft.com/azure/role-based-access-control/troubleshooting)).
Managed identity tokens are cached for around 24 hours, so if the function fetched a token before a
permission was granted, it can take several hours before the function has that permission
([Microsoft Learn](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations)).
Wait until this test passes before you test with a real device: the client script makes five
attempts, 30 seconds apart. Sending
the same body twice returns `replayed_nonce`; changing one character of the payload returns
`invalid_request`.

## 9. Client script in Intune

1. Copy `client/Register-CorporateIdentifier.ps1` and fill in the Settings block: function URL,
   function key and shared secret. The script stops with an error while placeholders are
   left.
2. Intune admin center > Devices > Windows > Scripts and remediations > Platform scripts > Add:
   - Run this script using the logged on credentials: **No** (runs as SYSTEM)
   - Run script in 64-bit PowerShell host: **Yes**
3. Assign it to the device group of your Autopilot device preparation profile. You can also assign
   it to existing Windows devices, so they are known as corporate devices before they are reset.
4. In the device preparation profile, select the script under the scripts allowed during deployment.
   Only selected scripts run during the deployment; other scripts assigned to the device group run
   after it ([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)).

The script logs to `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Register-CorporateIdentifier.log`.

---

# Check that it works

1. Reset or provision a test device through your Autopilot device preparation profile.
2. On the device, open
   `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Register-CorporateIdentifier.log`.
   The last lines show `Device registered as corporate identifier.` or `Device was already registered`.
3. In the Intune admin center, go to Devices > Enrollment > Corporate device identifiers. The device
   is listed as manufacturer, model and serial number.
4. In Application Insights, the request ID from the log shows every step of that request:

```kusto
traces
| where timestamp > ago(1h)
| extend log = parse_json(message)
| where log.requestId == "<request-id>"
| project timestamp, event = tostring(log.message), properties = log.properties
| order by timestamp asc
```

---

# Rotate the keys

- **Shared secret:** run the deploy script again with `-RotateSecret` (and `-AssignToGroupName`, so the
  platform script in Intune gets the new value). By hand: set a new `AUTOPILOT_SHARED_SECRET` and
  upload a client script with the same value.
- **Function key:** `az functionapp keys set --name <app> --resource-group <rg> --key-type functionKeys --key-name default`
  (a new value is generated), then upload the client script with the new key.

Devices that run the old script between the two steps get `invalid_request` and log it; they register
on their next run.

# Troubleshooting

| What you see | Likely cause |
|---|---|
| The deploy script stops at the smoke test | The app is still starting; run the script again in a few minutes |
| `internal_error` right after setup | The storage role or Graph permission is not active yet (see step 8) |
| `invalid_request` from a device | Wrong key or secret in the client, or device clock more than 15 minutes off |
| `az storage table create` or the Function App fails | An Azure Policy that forbids shared key access on storage accounts |
| "The selected region is currently not accepting new customers" | Pick another region with `-Location`, for example `swedencentral` or `northeurope`, and run the script again |
| "SubscriptionNotFound" on a brand-new subscription | Resource providers are not registered yet; the deploy script registers them, by hand: `az provider register --namespace Microsoft.Web` (and Microsoft.Storage, Microsoft.Insights, Microsoft.OperationalInsights) |
| The script will not start after download | Run `Unblock-File`, or check the execution policy |

The request ID from the client log or the HTTP response finds every step in Application Insights
(query under [Check that it works](#check-that-it-works)).

# Remove everything

```powershell
az group delete --name <resource-group> --yes
```

Then delete the platform script in Intune and, if you want, the test identifiers under Devices >
Enrollment > Corporate device identifiers. The Graph permission disappears with the managed identity.
