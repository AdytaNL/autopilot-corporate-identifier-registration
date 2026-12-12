# Autopilot corporate identifier registration

**Devices that go through Windows Autopilot device preparation add themselves to Intune's corporate
device identifiers, without Intune credentials on the device.**
A small client script reads manufacturer, model and serial number, signs the request and sends it to
an Azure Function. The function checks the request and imports the device as a corporate identifier
in Intune, using its own managed identity. The device never holds a Graph token, an app secret or a
certificate.

## Why

Intune keeps a list of corporate device identifiers: for Windows, the manufacturer, model and serial
number of each device. When a device with a matching identifier enrolls, Intune marks it as corporate
([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).

Ways to fill that list:

- **In the Intune admin center:** upload a CSV file with manufacturer, model and serial number, one
  device per row, up to 10 files. Manual entry is not available for Windows identifiers. For more
  data, Microsoft recommends PowerShell or the Graph API
  ([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).
- **With a community script:** Andrew Taylor's community edition of `Get-WindowsAutopilotInfo`
  ([andrew-s-taylor/WindowsAutopilotInfo](https://github.com/andrew-s-taylor/WindowsAutopilotInfo))
  can add corporate identifiers (`-Identifier`) and can sign in with an app registration (an app
  secret or a certificate). Run from a small wrapper during deployment, it adds every device
  automatically.
- **The catch:** with an app-based sign-in, a credential with write access to Intune ends up on every
  device that runs the script.

This project keeps the privileged part off the device. The device only proves that its request is
fresh and signed with the shared secret; the function, with a managed identity, does the Graph call.

```
Device (platform script, SYSTEM)
  reads manufacturer, model, serial (WMI)
  builds payload + timestamp + nonce, signs it (HMAC-SHA256)
        |
        |  HTTPS POST /api/autopilot/register   (function key + signed payload)
        v
Azure Function (Flex Consumption, PowerShell 7.6, system-assigned managed identity)
  1. format, timestamp within 15 minutes, signature (constant-time)
  2. nonce used once (insert in Table Storage, 409 = replay)
  3. normalise to MANUFACTURER,MODEL,SERIAL and search for it (Graph beta searchExistingIdentities)
  4. import if not found (Graph beta importDeviceIdentityList)
        |
        v
Intune: Devices > Enrollment > Corporate device identifiers
```

## What is on the device, and what it can do

The client script contains the function URL, the function key and the shared HMAC secret. These are
narrowly scoped secrets, not a Graph credential. With them, someone can do exactly one thing: ask the
function to add a manufacturer/model/serial combination as a corporate identifier. The answer says
whether that identifier was new or already known, and returns it. Nothing in Intune can be changed or
deleted with them. Every request is logged with a request ID; accepted requests also with manufacturer,
model and serial number.

Be clear about what that one thing means. Anyone who extracts the function key and the secret (a local administrator on a
managed device, or anyone who can read platform scripts in Intune) can register a device of their
own as corporate. So:

- treat them like any other secret: rotate them (see [docs/SETUP.md](docs/SETUP.md#rotate-the-keys))
  and keep them out of source control;
- limit who can read platform scripts in Intune;
- look at new corporate identifiers now and then; the logs show every registration.

The managed identity holds `DeviceManagementServiceConfig.ReadWrite.All`, the permission the Graph
import action requires. That permission covers more than corporate identifiers: Microsoft describes it as
"Intune service properties including device enrollment and third party service connection
configuration" ([Microsoft Graph permissions reference](https://learn.microsoft.com/graph/permissions-reference)). Anyone who can deploy code to the Function App can use it, so keep Contributor
and Owner rights on its resource group to the people who already manage Intune.

## When the identifier is used

Microsoft Learn: "Windows corporate identifiers only apply at enrollment time." The client runs as a
platform script during the device preparation deployment, after the device has enrolled. The
identifier it adds is there for the device's next enrollment, for example after a reset.

Device preparation only requires corporate identifiers "if you use Intune enrollment restrictions to
block personal device enrollments"
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)). With this
script, every device that has gone through deployment is already in the list if you decide to block
personal devices later.

Existing devices can run the same script, so they are in the list before their next reset.

Corporate identifiers need Windows 11 22H2/23H2 with build 22621.3374 / 22631.3374 or later, or
Windows 10 22H2 build 19045.4598 or later
([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).

## Repository layout

```
function/                     Azure Function app (deploy this folder)
  host.json
  RegisterAutopilot/          POST /api/autopilot/register (authLevel: function)
  shared/
    Exceptions.ps1            typed exceptions: validation, replay, infrastructure
    Logging.ps1               structured JSON logging (Application Insights)
    Security.ps1              parsing, HMAC, timestamp
    Graph.ps1                 managed identity tokens, Graph calls with correlation headers
    Autopilot.ps1             corporate identifier normalisation, search, import
    Nonce.ps1                 replay protection in Table Storage
client/
  Register-CorporateIdentifier.ps1   device script (Intune platform script)
deploy/
  Deploy-AutopilotRegistration.ps1   one-script setup (Azure, permissions, code, test, Intune)
tests/
  EventNames_Tests.ps1        contract test for the log event names
docs/
  SETUP.md                    setup: one script, or step by step by hand
```

## Requirements

- Intune and an Azure subscription.
- Windows Autopilot device preparation (Autopilot V2).
- Rights to create a Function App and a Storage Account, and to grant a Graph application
  permission to a managed identity.

## Quick start

**Option A: one script.** From PowerShell 7 in the `deploy` folder:

```powershell
.\Deploy-AutopilotRegistration.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> `
    -AssignToGroupName '<device group name>'
```

It creates the Azure resources, grants the permissions, deploys and tests the function, fills in the
client script, uploads it to Intune and assigns it to the group. Then select the script in your
device preparation profile. Details: [docs/SETUP.md](docs/SETUP.md#option-a-one-script).

**Option B: by hand.** Every step with the commands: [docs/SETUP.md](docs/SETUP.md#option-b-by-hand).

## HTTP contract

| Situation | HTTP | `code` |
|---|---|---|
| New identifier imported | 200 | `autopilot_import_completed` |
| Identifier already known | 200 | `autopilot_already_imported` |
| Missing field, bad format, bad signature, expired timestamp | 400 | `invalid_request` |
| Nonce already used | 400 | `replayed_nonce` |
| Configuration, Storage or Graph error | 500 | `internal_error` |

Every response contains `success`, `code` and `requestId`; the `X-Request-Id` header carries the same
ID. A successful response also contains `identifier`. The client retries on 5xx, 408, 429 and network
errors, and stops on any other 4xx.

## Design notes

- **No hardware hash.** Device preparation works with corporate identifiers: manufacturer, model and
  serial number. The client sends the raw WMI values. The function normalises each part to upper
  case and keeps only the letters A-Z and the digits 0-9, then joins the three parts with commas. The
  same device therefore always gives the same identifier, wherever the client script runs.
- **Search, then import.** The function searches for that identifier with Graph
  (`searchExistingIdentities`) and imports it only when nothing is found. When the import reports that
  the identifier was not imported, the function searches again for about ten seconds. If the identifier
  turns up (for example because a request a moment earlier added it), the answer is
  `autopilot_already_imported`; otherwise it is `internal_error`.
- **Deterministic signing.** The client signs the exact payload string and sends it as a string field.
  The function computes the HMAC over that same string, so signing does not depend on how the runtime
  re-serialises JSON.
- **One log channel.** Everything goes through `Write-Information` as JSON with the request ID, so one
  KQL query shows a full request:

```kusto
traces
| where timestamp > ago(1h)
| extend log = parse_json(message)
| where log.requestId == "<request-id>"
| project timestamp, event = tostring(log.message), properties = log.properties
| order by timestamp asc
```

## Limitations

- Corporate identifiers only (device preparation). Hardware hash import for classic Autopilot is not
  included.
- The nonce table keeps one small row per request; clear it now and then if you like.
- Uses the Graph beta endpoint `deviceManagement/importedDeviceIdentities`. Microsoft notes that beta
  APIs change more often than v1.0.

## License

MIT. See [LICENSE](LICENSE).
