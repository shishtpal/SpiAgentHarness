function Get-AgentHarnessCodeModeDecisionDefinition {
    param([string]$Name, [object]$Tool, [hashtable]$Context)

    $definition = $Tool.QuestionDecisionDefinition
    if ($definition -and $Context.DecisionState.Definitions -and
        [object]::ReferenceEquals($definition, $Context.DecisionState.Definitions[$Name].Definition) -and
        (Test-AgentHarnessCodeModeMetadata -Name $Name -Tool $Tool)) { $definition }
}

function Test-AgentHarnessCodeModeDecisionCredential {
    param([Collections.IDictionary]$Definition)
    $profile = $Definition.config.profiles[$Definition.config.active_profile]
    -not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($profile.key_env_var))
}

function Get-AgentHarnessCodeModeDecisionNames {
    param([hashtable]$Context)
    $table = $Context.CodeModeToolTable
    foreach ($name in $table.Keys) {
        $definition = Get-AgentHarnessCodeModeDecisionDefinition -Name $name -Tool $table[$name] -Context $Context
        if ($definition -and (Test-AgentHarnessCodeModeDecisionCredential -Definition $definition)) { $name }
    }
}

function Invoke-AgentHarnessCodeModeDecision {
    # The live tool entry selects a fixed authorized question profile. Never dispatch a chat request here.
    param([Collections.IDictionary]$Envelope, [object]$Tool, [string]$ArgumentsJson, [hashtable]$State, [hashtable]$Context)

    $fail = {
        param($code, $message, [bool]$retryable = $false)
        $Envelope.error = [ordered]@{ code = $code; message = $message; retryable = $retryable }
        $Envelope
    }
    if ($code = Get-AgentHarnessCodeModeStopCode -State $State) { return & $fail $code 'CodeMode stopped before the decision request was sent.' }
    $definition = Get-AgentHarnessCodeModeDecisionDefinition -Name $Envelope.tool -Tool $Tool -Context $Context
    if (-not $definition -or -not (Test-AgentHarnessCodeModeDecisionCredential -Definition $definition)) {
        return & $fail 'DECISION_UNAVAILABLE' 'No authorized, credentialed question decision tool with that exact name is available. Check the decision configuration.'
    }
    try {
        $arguments = ConvertFrom-AgentHarnessContextJson -Json $ArgumentsJson -MaxDepth 65
        if ($arguments -isnot [hashtable] -or -not $arguments.ContainsKey('state') -or -not $arguments.ContainsKey('questions') -or
            @($arguments.Keys | Where-Object { $_ -cnotin 'state', 'questions', 'attachments' }).Count -or
            ($arguments.ContainsKey('attachments') -and ($arguments.attachments -isnot [array] -or
                @($arguments.attachments | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count))) {
            throw 'Expected state, questions and optional image attachments.'
        }
        Assert-AgentHarnessDecisionSchema -Value $arguments -Schema $definition.tool.function.parameters
        $options = Get-AgentHarnessDecisionOptions -Config $definition.config -Attachment $arguments.attachments -Root $Context.Root
        $request = New-DecisionModelRequest -State $arguments.state -Questions $arguments.questions -Model $options.Model `
            -Attachment $options.Attachment -Protocol $options.Protocol
    }
    catch { return & $fail 'INVALID_ARGUMENT' 'Invalid decision request. Use the registered tool schema and supported choice, noul or score questions; check attachment paths and input limits.' }
    if (($State.DeadlineUtc - [datetime]::UtcNow).TotalSeconds -lt 1) {
        return & $fail 'TIMEOUT' 'Not enough CodeMode time remains for a decision request; nothing was sent.'
    }
    # Use the transient approval prompt, not tool traces or prompt history, to show the evidence.
    # The payload is already built, so files cannot change between approval and transmission.
    $attachments = if ($options.Attachment.Count) { $options.Attachment -join "`n" } else { '(none)' }
    $approval = "send this decision request to [$($options.Provider)] $($options.Model) ($($options.DecisionUri)). The attached image contents, if any, will also be sent.`nArguments (state, questions, optional attachments):`n$ArgumentsJson`nImage paths:`n$attachments"
    if ($code = Get-AgentHarnessCodeModeStopCode -State $State) { return & $fail $code 'CodeMode stopped before the decision request was sent.' }
    $approved = Confirm-AgentHarnessAction $Context $approval
    if (-not $approved -and $Context.ApprovalFeedback) { $State.Redirected = $true }
    if ($code = Get-AgentHarnessCodeModeStopCode -State $State) { return & $fail $code 'CodeMode stopped during decision approval; nothing was sent.' }
    if (-not $approved) { return & $fail 'APPROVAL_DENIED' 'The user did not approve this decision request; nothing was sent.' }
    if (($State.DeadlineUtc - [datetime]::UtcNow).TotalSeconds -lt 1) {
        return & $fail 'TIMEOUT' 'Not enough CodeMode time remained after approval; nothing was sent.'
    }
    try {
        $connection = Get-DecisionModelProviderConfig -Provider $options.Provider -DecisionUri $options.DecisionUri -KeyEnvVar $options.KeyEnvVar
    }
    catch { return & $fail 'DECISION_UNAVAILABLE' 'The configured decision endpoint or credential is unavailable.' }
    try {
        $result = Invoke-DecisionModelPreparedRequest -Request $request -Connection $connection -Provider $options.Provider `
            -Model $options.Model -Protocol $options.Protocol -TimeoutSec $options.TimeoutSec -MaxRetries $options.MaxRetries `
            -Log {} -DeadlineUtc $State.DeadlineUtc -CancellationToken $State.CancellationToken
    }
    catch {
        if ($_.Exception -is [Management.Automation.PipelineStoppedException]) { throw }
        if ($code = Get-AgentHarnessCodeModeStopCode -State $State) { return & $fail $code 'CodeMode stopped before the decision completed; the provider may have processed it.' }
        if ($_.Exception -is [TimeoutException]) {
            return & $fail 'TIMEOUT' 'The decision request did not complete within its deadline; the provider may have processed it.'
        }
        $status = $_.Exception.Data['Status']
        if ($status -eq 404) { return & $fail 'DECISION_UNAVAILABLE' 'The configured decision model or endpoint was not found.' }
        $retryable = $status -eq 429 -or ($status -ge 500 -and $status -lt 600)
        return & $fail 'DECISION_FAILED' 'The decision provider failed or returned an invalid result. Check the configured model, credentials and provider status.' $retryable
    }
    if ($code = Get-AgentHarnessCodeModeStopCode -State $State) { return & $fail $code 'CodeMode stopped before the decision completed; the provider may have processed it.' }
    # Record once even if the script later fails or the reply is too large for the bridge.
    if ($null -eq $Context.CodeModeDecisionUsage) { $Context.CodeModeDecisionUsage = [Collections.Generic.List[object]]::new() }
    $Context.CodeModeDecisionUsage.Add(@{
            Tool = $Envelope.tool; CallId = $Envelope.call_id; Provider = $result.Provider
            RequestedModel = $result.RequestedModel; Model = $result.Model; Usage = $result.Usage
        })
    $usage = $result.Usage
    Write-AgentHarnessCodeModeEvent $Context 'decision_usage' @{
        call_id = $Envelope.call_id; tool = $Envelope.tool
        prompt_tokens = $usage.prompt_tokens ?? $usage.input_tokens
        completion_tokens = $usage.completion_tokens ?? $usage.output_tokens
        total_tokens = $usage.total_tokens
    }
    $Envelope.ok = $true
    $Envelope.data = $result | Select-Object Answers, Summary, RequestedModel, Model, Provider, ServedBy, Id, Usage, ElapsedMilliseconds
    $Envelope
}