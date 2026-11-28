function Invoke-AgentHarnessCodeModeNestedCall {
    param([string]$Id, [string]$Name, [string]$ArgumentsJson, [hashtable]$State, [hashtable]$Context,
        [string]$Operation = 'invoke', [hashtable]$Transaction, [switch]$Reserved, [switch]$Prepare)

    $priorCallId = $Context.PayloadCallId
    $priorNestedId = $Context.CodeModeTelemetryNestedId
    $Context.CodeModeTelemetryNestedId = $Id
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $result = $null
    try {
        $result = Invoke-AgentHarnessCodeModeNestedExecution @PSBoundParameters
        $result
    }
    finally {
        $Context.PayloadCallId = $priorCallId
        $Context.CodeModeTelemetryNestedId = $priorNestedId
        if (-not $Prepare -and -not $Reserved) {
            Write-AgentHarnessCodeModeEvent $Context 'request' @{
                call_id = $Id; tool = $Name; operation = $Operation; duration_ms = $timer.ElapsedMilliseconds
                status = $(if ($result.ok) { 'completed' } else { 'failed' }); error_code = $result.error.code
                truncated = [bool]$result.truncated
            }
        }
    }
}

function Invoke-AgentHarnessCodeModeNestedExecution {
    # Host-thread side of Invoke-AgentTool: policy, budget, schema validation, then the existing dispatcher.
    # Returns a normalized envelope as an ordered dictionary.
    param([string]$Id, [string]$Name, [string]$ArgumentsJson, [hashtable]$State, [hashtable]$Context,
        [string]$Operation = 'invoke', [hashtable]$Transaction, [switch]$Reserved, [switch]$Prepare)

    $envelope = [ordered]@{ ok = $false; tool = $Name.Substring(0, [Math]::Min(256, $Name.Length)); call_id = $Id; data = $null; error = $null; truncated = $false }
    $fail = {
        param($code, $message, $retryable = $false)
        $envelope.error = [ordered]@{ code = $code; message = $message; retryable = [bool]$retryable }
        $envelope
    }
    if ($Name.Length -gt 256) { return & $fail 'INVALID_ARGUMENT' 'Tool names cannot exceed 256 characters.' }

    # Batches reserve all slots up front. Single attempts are still counted even if denied or invalid.
    if (-not $Reserved) {
        switch ($Operation) {
            'discover' { $State.DiscoveryCalls = 1 + [int]$State.DiscoveryCalls }
            'state' { $State.StateCalls = 1 + [int]$State.StateCalls }
            default { $State.ToolCalls++ }
        }
        if (($State.ToolCalls + [int]$State.DiscoveryCalls + [int]$State.StateCalls) -gt $State.MaxToolCalls) {
            return & $fail 'BUDGET_EXCEEDED' "This execution exceeded $($State.MaxToolCalls) bridge requests."
        }
    }
    $stopCode = Get-AgentHarnessCodeModeStopCode -State $State
    if ($stopCode) { return & $fail $stopCode 'The CodeMode execution stopped before dispatch; the tool was not run.' }
    if ($Context.CodeMode -notin @('On', 'Only') -or -not $Context.AllowShell -or -not $Context.AllowWrite) { return & $fail 'POLICY_DENIED' 'CodeMode is no longer permitted; the tool was not run.' }
    if ($State.Redirected) { return & $fail 'APPROVAL_DENIED' 'The user supplied guidance at an earlier approval prompt; remaining nested calls are skipped.' }
    if ($Operation -eq 'state') {
        return Invoke-AgentHarnessCodeModeStateRequest -Envelope $envelope -ArgumentsJson $ArgumentsJson -Transaction $Transaction -Options $State.Options
    }
    $toolTable = $Context.CodeModeToolTable
    if ($Operation -eq 'discover') {
        try { $query = ConvertFrom-Json -InputObject $ArgumentsJson -AsHashtable -NoEnumerate -ErrorAction Stop }
        catch { $query = $null }
        $pageLimit = if ($State.Options) { $State.Options.MaxDiscoveryPageSize } else { 50 }
        $queryLimit = if ($State.Options) { $State.Options.MaxDiscoveryQueryChars } else { 256 }
        if ($query -isnot [hashtable] -or $query.limit -lt 1 -or $query.limit -gt $pageLimit -or
            $query.offset -lt 0 -or $query.offset -gt [int]::MaxValue -or ([string]$query.query).Length -gt $queryLimit) {
            return & $fail 'INVALID_ARGUMENT' 'Invalid discovery request.'
        }
        $envelope.data = Get-AgentHarnessCodeModeDiscovery -Arguments $query -ToolTable $toolTable
        $envelope.ok = $true
        return $envelope
    }
    if ([string]::IsNullOrWhiteSpace($Name)) { return & $fail 'INVALID_ARGUMENT' 'Name must be a nonblank registered tool name.' }
    # Names are exact: the registry dictionary itself compares keys case-insensitively.
    $tool = if ($toolTable -and @($toolTable.Keys) -ccontains $Name) { $toolTable[$Name] } else { $null }
    if ($Name -ceq 'codemode' -or ($tool -and $tool.CodeModeTool)) { return & $fail 'RECURSION_DENIED' 'CodeMode cannot invoke codemode recursively.' }
    if ($Operation -eq 'decision' -or $tool.QuestionDecisionDefinition) {
        return Invoke-AgentHarnessCodeModeDecision -Envelope $envelope -Tool $tool -ArgumentsJson $ArgumentsJson -State $State -Context $Context
    }
    if (-not (Test-AgentHarnessCodeModeMetadata -Name $Name -Tool $tool)) {
        return & $fail 'TOOL_NOT_FOUND' 'No authorized tool with that exact, case-sensitive name was found.'
    }

    try { $arguments = ConvertFrom-Json -InputObject $ArgumentsJson -AsHashtable -NoEnumerate -ErrorAction Stop }
    catch { $arguments = $null }
    if ($arguments -isnot [hashtable]) { return & $fail 'INVALID_ARGUMENT' 'Arguments must be a hashtable (JSON object).' }
    $schemaError = Test-AgentHarnessCodeModeArguments -Json $ArgumentsJson -Arguments $arguments -Schema $tool.Parameters
    if ($schemaError) { return & $fail 'INVALID_ARGUMENT' $schemaError }

    # Reuse the existing dispatcher: tool scripts keep their own approval prompts and output conventions.
    $call = @{ id = "codemode_$Id"; type = 'function'; function = @{ name = $Name; arguments = $ArgumentsJson } }
    if ($Prepare) { return @{ Call = $call; Envelope = $envelope; ScriptText = $tool.Script.ToString() } }
    $stopCode = Get-AgentHarnessCodeModeStopCode -State $State
    if ($stopCode) { return & $fail $stopCode 'The CodeMode execution stopped before dispatch; the tool was not run.' }
    $priorMedia = $Context._PendingToolMedia
    $mediaOmitted = $false
    try {
        $message = Invoke-AgentHarnessToolCall -Call $call -ToolTable $toolTable -Context $Context -MaxOutputChars $State.MaxNestedResultChars
    }
    catch [Management.Automation.PipelineStoppedException] { throw }
    catch { return & $fail 'TOOL_FAILED' "Dispatcher failed: $($_.Exception.Message)" }
    finally {
        if ($Context.ApprovalFeedback) { $State.Redirected = $true }
        if (-not [object]::ReferenceEquals($Context._PendingToolMedia, $priorMedia)) {
            # Nested media cannot be attached to the single outer result; keep only the placeholder text.
            $Context._PendingToolMedia = $priorMedia
            $mediaOmitted = $true
        }
    }
    $stopCode = Get-AgentHarnessCodeModeStopCode -State $State
    if ($stopCode) { return & $fail $stopCode 'The tool did not return before CodeMode stopped. Its effects may already have occurred; it was not replayed.' }
    ConvertTo-AgentHarnessCodeModeNestedResult -Envelope $envelope -Content ([string]$message.content) -Redirected:$State.Redirected -MediaOmitted:$mediaOmitted
}

function ConvertTo-AgentHarnessCodeModeNestedResult {
    param([Collections.IDictionary]$Envelope, [string]$Content, [switch]$Redirected, [switch]$MediaOmitted)

    $envelope.truncated = $content -match '\n\.\.\.\[truncated \d+ chars\]$'
    if ($content -like 'ERROR:*' -or $content -like 'Denied:*') {
        $text = ($content -replace '^(ERROR|Denied):\s*', '').Trim()
        $code = if ($content -like 'Denied:*' -or $text -match '^the user denied\b') { 'APPROVAL_DENIED' } else { 'TOOL_FAILED' }
        if ($Redirected) { $code = 'APPROVAL_DENIED' }
        $envelope.error = [ordered]@{ code = $code; message = Limit-AgentHarnessText -Text $text -Max 2000; retryable = $false }
        return $envelope
    }
    $envelope.ok = $true
    $data = $content
    $trimmed = $content.Trim()
    if (-not $envelope.truncated -and ($trimmed.StartsWith('{') -or $trimmed.StartsWith('['))) {
        # Structured tool output is returned as data rather than as JSON text.
        try { $data = ConvertFrom-Json -InputObject $trimmed -AsHashtable -NoEnumerate -Depth 100 -ErrorAction Stop } catch { $data = $content }
    }
    $envelope.data = $data
    if ($mediaOmitted) { $envelope.media_omitted = $true }
    $envelope
}