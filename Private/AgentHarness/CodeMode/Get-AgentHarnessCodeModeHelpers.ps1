function Get-AgentHarnessCodeModeHelpers {
    # Function bodies injected into each fresh CodeMode runspace. They only touch the per-invocation collector.
    param([switch]$EnableState, [switch]$EnableDecision)

    $helpers = [ordered]@{
        'Write-AgentResult' = @'
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromPipeline = $true)][AllowNull()][object]$InputObject,
    [ValidateRange(1, 64)][int]$Depth = 20
)
begin {
    $items = [System.Collections.Generic.List[object]]::new()
    $piped = $MyInvocation.ExpectingInput
}
process { if ($piped) { $items.Add($InputObject) } }
end {
    # Pipeline input becomes one JSON array; an explicit -InputObject is stored exactly, without enumeration.
    $value = $InputObject
    if ($piped) { $value = $items.ToArray() }
    $warnings = $null
    try {
        $json = ConvertTo-Json -InputObject $value -Depth $Depth -Compress -EnumsAsStrings -WarningVariable warnings -WarningAction SilentlyContinue -ErrorAction Stop
    }
    catch { throw "SERIALIZATION_FAILED: Write-AgentResult could not convert the value to JSON: $($_.Exception.Message)" }
    if ($warnings) { throw "SERIALIZATION_FAILED: Write-AgentResult value exceeds JSON depth $Depth or contains a cycle. Select plain properties first." }
    $collector = $__AgentCodeModeState
    [System.Threading.Monitor]::Enter($collector.SyncRoot)
    try {
        if ($collector.Closed) { return }
        if ($collector.Results.Count -ge $collector.Options.MaxResults -or $collector.ResultChars + $json.Length -gt $collector.MaxResultChars) {
            throw "BUDGET_EXCEEDED: explicit results exceed $($collector.MaxResultChars) JSON characters."
        }
        $collector.Results.Add($json)
        $collector.ResultChars += $json.Length
    }
    finally { [System.Threading.Monitor]::Exit($collector.SyncRoot) }
}
'@
        'Invoke-AgentTool' = @'
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$Name,
    [Parameter(Position = 1)][AllowNull()][object]$Arguments
)
Invoke-AgentCodeModeRequest -Name $Name -Arguments $Arguments
'@
        'Invoke-AgentTools' = @'
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][AllowEmptyCollection()][object]$Calls,
    [ValidateRange(1, 8)][int]$ThrottleLimit = 4
)
if ($Calls -isnot [array]) { throw 'INVALID_ARGUMENT: Calls must be an array of {name, arguments} entries.' }
if ($Calls.Count -gt $__AgentCodeModeState.MaxToolCalls) { throw 'BUDGET_EXCEEDED: The batch exceeds the configured bridge slots; no calls ran.' }
$r = Invoke-AgentCodeModeRequest -Name 'Invoke-AgentTools' -Operation batch -Arguments @{ calls = $Calls; throttle = $ThrottleLimit }
if (-not $r.ok) { throw "$($r.error.code): $($r.error.message)" }
, $r.data
'@
        'Find-AgentTool' = @'
[CmdletBinding()]
param([Parameter(Position = 0)][ValidateLength(0, 256)][string]$Query = '',
    [ValidateRange(1, 50)][int]$Limit = 10, [ValidateRange(0, 2147483647)][int]$Offset = 0)
$r = Invoke-AgentCodeModeRequest -Name 'Find-AgentTool' -Operation discover -Arguments @{ query = $Query; limit = $Limit; offset = $Offset }
if (-not $r.ok) { throw "$($r.error.code): $($r.error.message)" }
$r.data
'@
        'Get-AgentTools' = @'
[CmdletBinding()]
param([ValidateRange(1, 50)][int]$Limit = 10, [ValidateRange(0, 2147483647)][int]$Offset = 0)
Find-AgentTool -Limit $Limit -Offset $Offset
'@
        'Get-AgentTool' = @'
[CmdletBinding()]
param([Parameter(Mandatory = $true, Position = 0)][ValidateNotNullOrEmpty()][string]$Name)
$r = Invoke-AgentCodeModeRequest -Name 'Get-AgentTool' -Operation discover -Arguments @{ name = $Name; limit = 1; offset = 0 }
if (-not $r.ok) { throw "$($r.error.code): $($r.error.message)" }
$r.data
'@
        # Reuse the repository's plain JSON decoder for discovery: schema strings must not become dates.
        'ConvertFrom-AgentHarnessContextElement' = ${function:ConvertFrom-AgentHarnessContextElement}.ToString()
        'Get-AgentHarnessCodeModeStopCode' = ${function:Get-AgentHarnessCodeModeStopCode}.ToString()
        'Invoke-AgentCodeModeRequest' = @'
param([string]$Name, [object]$Arguments, [string]$Operation = 'invoke')
# Queue a plain-data request for the host thread and wait cancellably for its JSON envelope.
$bridge = $__AgentCodeModeState
$id = [guid]::NewGuid().ToString('N')
$fail = {
    param($code, $message)
    [ordered]@{ ok = $false; tool = $Name.Substring(0, [Math]::Min(256, $Name.Length)); call_id = $id; data = $null; error = [ordered]@{ code = $code; message = $message; retryable = $false }; truncated = $false }
}
if ($Name.Length -gt 256) { return & $fail 'INVALID_ARGUMENT' 'Tool names cannot exceed 256 characters.' }
if ($null -eq $Arguments) { $Arguments = @{} }
if ($Arguments -isnot [System.Collections.IDictionary]) { return & $fail 'INVALID_ARGUMENT' 'Arguments must be a hashtable.' }
try { $json = ConvertTo-Json -InputObject $Arguments -Depth 64 -Compress -WarningAction Stop -ErrorAction Stop }
catch {
    if ($Operation -in @('decision', 'state')) { return & $fail 'INVALID_ARGUMENT' 'Arguments could not be converted to JSON.' }
    return & $fail 'INVALID_ARGUMENT' "Arguments could not be converted to JSON: $($_.Exception.Message)"
}
if ($json.Length -gt $bridge.Options.MaxArgumentChars) { return & $fail 'INVALID_ARGUMENT' 'Arguments exceed the configured JSON character limit.' }
$request = [hashtable]::Synchronized(@{
        Id = $id; Name = $Name; Arguments = $json; Operation = $Operation; Response = $null; Done = $false; Abandoned = $false
        Signal = [System.Threading.ManualResetEventSlim]::new($false)
    })
try {
    [System.Threading.Monitor]::Enter($bridge.SyncRoot)
    try {
        $code = Get-AgentHarnessCodeModeStopCode -State $bridge
        if ($code -or $bridge.Closed) { return & $fail ($code ?? 'CANCELLED') 'CodeMode is stopping; the request was not dispatched.' }
        if ($bridge.Requests.Count -ge $bridge.Options.QueueCapacity) { return & $fail 'BUDGET_EXCEEDED' 'The CodeMode request queue is full.' }
        $bridge.Requests.Enqueue($request)
        $null = $bridge.Wake.Set()
    }
    finally { [System.Threading.Monitor]::Exit($bridge.SyncRoot) }
    while (-not $request.Signal.Wait(50)) {
        $code = Get-AgentHarnessCodeModeStopCode -State $bridge
        if (-not $code -and $bridge.Closed) { $code = 'CANCELLED' }
        if ($code) {
            [System.Threading.Monitor]::Enter($request.SyncRoot)
            try { if (-not $request.Done) { $request.Abandoned = $true } }
            finally { [System.Threading.Monitor]::Exit($request.SyncRoot) }
            if ($request.Abandoned) { return & $fail $code 'No host response arrived before the execution ended; the tool may not have run.' }
        }
    }
    if ($Operation -in @('discover', 'state', 'decision')) {
        $options = [System.Text.Json.JsonDocumentOptions]::new()
        $options.MaxDepth = 100
        $document = [System.Text.Json.JsonDocument]::Parse([string]$request.Response, $options)
        try { ConvertFrom-AgentHarnessContextElement -Element $document.RootElement }
        finally { $document.Dispose() }
    }
    else { ConvertFrom-Json -InputObject $request.Response -AsHashtable -NoEnumerate -Depth 100 }
}
finally {
    # Also runs when the pipeline is stopped mid-wait: a late host response is then rejected.
    [System.Threading.Monitor]::Enter($request.SyncRoot)
    try {
        if (-not $request.Done) { $request.Abandoned = $true }
        $request.Signal.Dispose()
    }
    finally { [System.Threading.Monitor]::Exit($request.SyncRoot) }
}
'@
        'Write-AgentProgress' = @'
[CmdletBinding()]
param([Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)][AllowEmptyString()][string]$Message)
process {
    $collector = $__AgentCodeModeState
    if (-not $collector.ProgressEnabled) { return }
    if ($Message.Length -gt $collector.Options.MaxProgressChars) { $Message = $Message.Substring(0, $collector.Options.MaxProgressChars) }
    [System.Threading.Monitor]::Enter($collector.SyncRoot)
    try {
        if (-not $collector.Closed -and $collector.Progress.Count -lt $collector.Options.MaxProgressRecords) { $collector.Progress.Enqueue($Message) }
    }
    finally { [System.Threading.Monitor]::Exit($collector.SyncRoot) }
}
'@
    }
    if ($EnableState) {
        $helpers['ConvertTo-AgentHarnessCodeModeStateJson'] = ${function:ConvertTo-AgentHarnessCodeModeStateJson}.ToString()
        $helpers['ConvertFrom-AgentHarnessContextJson'] = ${function:ConvertFrom-AgentHarnessContextJson}.ToString()
        $helpers['Save-AgentState'] = @'
[CmdletBinding()]
param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Key,
    [Parameter(Mandatory, Position = 1)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()][object]$Value)
$json = ConvertTo-AgentHarnessCodeModeStateJson -Value $Value
$r = Invoke-AgentCodeModeRequest -Name 'Save-AgentState' -Operation state -Arguments @{ action = 'save'; key = $Key; value_json = $json }
if (-not $r.ok) { throw "$($r.error.code): $($r.error.message)" }
'@
        $helpers['Get-AgentState'] = @'
[CmdletBinding()]
param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Key)
$r = Invoke-AgentCodeModeRequest -Name 'Get-AgentState' -Operation state -Arguments @{ action = 'get'; key = $Key }
if (-not $r.ok) { throw "$($r.error.code): $($r.error.message)" }
$value = $null
if ($r.data.exists) { $value = ConvertFrom-AgentHarnessContextJson -Json $r.data.value_json }
@{ exists = $r.data.exists; value = $value }
'@
        $helpers['Remove-AgentState'] = @'
[CmdletBinding()]
param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Key)
$r = Invoke-AgentCodeModeRequest -Name 'Remove-AgentState' -Operation state -Arguments @{ action = 'remove'; key = $Key }
if (-not $r.ok) { throw "$($r.error.code): $($r.error.message)" }
$r.data.removed
'@
    }
    if ($EnableDecision) {
        $helpers['Invoke-AgentDecision'] = @'
[CmdletBinding()]
param([Parameter(Mandatory, Position = 0)][string]$Name,
    [Parameter(Mandatory, Position = 1)][AllowNull()][object]$Arguments)
Invoke-AgentCodeModeRequest -Name $Name -Arguments $Arguments -Operation decision
'@
    }
    $helpers
}