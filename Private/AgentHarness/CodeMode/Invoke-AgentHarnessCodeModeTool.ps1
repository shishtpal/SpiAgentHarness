function Invoke-AgentHarnessCodeModeTool {
    # CodeMode: run approved raw PowerShell in a fresh, dedicated runspace; nested tool calls use the host bridge.
    # This is trusted execution with host-account privileges, not a sandbox.
    param([hashtable]$Arguments, [hashtable]$Context)

    $ErrorActionPreference = 'Stop'
    $defaultTimeout = 60
    $maxTimeout = 300
    foreach ($key in $Arguments.Keys) {
        if ($key -cnotin @('code', 'description', 'timeout_seconds')) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' "Unknown codemode argument: $key" }
    }
    if ($Context.CodeMode -notin @('On', 'Only')) { return New-AgentHarnessCodeModeError 'DISABLED' 'CodeMode is disabled for this invocation.' }
    if (-not $Context.AllowShell -or -not $Context.AllowWrite) {
        return New-AgentHarnessCodeModeError 'POLICY_DENIED' 'CodeMode requires both shell and write permission; no code was executed.'
    }
    if ($Arguments.code -isnot [string] -or [string]::IsNullOrWhiteSpace($Arguments.code)) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' 'code must be a nonblank string.' }
    if ($Arguments.code.Length -gt 1MB) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' 'code cannot exceed 1,048,576 characters.' }
    if ($Arguments.description -isnot [string] -or [string]::IsNullOrWhiteSpace($Arguments.description)) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' 'description must be a nonblank string.' }
    $timeout = $defaultTimeout
    if ($Arguments.ContainsKey('timeout_seconds')) {
        $value = $Arguments.timeout_seconds
        if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 1) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' 'timeout_seconds must be a positive integer.' }
        $timeout = [int][Math]::Min([long]$value, $maxTimeout)
    }

    # Parse without executing; syntax errors never reach approval or execution.
    $tokens = $null; $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Arguments.code, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count) {
        $messages = @($parseErrors | Select-Object -First 5 | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" })
        return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' ("PowerShell syntax error; no code was executed. " + ($messages -join '; '))
    }

    $approval = "run CodeMode PowerShell in a fresh runspace (deadline ${timeout}s, FullLanguage, not sandboxed): $($Arguments.description.Trim())`n$($Arguments.code)"
    if (-not (Confirm-AgentHarnessAction $Context $approval)) {
        return New-AgentHarnessCodeModeError 'APPROVAL_DENIED' 'The user denied this script; no code was executed.'
    }

    $limit = if ($Context.MaxToolOutputChars) { [int]$Context.MaxToolOutputChars } else { 8000 }
    $state = [hashtable]::Synchronized(@{
            Results = [Collections.Generic.List[string]]::new()
            ResultChars = 0
            MaxResultChars = [Math]::Max(65536, $limit * 4)
            Progress = [Collections.Concurrent.ConcurrentQueue[string]]::new()
            # Phase 02 tool bridge: plain-data requests drained by this (owner) thread.
            Requests = [Collections.Concurrent.ConcurrentQueue[object]]::new()
            Wake = [Threading.AutoResetEvent]::new($false)
            Closed = $false
            DeadlineUtc = [datetime]::UtcNow.AddSeconds($timeout)
            ToolCalls = 0
            MaxToolCalls = 100
            MaxNestedResultChars = [Math]::Max(65536, $limit * 4)
            Redirected = $false
        })
    $store = $Context.CodeModeState
    $transaction = if ($store) { New-AgentHarnessCodeModeStateTransaction -Store $store }
    $enableDecision = @(Get-AgentHarnessCodeModeDecisionNames -Context $Context).Count -gt 0
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    $iss.LanguageMode = [Management.Automation.PSLanguageMode]::FullLanguage
    $iss.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new('__AgentCodeModeState', $state, 'CodeMode collector', 'ReadOnly'))
    foreach ($helper in (Get-AgentHarnessCodeModeHelpers -EnableState:($null -ne $transaction) -EnableDecision:$enableDecision).GetEnumerator()) {
        $iss.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($helper.Key, $helper.Value))
    }

    $runspace = $null; $ps = $null; $async = $null; $output = $null
    $status = 'completed'; $errorInfo = $null; $abandoned = $false
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        # No host argument: interactive host prompts fail instead of waiting for input.
        $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
        $runspace.Open()
        $null = $runspace.SessionStateProxy.Path.SetLocation([Management.Automation.WildcardPattern]::Escape($Context.Root))
        $ps = [PowerShell]::Create()
        $ps.Runspace = $runspace
        $null = $ps.AddScript($Arguments.code)
        $output = [Management.Automation.PSDataCollection[psobject]]::new()
        $inputData = [Management.Automation.PSDataCollection[psobject]]::new()
        $inputData.Complete()
        $deadline = [datetime]::UtcNow.AddSeconds($timeout)
        $state.DeadlineUtc = $deadline
        $async = $ps.BeginInvoke($inputData, $output)
        $handles = [Threading.WaitHandle[]]@($async.AsyncWaitHandle, $state.Wake)
        while ([Threading.WaitHandle]::WaitAny($handles, 100) -ne 0) {
            Write-AgentHarnessCodeModeProgress -State $state -Context $Context
            Invoke-AgentHarnessCodeModeBridge -State $state -Context $Context -Transaction $transaction
            if ([datetime]::UtcNow -ge $deadline) {
                $status = 'timed_out'
                $stop = $ps.BeginStop($null, $null)
                if (-not $stop.AsyncWaitHandle.WaitOne(2000)) { $abandoned = $true }
                break
            }
        }
        # A completion observed after the deadline (e.g. after a slow host request) must not commit state.
        if ([datetime]::UtcNow -ge $deadline) { $status = 'timed_out' }
        Write-AgentHarnessCodeModeProgress -State $state -Context $Context
        $state.Closed = $true
        Invoke-AgentHarnessCodeModeBridge -State $state -Context $Context -Cancel -CancelCode $(if ($status -eq 'timed_out') { 'TIMEOUT' } else { 'CANCELLED' })
        if ($status -eq 'timed_out') {
            $message = if ($abandoned) {
                "Script exceeded ${timeout}s and did not stop cooperatively; the runspace was abandoned and may keep running until its current .NET or native call returns."
            }
            else { "Script exceeded ${timeout}s and was stopped cooperatively." }
            $errorInfo = [ordered]@{ code = 'TIMEOUT'; message = $message; retryable = $false }
        }
        else {
            try { $null = $ps.EndInvoke($async) }
            catch {
                $status = 'failed'
                $inner = $_.Exception
                while ($inner -is [Management.Automation.MethodInvocationException] -and $inner.InnerException) { $inner = $inner.InnerException }
                $errorInfo = [ordered]@{ code = 'SCRIPT_FAILED'; message = $inner.Message; retryable = $false }
                if ($inner.Message -match '^(SERIALIZATION_FAILED|BUDGET_EXCEEDED|STATE_INVALID_KEY|STATE_INVALID_VALUE|STATE_QUOTA_EXCEEDED|STATE_UNAVAILABLE): (.*)$') {
                    # Helper-raised failures carry their own stable code; helper line numbers are not script lines.
                    $errorInfo.code = $Matches[1]; $errorInfo.message = $Matches[2]
                }
                elseif ($inner -is [Management.Automation.IContainsErrorRecord] -and $inner.ErrorRecord.InvocationInfo) {
                    $errorInfo.line = $inner.ErrorRecord.InvocationInfo.ScriptLineNumber
                }
            }
        }
        if ($status -eq 'completed' -and $transaction.Dirty -and ($ps.Streams.Error.Count -or $state.Redirected)) {
            $status = 'failed'
            $errorInfo = [ordered]@{ code = 'STATE_ROLLED_BACK'; message = 'The script emitted errors or received user guidance. Staged state changes were discarded.'; retryable = $false }
        }
        $timer.Stop()
        $succeeded = $false
        $render = @{ DurationMs = $timer.ElapsedMilliseconds; State = $state; Output = $output; Streams = $ps.Streams; Limit = $limit }
        $result = Format-AgentHarnessCodeModeResult @render -Status $status -ErrorInfo $errorInfo -Succeeded ([ref]$succeeded)
        if ($succeeded -and $transaction.Dirty) {
            $commitError = Complete-AgentHarnessCodeModeStateCommit -Store $store -Transaction $transaction
            if ($commitError) { return Format-AgentHarnessCodeModeResult @render -Status failed -ErrorInfo $commitError }
        }
        $result
    }
    finally {
        $state.Closed = $true
        try { Invoke-AgentHarnessCodeModeBridge -State $state -Context $Context -Cancel } catch { }
        if (-not $abandoned) { $state.Wake.Dispose() }
        if (-not $abandoned) {
            if ($null -ne $ps) { $ps.Dispose() }
            if ($null -ne $runspace) { $runspace.Dispose() }
        }
        elseif ($null -ne $runspace) {
            try { $runspace.CloseAsync() } catch { }
        }
        if ($null -ne $output) { $output.Dispose() }
    }
}