# Autopilot corporate identifier registration

> Part of **[Autopilot V2: from box to desk](https://github.com/AdytaNL/autopilot-v2)**, a chain of five small parts that takes a new Windows laptop from the box to the desk.

**Devices that go through Windows Autopilot device preparation add themselves to Intune's corporate
device identifiers, without Intune credentials on the device.**

**Jump to:** [Quick start](#quick-start) ·
[Setup, step by step](docs/SETUP.md) ·
[Settings](docs/SETUP.md#6-app-settings) ·
[Deploy with one script](docs/SETUP.md#option-a-one-script) ·
[Test without a device](docs/SETUP.md#8-test-without-a-device) ·
[Route at a glance](#route-at-a-glance) ·
[HTTP contract](#http-contract) ·
[Security](#what-is-on-the-device-and-what-it-can-do) ·
[Design notes](#design-notes)

## Why

Picture this. You move from classic Windows Autopilot to Autopilot device preparation. Setup gets
faster and simpler. And you decide to block personal Windows devices in Intune, because nobody should
be able to enrol their home PC into your Intune.

Then you notice something. With classic Autopilot, you registered every device up front with its
hardware hash, and Intune knew it was yours. Device preparation doesn't need that registration. Nice:
one less chore. But it also means Intune no longer knows in advance which devices are yours.

So Intune needs another way to recognise them: a list. Intune calls it **corporate device
identifiers**. For a Windows device, each entry holds three things: the manufacturer, the model and
the serial number. A made-up entry would look like "Contoso, Laptop 7, ABC123". When a device with a
matching identifier enrols, Intune marks it as corporate
([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).
For a device set up with device preparation, Intune checks the list at the moment the device enrols.
If it is on the list, it counts as corporate at that moment. If it isn't, it counts as personal.
Once you block personal enrolment, a personal device is refused. So the list becomes the front door.

Somebody has to keep that list up to date. These are the usual ways:

- **In the Intune admin centre:** upload a CSV file with manufacturer, model and serial number, one
  device per row, up to 10 files. Manual entry is not available for Windows identifiers. For more
  data, Microsoft recommends PowerShell or the Graph API
  ([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).
- **With an existing script:** Microsoft's official `Get-WindowsAutopilotInfo`
  ([PowerShell Gallery](https://www.powershellgallery.com/packages/Get-WindowsAutopilotInfo)) uploads
  the hardware hash and serial number, not corporate identifiers, and can sign in with an app
  registration. It has forks, and one of them adds corporate identifiers. Wrapped in a small script,
  that fork puts every device on the list during deployment. That is the route I used myself, and it
  works.

The catch with that second route: to run without anyone typing a password, the script signs in with
an app registration. So every device that runs it carries a credential, an app secret or a
certificate, with write access to Intune. Pull it off one laptop, and you have write access to Intune.

This project makes the list keep itself up to date, without that credential on any laptop. Every laptop that
goes through setup puts itself on the list. Your existing devices can do the same.

## When the identifier is used

Intune looks at the list at one moment: when the device enrols. Microsoft puts it plainly: "Windows
corporate identifiers only apply at enrollment time." The script runs during the device preparation
deployment, just after that moment. So the entry it adds counts from the device's next enrolment, for
example after a reset.

With personal enrolment allowed, as in the lab setup in
[FULL-CHAIN-SETUP](https://github.com/AdytaNL/autopilot-overlay/blob/main/docs/FULL-CHAIN-SETUP.md),
that order doesn't matter. After enrolment, Intune's normal Windows rules decide ownership, and for a
device preparation deployment that is corporate
([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).
The device enrols, gets set up and lands on the list.

It matters on the day you block personal devices. Device preparation only requires corporate
identifiers "if you use Intune enrollment restrictions to block personal device enrollments"
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/overview)). From then on,
a device has to be on the list before it enrols. So before you switch the block on, let the list fill
up: every device that has been through setup with this script is on it, and existing devices can run
the same script to add themselves. For brand-new laptops after that, there are two recipes:

1. **Run the script from your own image.** Call it from an answer file (unattend.xml) in the
   specialize pass of Windows Setup, which runs commands as SYSTEM
   ([Microsoft Learn](https://learn.microsoft.com/windows-hardware/customize/desktop/unattend/microsoft-windows-deployment-runsynchronous-runsynchronouscommand-path)).
   The device is then on the list before the user signs in, and enrols as corporate. This needs an
   image with your answer file and a network connection during Windows Setup. The function URL,
   function key and shared secret then sit in that image too, so guard the image the way you guard
   the script.
2. **Use Microsoft's device association.**
   [Device association](https://learn.microsoft.com/autopilot/device-preparation/device-association/overview)
   binds a device to your tenant before it enrols, backed by the TPM. You export each device's
   details during OOBE and upload them to Intune, and the device enrols as corporate even with
   personal enrolment blocked. It gets brand-new hardware past the block without an image of your
   own. This Function fills the list by itself, with no export and no upload per device. The two
   complement each other.

Corporate identifiers need Windows 11 22H2/23H2 with build 22621.3374 / 22631.3374 or later, or
Windows 10 22H2 build 19045.4598 or later
([Microsoft Learn](https://learn.microsoft.com/intune/device-enrollment/add-corporate-identifiers)).

## The idea: a counter at the town hall

Think of a counter at the town hall. You don't walk into the archive yourself. You fill in a form,
sign it and hand it over the counter. The clerk checks it and files it in the archive for you.

In this project, the laptop is the visitor. The clerk is an **Azure Function**: a small piece of
code in Azure that answers web requests. Mine has one job. It checks a laptop's form and puts that
laptop on the corporate identifier list.

To reach the counter, you need an entry ticket: the **function key**, which every laptop shares.
Azure checks it before the clerk sees anything. It gets you into the queue, nothing more. The clerk
decides from your signature whether the form is genuine.

Only the clerk goes into the archive, and he carries no password of his own for it. Azure recognises
him by his staff badge, a **managed identity**, and opens the door for him. There is no secret for you
to store, copy or renew. You give that badge one permission, and the Function writes to the list as
itself. The laptop never touches Graph. It only hands in a form.

## How it works, step by step

### 1. The laptop fills in the form

On the laptop, the work is done by a **platform script**: a PowerShell script that Intune delivers
to the device. You select it in your Autopilot device preparation policy, so it runs during setup,
as SYSTEM. It does four things.

1. **It reads which device it is.** It asks Windows (WMI) for the manufacturer, the model and the
   serial number.
2. **It checks that the serial number is real.** Some hardware ships with a placeholder instead of a
   serial number, text like `To Be Filled By O.E.M.` or `Default String`. Such text doesn't say which
   device it is, so the script refuses placeholders and stops.
3. **It fills in the form.** It puts the three values in a small piece of JSON, together with the
   current time in UTC and a random code. That random code is a **nonce**, a "number used once": a
   fresh GUID for every request.
4. **It signs the form and hands it in.** The signature uses **HMAC**. The laptop and the Function
   share one secret. The laptop runs the form and that shared secret through a calculation, and out
   comes a long code: the signature. The Function does the same calculation on the form it receives.
   If both codes match, the sender knew the shared secret and nobody changed the form on the way.
   Change ABC123 to ABC124, and the codes no longer match.

None of this needs an extra PowerShell module, so there is nothing to download during setup.

**What you see:** the log on the device,
`C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\Register-CorporateIdentifier.log`, shows the
three values the script read.

### 2. At the counter: three checks

The clerk checks every form before filing it. The cheap checks come first, so a bad form costs as
little as possible.

1. **Is the date on the form recent?** If the time in the form is more than 15 minutes off, in
   either direction, the Function refuses the request.
2. **Does the signature match?** The entry ticket says nothing about the form itself. Without a
   matching signature, nothing is processed. The Function compares the two codes in a way that
   always takes the same time, so the response time gives nobody a hint about how close a guess was.
3. **Has this form been handed in before?** The clerk keeps a register of every nonce seen so far,
   in a small table in Azure Table Storage. He doesn't look the nonce up first. He tries to add it.
   If it is already there, Table Storage refuses, and that refusal is the check. Even if two copies of
   the same form arrive at the same moment, only one gets in. The clerk uses his staff badge for this
   register too, so the register needs no storage password either.

Put the three together and see what an intercepted form is worth. Send it again two minutes later,
and the nonce is already in the register. Wait an hour, and the date is too old. Change the serial
number or the time, and the signature no longer matches. Refused, every time.

Only when all three checks pass does the Function ask for a Graph token.

### 3. Filing it: the device lands on the list

First, the clerk tidies up the values. Everything goes to upper case, and only letters and digits
stay. "Microsoft Corporation" becomes `MICROSOFTCORPORATION`, and a serial number written as
"abc-123" becomes `ABC123`. So the same laptop always produces exactly the same entry, and a second
run finds that entry instead of adding a near-copy.

Then the Function asks Graph: do you already know this device? If not, it adds the device, and it
never overwrites an existing entry. If yes, it adds nothing to the list. Either way, the laptop hears
back that it succeeded: `autopilot_import_completed` for a new entry, `autopilot_already_imported`
for a known one.

**What you see:** in the Intune admin centre, under Devices > Enrollment > Corporate device
identifiers, the device is in the list as manufacturer, model and serial number.

### 4. When the counter doesn't answer

Networks hiccup, so the laptop doesn't give up after one try. It makes up to five attempts, 30
seconds apart, and waits up to four minutes for each answer. That is slightly longer than Azure
itself keeps a web request open, so the laptop never gives up before Azure does.

Every attempt fills in a fresh form, with a new nonce and a new time. That matters in one tricky
case: a request times out on the laptop, but it actually got through to Azure. The next attempt is not a
replay, because it is a new form. The Function finds the device already on the list and answers
"already imported". Nothing is added twice.

If every attempt fails, the script fails the setup on purpose, after about 22 minutes at most. A
clear failure is better than a device that silently isn't on the list. What the user then sees is
under [HTTP contract](#http-contract).

## What a registration looks like

In my lab, during a full device preparation run on a virtual machine, the log on the device read like
this. Times are in UTC; the serial number is replaced by `<serial>` and the line with the request ID
is left out:

```
2026-12-13 16:01:17 [INFO] [SYSTEM] Response code      : autopilot_import_completed
2026-12-13 16:01:17 [INFO] [SYSTEM] Identifier         : MICROSOFTCORPORATION,VIRTUALMACHINE,<serial>
2026-12-13 16:01:17 [INFO] [SYSTEM] Device registered as corporate identifier.
2026-12-13 16:22:18 [INFO] [SYSTEM] Response code      : autopilot_already_imported
2026-12-13 16:22:18 [INFO] [SYSTEM] Device was already registered - nothing to do.
```

The script started at 16:01:12 and had its answer at 16:01:17: five seconds, on the first attempt.
The identifier is manufacturer, model and serial number; the device is a virtual machine, hence
`MICROSOFTCORPORATION,VIRTUALMACHINE`. Twenty minutes later the script ran again and the Function
recognised the device at once by manufacturer, model and serial number: `autopilot_already_imported`,
nothing written to Intune. Later that evening, exactly the same thing happened again. The first run does the
work; every run after that just nods.

In production, an identifier the Function wrote in its tidied-up form shows the status **Enrolled**
in Intune's list: Microsoft's word for a device that has completed enrolment. So Intune recognises
the entries the Function writes. And on every deployment, the deploy script hands in a wrongly signed
form on purpose and only finishes when the Function refuses it, so you know the signature check is on.

The log on the device also holds the request ID, so you can follow the same request in Application
Insights with the query under [Design notes](#design-notes).

## What is on the device, and what it can do

Every setup has a weak spot, and you should know where this one is. Nothing on the laptop can sign
in to Intune or Graph. The client script does contain three things: the function URL, the function
key and the shared HMAC secret. These are narrowly scoped secrets, not a Graph credential. With them,
someone can do exactly one thing: ask the Function to add a manufacturer/model/serial combination as
a corporate identifier. The answer says whether that identifier was new or already known, and
returns it. Nothing in Intune can be changed or deleted with them. Every request is logged with a
request ID; accepted requests are also logged with manufacturer, model and serial number.

Be clear about what that one thing means. Anyone who extracts the function key and the secret (a
local administrator on a managed device, or anyone who can read platform scripts in Intune) can
register a device of their own as corporate. So:

- treat them like any other secret: rotate them (see [docs/SETUP.md](docs/SETUP.md#rotate-the-keys))
  and keep them out of source control;
- limit who can read platform scripts in Intune;
- check new corporate identifiers now and then; the logs show every registration.

The managed identity holds `DeviceManagementServiceConfig.ReadWrite.All`, the permission the Graph
import action requires. That permission covers more than corporate identifiers: Microsoft describes it as
"Intune service properties including device enrollment and third party service connection
configuration" ([Microsoft Graph permissions reference](https://learn.microsoft.com/graph/permissions-reference)). Anyone who can deploy code to the Function App can use it, so limit Contributor
and Owner rights on its resource group to the people who already manage Intune.

## What you can do now

Remember that CSV you had to build for every new laptop? It's gone. Every laptop you set up puts
itself on the list in seconds, and your existing devices can do the same. A device that comes
back is recognised, and nothing is added twice. No Intune or Graph credential sits on a single
laptop. And on the day you block personal devices, your list is ready, and you know which recipe
gets tomorrow's brand-new laptops through.

The rest of this page is the reference for building it.

## Route at a glance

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
the overlay last, because its `overlay.ini` needs the `Staging` webhook URL and the TriggerWHfB
marker.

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

**What it costs.** The Function runs on Flex Consumption, which bills per use. Its monthly free
grant, shared by all function apps in the subscription, includes 250,000 executions and 100,000 GB-s
of compute time. Table Storage and the Application Insights logging are billed separately, by usage.
The links to Microsoft's price pages are in [docs/SETUP.md](docs/SETUP.md#before-you-start-both-options).

## Quick start

There are two ways to set it up, and both end in the same place.

**Option A: one script.** From PowerShell 7 in the `deploy` folder:

```powershell
.\Deploy-AutopilotRegistration.ps1 -TenantId <tenant-id> -SubscriptionId <subscription-id> `
    -AssignToGroupName '<device group name>'
```

It creates the Azure resources, grants the permissions, deploys the Function and checks that it
rejects a wrongly signed request, fills in the client script, uploads it to Intune and assigns it to
the group. Then run the real test and select the script in your device preparation policy. Selecting
it remains your call, so you decide when laptops start to depend on it. Details:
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

**If every attempt fails, or the Function rejects the request,** the client exits with code 1 and Intune
reports the platform script as failed. For a script selected in the device preparation policy, that
fails the whole deployment. Microsoft Learn: "If a PowerShell script fails, then the deployment fails
at this point." Win32, Microsoft Store and Enterprise App Catalog apps selected in the policy come
after the scripts, so they are not installed either
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-workflow)).
The user sees the failure page with a **Retry** button. With **Allow users to skip setup after
multiple attempts** on **Yes** there is also a **Continue anyway** button, which lets the deployment
fail, signs the user in and goes to the desktop
([Microsoft Learn](https://learn.microsoft.com/autopilot/device-preparation/tutorial/user-driven/entra-join-autopilot-policy)).
Make sure the Function passes the test in [docs/SETUP.md](docs/SETUP.md#8-test-without-a-device)
before you select the script. After Option A, SETUP shows how to read the key and the secret back
for that test.

## Design notes

- **No hardware hash.** Device preparation works with corporate identifiers: manufacturer, model and
  serial number. The client sends the raw WMI values. The Function normalises each part to upper
  case and keeps only the letters A-Z and the digits 0-9, then joins the three parts with commas. The
  same device therefore always produces the same identifier, wherever the client script runs.
- **Search, then import.** The Function searches for that identifier with Graph
  (`searchExistingIdentities`) and imports it only when nothing is found. When the import reports that
  the identifier was not imported, the Function searches again for about ten seconds. If the identifier
  turns up (for example because a request a moment earlier added it), the answer is
  `autopilot_already_imported`; otherwise it is `internal_error`. A known identifier shows in the log
  as `lookup.imported`.
- **Deterministic signing.** The client signs the exact payload string and sends it as a string field.
  The Function computes the HMAC over that same string, so signing does not depend on how the runtime
  re-serialises JSON.
- **One log channel.** Everything goes through `Write-Information` as JSON with the request ID. A new
  registration reads as one short story under one request ID: `request.received`, `nonce.accepted`,
  `request.validated`, `graph.import.started` and `request.completed`, with the Graph calls
  (`graph.request`, `graph.response`) in between. The log on the device holds the response code, the
  request ID and the identifier. One KQL query shows a full request:

```kusto
traces
| where timestamp > ago(1h)
| extend log = parse_json(message)
| where log.requestId == "<request-id>"
| project timestamp, event = tostring(log.message), properties = log.properties
| order by timestamp asc
```

## Good to know

- **Scope.** This project handles corporate identifiers, the list device preparation uses. Importing
  hardware hashes for classic Autopilot is a different job and not part of this project.
- **Housekeeping.** The nonce table keeps one small row per request. Clear it now and then if you
  like.
- **Graph beta.** The Function uses the Graph beta endpoint `deviceManagement/importedDeviceIdentities`.
  Microsoft notes that beta APIs change more often than v1.0. Both calls live in one file,
  `function/shared/Autopilot.ps1`, so that is the place to look if Microsoft changes them.

## Licence

MIT. See [LICENSE](LICENSE).
