class EventNames {
    static [string] $RequestReceived  = 'request.received'
    static [string] $ConfigFailed     = 'config.failed'
    static [string] $ParseFailed      = 'request.parse_failed'
    static [string] $BodyTypeFailed   = 'request.body_type_failed'
    static [string] $ValidationFailed = 'request.validation_failed'
    static [string] $NonceAccepted    = 'nonce.accepted'
    static [string] $NonceReplayed    = 'nonce.replayed'
    static [string] $RequestValidated = 'request.validated'
    static [string] $LookupImported   = 'lookup.imported'
    static [string] $ImportStarted    = 'graph.import.started'
    static [string] $GraphRequest     = 'graph.request'
    static [string] $GraphResponse    = 'graph.response'
    static [string] $RequestCompleted = 'request.completed'
    static [string] $InfraFailed      = 'infra.failed'
    static [string] $UnexpectedFailed = 'unexpected.failed'
}

function Normalize-LogProperties {
    param([hashtable]$Properties)

    $safe = @{}
    if ($null -eq $Properties) { return $safe }

    foreach ($entry in $Properties.GetEnumerator()) {
        $key = [string]$entry.Key
        if ([string]::IsNullOrWhiteSpace($key)) { continue }

        $value = $entry.Value
        if ($null -eq $value) { $safe[$key] = $null; continue }

        if ($value -is [string] -or $value -is [int] -or $value -is [long] -or
            $value -is [bool]   -or $value -is [double] -or $value -is [decimal]) {
            $safe[$key] = $value; continue
        }
        if ($value -is [guid])     { $safe[$key] = $value.ToString(); continue }
        if ($value -is [datetime]) { $safe[$key] = $value.ToUniversalTime().ToString('o'); continue }
        if ($value -is [enum])     { $safe[$key] = $value.ToString(); continue }

        $safe[$key] = ('<filtered:{0}>' -f $value.GetType().FullName)
    }

    return $safe
}

function Write-AppLog {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Information', 'Warning', 'Error')]
        [string]$Level,

        [string]$RequestId = '',

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Message,

        [hashtable]$Properties
    )

    $normalized = Normalize-LogProperties -Properties $Properties

    $payload = [ordered]@{
        level      = $Level
        requestId  = $RequestId
        message    = $Message
        properties = $normalized
    }

    Write-Information ($payload | ConvertTo-Json -Compress -Depth 5) -InformationAction Continue
}
