. "$PSScriptRoot\..\function\shared\Logging.ps1"

# Contract test: only events that are actually emitted in the code base.
$required = @(
    'RequestReceived', 'ConfigFailed', 'ParseFailed', 'BodyTypeFailed',
    'ValidationFailed', 'NonceAccepted', 'NonceReplayed', 'RequestValidated',
    'LookupImported', 'ImportStarted',
    'GraphRequest', 'GraphResponse',
    'RequestCompleted', 'InfraFailed', 'UnexpectedFailed'
)

$missing = @()
$values  = @()

foreach ($name in $required) {
    try {
        $value = [EventNames]::$name
        if ([string]::IsNullOrWhiteSpace($value)) { $missing += $name }
        else { $values += $value }
    }
    catch { $missing += $name }
}

if ($missing.Count -gt 0) {
    throw "Missing or empty event names: $($missing -join ', ')"
}

$duplicates = $values | Group-Object | Where-Object { $_.Count -gt 1 } | Select-Object -ExpandProperty Name
if ($duplicates) {
    throw "Duplicate event name values found: $($duplicates -join ', ')"
}

'EventNames contract OK'
