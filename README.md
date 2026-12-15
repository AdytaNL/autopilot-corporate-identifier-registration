# Autopilot corporate identifier registration

> Part of **[Autopilot V2: from box to desk](https://github.com/AdytaNL/autopilot-v2)**, a chain of five small parts that takes a new Windows laptop from the box to the desk.

**Devices that go through Windows Autopilot device preparation add themselves to Intune's corporate
device identifiers, without Intune credentials on the device.**
A small client script reads manufacturer, model and serial number, signs the request and sends it to
an Azure Function. The function checks the request and imports the device as a corporate identifier
in Intune, using its own managed identity. The device never holds a Graph token, an app secret or a
certificate.

## Why

Intune keeps a list of corporate device identifiers: for Windows, the manufacturer, model and serial
number of each device. When a device with a matching identifier enrols, Intune marks it as corporate
([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).

Ways to fill that list:

- **In the Intune admin centre:** upload a CSV file with manufacturer, model and serial number, one
  device per row, up to 10 files. Manual entry is not available for Windows identifiers. For more
  data, Microsoft recommends PowerShell or the Graph API
  ([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).
- **With an existing script:** Microsoft's official `Get-WindowsAutopilotInfo`
  ([PowerShell Gallery](https://www.powershellgallery.com/packages/Get-WindowsAutopilotInfo)) uploads
  the hardware hash and serial number, not corporate identifiers, and can sign in with an app
  registration. It has forks, and one of them adds corporate identifiers. Wrapped in a small script,
  that fork puts every device on the list during deployment. That is the route I used myself.
- **The catch:** with an app-based sign-in, a credential with write access to Intune ends up on every
  device that runs the script.

This project keeps the privileged part off the device. The device only proves that its request is
fresh and signed with the shared secret; the function, with a managed identity, does the Graph call.
Think of it as a front desk: the device fills in a form and signs it, but the key to the records room
stays behind the counter.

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

## What a registration looks like

The first time a device goes through device preparation, it registers itself as a corporate device.
The function searches for its identifier, finds nothing, imports it and answers
`autopilot_import_completed`. In Application Insights, that request reads as one short story under one
request ID: `request.received`, `nonce.accepted`, `request.validated`, `graph.import.started` and
`request.completed`, with the Graph calls (`graph.request`, `graph.response`) in between.

The second time the same device comes by, for example after a reset, the function recognises it by
manufacturer, model and serial number. The search finds the identifier, the log says
`lookup.imported`, and the answer is `autopilot_already_imported`. Nothing is written to Intune; the
device simply carries on with its deployment.

On the device, `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Register-CorporateIdentifier.log`
holds the response code, the request ID and the identifier, so you can pick up the same request in
Application Insights with the query under [Design notes](#design-notes).

In my test setup, that log read like this. Times are in UTC; the serial number is replaced by
`<serial>` and the line with the request ID is left out:

```
2026-12-13 16:01:17 [INFO] [SYSTEM] Response code      : autopilot_import_completed
2026-12-13 16:01:17 [INFO] [SYSTEM] Identifier         : MICROSOFTCORPORATION,VIRTUALMACHINE,<serial>
2026-12-13 16:01:17 [INFO] [SYSTEM] Device registered as corporate identifier.
2026-12-13 16:22:18 [INFO] [SYSTEM] Response code      : autopilot_already_imported
2026-12-13 16:22:18 [INFO] [SYSTEM] Device was already registered - nothing to do.
```

The script started at 16:01:12 and had its answer at 16:01:17: five seconds, at the first attempt.
The identifier is manufacturer, model and serial number; the test device is a virtual machine, hence
`MICROSOFTCORPORATION,VIRTUALMACHINE`. Twenty minutes later the script ran again and the function
recognised the device at once: `autopilot_already_imported`, nothing to do. Later that evening,
exactly the same happened. The first run does the work; every run after that just nods.

## What is on the device, and what it can do

The client script contains the function URL, the function key and the shared HMAC secret. These are
narrowly scoped secrets, not a Graph credential. With them, someone can do exactly one thing: ask the
function to add a manufacturer/model/serial combination as a corporate identifier. The answer says
whether that identifier was new or already known, and returns it. Nothing in Intune can be changed or
deleted with them. Every request is logged with a request ID; accepted requests also with manufacturer,
model and serial number.

Be clear about what that one thing means. Anyone who extracts the function key and the secret (a
local administrator on a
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
identifier it adds is there for the device's next enrolment, for example after a reset.

Device preparation only requires corporate identifiers "if you use Intune enrollment restrictions to
block personal device enrollments"
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)). With this
script, every device that has gone through deployment is already in the list if you decide to block
personal devices later.

Existing devices can run the same script, so they are in the list before their next reset.

**Keeping personal devices blocked.** As a platform script, the client runs after enrolment, so a
new device enrols before it is in the list. With personal device enrolment blocked, it can't
enrol. To keep the block on, call the client earlier: run it from an answer file (unattend.xml) in
the specialize pass of Windows Setup, which runs commands as SYSTEM
([Microsoft Learn](https://learn.microsoft.com/windows-hardware/customize/desktop/unattend/microsoft-windows-deployment-runsynchronous-runsynchronouscommand-path)).
The device is then in the list before the user signs in, and enrols as corporate. This needs an
image with your answer file and a network connection during Windows Setup. The lab setup in
[FULL-CHAIN-SETUP](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md)
allows personal enrolment and runs the client as a platform script.

Corporate identifiers need Windows 11 22H2/23H2 with build 22621.3374 / 22631.3374 or later, or
Windows 10 22H2 build 19045.4598 or later
([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).

## The full chain

This repository is one part of a zero-touch setup for Windows Autopilot device preparation. Each part
works on its own. Used together, this is what runs in each phase:

| Phase | What runs | How it reaches the device | What it calls |
|---|---|---|---|
| **1. OOBE** (device preparation, before the desktop) | `Register-CorporateIdentifier.ps1` ([autopilot-corporate-identifier-registration](https://github.com/AdytaNL/autopilot-corporate-identifier-registration)) | Platform script, **selected** in the device preparation policy | Azure Function: adds the device as a corporate identifier |
| | `Set-ComputerName.ps1` ([intune-naming-authority](https://github.com/AdytaNL/intune-naming-authority)) | Platform script, **selected** | Azure Function: claims a unique computer name. The new name takes effect at the restart in phase 3 |
| | `Invoke-SetStaging.ps1` ([intune-staging-category](https://github.com/AdytaNL/intune-staging-category)) | Platform script, **selected** | Automation runbook webhook, `Set`: the device gets the category `Staging` |
| | AutopilotOverlay ([autopilot-overlay](https://github.com/AdytaNL/autopilot-overlay)) and the apps that must be there before the first sign-in, for example Microsoft 365 Apps | Win32 apps, **selected** | |
| **2. First sign-in** | AutopilotOverlay: a full-screen status screen that starts straight after OOBE, without a second sign-in, and waits until every check in `overlay.ini` is green | Already installed in phase 1 | |
| | The apps the overlay waits for, for example a browser and TriggerWHfB ([trigger-whfb](https://github.com/AdytaNL/trigger-whfb)) | Assigned to the device group, **not selected**, and **without** the `Staging` filter | |
| **3. All checks green** | AutopilotOverlay | | Runbook webhook `Clear` (`[StagingWebhook]`): the category `Staging` is removed. Then one restart |
| | Apps that can wait | Assigned with the `Staging` filter in Exclude mode | Arrive at the next check-in after `Clear` |
| **4. After the restart** | TriggerWHfB starts the Windows Hello for Business setup as soon as the user has a PRT. The overlay has removed itself | | |

Only the apps and scripts that are selected in the device preparation policy run during OOBE. Other
apps and scripts assigned to the device group install after the deployment
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview#enrollment-time-grouping)).
An app the overlay waits for must not get the `Staging` filter: it would only arrive after `Clear`,
and `Clear` is only sent once that app is there.

Set the parts up in this order: registration, naming authority, staging category, TriggerWHfB, and
the overlay last, because its `overlay.ini` needs the `Staging` webhook URL and the marker of
TriggerWHfB.

Step by step for the whole chain, including the groups, the assignments and the device preparation
policy: [FULL-CHAIN-SETUP.md](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md).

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

It creates the Azure resources, grants the permissions, deploys the function and checks that it
rejects a wrongly signed request, fills in the client script, uploads it to Intune and assigns it to
the group. Then run the real test and select the script in your device preparation policy. Details:
[docs/SETUP.md](docs/SETUP.md#option-a-one-script).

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

**If every attempt fails, or the function rejects the request,** the client exits with 1 and Intune
reports the platform script as failed. For a script selected in the device preparation policy, that
fails the whole deployment. Microsoft Learn: "If a PowerShell script fails, then the deployment fails
at this point." Win32, Microsoft Store and Enterprise App Catalog apps selected in the policy come
after the scripts, so they are not installed either
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-workflow)).
The user sees the failure page with a **Retry** button. With **Allow users to skip setup after
multiple attempts** on **Yes** there is also a **Continue anyway** button, which lets the deployment
fail, signs the user in and goes to the desktop
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-autopilot-policy)).
Make sure the function passes the test in [docs/SETUP.md](docs/SETUP.md#8-test-without-a-device)
before you select the script. After Option A, SETUP shows how to read the key and the secret back
for that test.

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

## Licence

MIT. See [LICENSE](LICENSE).
