function Invoke-AgentHarnessCodeModeTool {
    param([hashtable]$Arguments, [hashtable]$Context, [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None)

    $priorId = $Context.CodeModeTelemetryOuterId
    $priorExecutionId = $Context.CodeModeTelemetryExecutionId
    $priorCallId = $Context.PayloadCallId
    $Context.CodeModeTelemetryOuterId = if ($priorCallId) { $priorCallId } else { [guid]::NewGuid().ToString('N') }
    $Context.CodeModeTelemetryExecutionId = [guid]::NewGuid().ToString('N')
    $priorRequestCount = $Context.CodeModeTelemetryRequestCount
    $Context.CodeModeTelemetryRequestCount = 0
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $text = $null
    try {
        $Context.CodeModeOptions = Get-AgentHarnessCodeModeOptions -Limits $Context.CodeModeOptions
        Write-AgentHarnessCodeModeEvent $Context 'started' @{}
        $text = Invoke-AgentHarnessCodeModeExecution -Arguments $Arguments -Context $Context -CancellationToken $CancellationToken
        $text
    }
    finally {
        $metadata = @{ duration_ms = $timer.ElapsedMilliseconds; status = 'interrupted' }
        if ($null -ne $text) {
            $metadata.output_bytes = [Text.Encoding]::UTF8.GetByteCount([string]$text)
            if ($text -like 'ERROR:*') { $metadata.status = 'rejected'; $metadata.error_code = ($text -split ':', 3)[1].Trim() }
            else {
                try {
                    $envelope = ConvertFrom-Json -InputObject $text -AsHashtable -NoEnumerate -ErrorAction Stop
                    $metadata.status = $envelope.status; $metadata.error_code = $envelope.error.code
                    $metadata.truncated = [bool]$envelope.truncated
                }
                catch { $metadata.status = 'failed' }
            }
        }
        $metadata.requests = [int]$Context.CodeModeTelemetryRequestCount
        if ($Context.CodeModeState) { $metadata.state_bytes = Get-AgentHarnessCodeModeStateBytes $Context.CodeModeState.Values }
        try { Write-AgentHarnessCodeModeEvent $Context 'finished' $metadata }
        finally {
            $Context.PayloadCallId = $priorCallId
            $Context.CodeModeTelemetryOuterId = $priorId
            $Context.CodeModeTelemetryExecutionId = $priorExecutionId
            $Context.CodeModeTelemetryRequestCount = $priorRequestCount
        }
    }
}

function Invoke-AgentHarnessCodeModeExecution {
    # CodeMode: run approved raw PowerShell in a fresh, dedicated runspace; nested tool calls use the host bridge.
    # This is trusted execution with host-account privileges, not a sandbox.
    param([hashtable]$Arguments, [hashtable]$Context, [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None)

    $ErrorActionPreference = 'Stop'
    $options = $Context.CodeModeOptions
    $defaultTimeout = $options.DefaultTimeoutSeconds
    $maxTimeout = $options.MaxTimeoutSeconds
    foreach ($key in $Arguments.Keys) {
        if ($key -cnotin @('code', 'description', 'timeout_seconds')) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' "Unknown codemode argument: $key" }
    }
    if ($Context.CodeMode -notin @('On', 'Only')) { return New-AgentHarnessCodeModeError 'DISABLED' 'CodeMode is disabled for this invocation.' }
    if (-not $Context.AllowShell -or -not $Context.AllowWrite) {
        return New-AgentHarnessCodeModeError 'POLICY_DENIED' 'CodeMode requires both shell and write permission; no code was executed.'
    }
    if ($Arguments.code -isnot [string] -or [string]::IsNullOrWhiteSpace($Arguments.code)) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' 'code must be a nonblank string.' }
    if ($Arguments.code.Length -gt $options.MaxScriptChars) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' "code cannot exceed $($options.MaxScriptChars) characters." }
    if ($Context.MaxToolOutputChars -and $Context.MaxToolOutputChars -lt 512) { return New-AgentHarnessCodeModeError 'INVALID_ARGUMENT' 'CodeMode requires MaxToolOutputChars of at least 512 to preserve its JSON envelope.' }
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

    if ($CancellationToken.IsCancellationRequested) { return New-AgentHarnessCodeModeError 'CANCELLED' 'CodeMode was cancelled before execution; no code was run.' }
    $approval = "run CodeMode PowerShell in a fresh runspace (deadline ${timeout}s, FullLanguage, not sandboxed): $($Arguments.description.Trim())`n$($Arguments.code)"
    $approved = Confirm-AgentHarnessAction $Context $approval
    Write-AgentHarnessCodeModeEvent $Context 'approval' @{ approval = $(if ($CancellationToken.IsCancellationRequested) { 'cancelled' } elseif ($approved) { if ($Context.YOLO) { 'auto_approved' } else { 'approved' } } else { 'denied' }) }
    if ($CancellationToken.IsCancellationRequested) { return New-AgentHarnessCodeModeError 'CANCELLED' 'CodeMode was cancelled before execution; no code was run.' }
    if (-not $approved) {
        return New-AgentHarnessCodeModeError 'APPROVAL_DENIED' 'The user denied this script; no code was executed.'
    }
    if ($Context.CodeMode -notin @('On', 'Only') -or -not $Context.AllowShell -or -not $Context.AllowWrite) {
        return New-AgentHarnessCodeModeError 'POLICY_DENIED' 'CodeMode permission changed during approval; no code was executed.'
    }

    $limit = if ($Context.MaxToolOutputChars) { [int]$Context.MaxToolOutputChars } else { 8000 }
    $nestedLimit = [int][Math]::Min($options.MaxNestedResultChars, [Math]::Max(65536L, 4L * $limit))
    $deadline = [datetime]::UtcNow.AddSeconds($timeout)
    $deadlineControl = [Threading.CancellationTokenSource]::new($timeout * 1000)
    $cancel = [Threading.CancellationTokenSource]::CreateLinkedTokenSource($CancellationToken, $deadlineControl.Token)
    $execution = @{ DeadlineUtc = $deadline; CancellationToken = $cancel.Token; DeadlineToken = $deadlineControl.Token;
        ShellProcessIds = [Collections.Generic.List[string]]::new() }
    $state = [hashtable]::Synchronized(@{
            Results = [Collections.Generic.List[string]]::new()
            ResultChars = 0
            MaxResultChars = [Math]::Min($nestedLimit, $options.MaxResultChars)
            Options = $options
            Progress = [Collections.Concurrent.ConcurrentQueue[string]]::new()
            ProgressEnabled = -not $Context.Quiet
            NextProgressTick = 0L
            # Only the collector and plain-data bridge are shared with the script.
            Requests = [Collections.Concurrent.ConcurrentQueue[object]]::new()
            Wake = [Threading.AutoResetEvent]::new($false)
            Closed = $false
            DeadlineUtc = $deadline
            DeadlineToken = $execution.DeadlineToken
            CancellationToken = $execution.CancellationToken
            ToolCalls = 0
            MaxToolCalls = $options.MaxBridgeRequests
            MaxNestedResultChars = $nestedLimit
            Redirected = $false
        })
    $runspace = $null; $ps = $null; $inputData = $null; $output = $null
    $run = @{ Pipeline = $null; Async = $null; Stop = $null; Observed = $false }
    $status = 'completed'; $errorInfo = $null; $abandoned = $false
    $stopCode = $null; $finished = $false
    $retention = [Collections.Generic.List[IDisposable]]::new()
    $priorExecution = $Context.CodeModeExecution
    $hadExecution = $Context.ContainsKey('CodeModeExecution')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        $Context.CodeModeExecution = $execution
        $store = $Context.CodeModeState
        $transaction = if ($store) { New-AgentHarnessCodeModeStateTransaction -Store $store }
        $enableDecision = @(Get-AgentHarnessCodeModeDecisionNames -Context $Context).Count -gt 0
        $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
        $iss.LanguageMode = [Management.Automation.PSLanguageMode]::FullLanguage
        $iss.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new('__AgentCodeModeState', $state, 'CodeMode collector', 'ReadOnly'))
        foreach ($helper in (Get-AgentHarnessCodeModeHelpers -EnableState:($null -ne $transaction) -EnableDecision:$enableDecision).GetEnumerator()) {
            $iss.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($helper.Key, $helper.Value))
        }
        # No host argument: interactive host prompts fail instead of waiting for input.
        $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
        $runspace.Open()
        $null = $runspace.SessionStateProxy.Path.SetLocation([Management.Automation.WildcardPattern]::Escape($Context.Root))
        $ps = [PowerShell]::Create()
        $run.Pipeline = $ps
        $ps.Runspace = $runspace
        $null = $ps.AddScript($Arguments.code)
        $output = [Management.Automation.PSDataCollection[psobject]]::new()
        if (-not ('SpiAgentHarness.CodeModeRetention`1' -as [type])) {
            Add-Type -Path (Join-Path $PSScriptRoot 'CodeModeRetention.cs') -ErrorAction Stop
        }
        $state.Retention = @{}
        $state.Retention.output = [SpiAgentHarness.CodeModeRetention[psobject]]::new($output, $options.MaxOutputRecords)
        $retention.Add($state.Retention.output)
        foreach ($streamName in 'Error', 'Warning', 'Information', 'Verbose', 'Debug', 'Progress') {
            $stream = $ps.Streams.$streamName
            $type = ('SpiAgentHarness.CodeModeRetention`1' -as [type]).MakeGenericType($stream.GetType().GetGenericArguments())
            $watch = [Activator]::CreateInstance($type, @($stream, [int]$options.MaxDiagnosticRecords))
            $state.Retention[$streamName.ToLowerInvariant()] = $watch
            $retention.Add($watch)
        }
        $inputData = [Management.Automation.PSDataCollection[psobject]]::new()
        $inputData.Complete()
        if (-not (Get-AgentHarnessCodeModeStopCode -State $state)) {
            $run.Async = $ps.BeginInvoke($inputData, $output)
            $handles = [Threading.WaitHandle[]]@($run.Async.AsyncWaitHandle, $cancel.Token.WaitHandle, $state.Wake)
            while (-not (Get-AgentHarnessCodeModeStopCode -State $state)) {
                if ([Threading.WaitHandle]::WaitAny($handles, 50) -lt 2) { break }
                if (Get-AgentHarnessCodeModeStopCode -State $state) { break }
                Write-AgentHarnessCodeModeProgress -State $state -Context $Context
                Invoke-AgentHarnessCodeModeBridge -State $state -Context $Context -Transaction $transaction
            }
        }
        # Close admission before stopping the script, then resolve every queued waiter.
        $stopCode = Get-AgentHarnessCodeModeStopCode -State $state
        Close-AgentHarnessCodeModeQueue -State $state -Context $Context -Code ($stopCode ?? 'CANCELLED')
        if ($stopCode) {
            $abandoned = -not (Stop-AgentHarnessCodeModePipelines -Runs @($run))
            $status = if ($stopCode -eq 'TIMEOUT') { 'timed_out' } else { 'cancelled' }
            $errorInfo = New-AgentHarnessCodeModeStopError -Code $stopCode -Seconds $timeout -CleanupPending:($abandoned -or $state.WorkerCleanupPending)
        }
        else {
            $run.Observed = $true
            try { $null = $ps.EndInvoke($run.Async) }
            catch {
                $status = 'failed'
                $inner = $_.Exception
                while ($inner -is [Management.Automation.MethodInvocationException] -and $inner.InnerException) { $inner = $inner.InnerException }
                $errorInfo = [ordered]@{ code = 'SCRIPT_FAILED'; message = $inner.Message; retryable = $false }
                if ($inner.Message -match '^(SERIALIZATION_FAILED|INVALID_ARGUMENT|BUDGET_EXCEEDED|STATE_INVALID_KEY|STATE_INVALID_VALUE|STATE_QUOTA_EXCEEDED|STATE_UNAVAILABLE): (.*)$') {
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
        Write-AgentHarnessCodeModeProgress -State $state -Context $Context
        $timer.Stop()
        $succeeded = $false
        $render = @{ DurationMs = $timer.ElapsedMilliseconds; State = $state; Output = $output; Streams = $ps.Streams; Limit = $limit }
        if ($abandoned) { $render.Output = $null; $render.Streams = @{} }
        $result = Format-AgentHarnessCodeModeResult @render -Status $status -ErrorInfo $errorInfo -Succeeded ([ref]$succeeded)
        $finished = $true
        if ($succeeded -and $transaction.Dirty) {
            $stopCode = Get-AgentHarnessCodeModeStopCode -State $state
            if ($stopCode) {
                $status = if ($stopCode -eq 'TIMEOUT') { 'timed_out' } else { 'cancelled' }
                return Format-AgentHarnessCodeModeResult @render -Status $status -ErrorInfo (New-AgentHarnessCodeModeStopError -Code $stopCode -Seconds $timeout)
            }
            $commitError = Complete-AgentHarnessCodeModeStateCommit -Store $store -Transaction $transaction
            if ($commitError) { return Format-AgentHarnessCodeModeResult @render -Status failed -ErrorInfo $commitError }
        }
        $result
    }
    finally {
        if (-not $finished -or $stopCode) {
            try { $cancel.Cancel() } catch { Write-Warning 'A CodeMode cancellation callback failed; cleanup is continuing.' -WarningAction Continue }
            foreach ($id in $execution.ShellProcessIds) {
                if ($Context.ShellProcesses -and $Context.ShellProcesses[$id]) { $Context.ShellProcesses[$id].Stop() }
            }
        }
        if ($hadExecution) { $Context.CodeModeExecution = $priorExecution }
        else { $Context.Remove('CodeModeExecution') }
        if (-not $state.Closed) { Close-AgentHarnessCodeModeQueue -State $state -Context $Context }
        $runs = @()
        if ($run.Pipeline) { $runs = @($run) }
        if (-not $finished -and -not $abandoned) { $abandoned = -not (Stop-AgentHarnessCodeModePipelines -Runs $runs) }
        $Context.CodeModeTelemetryRequestCount = $state.ToolCalls + [int]$state.DiscoveryCalls + [int]$state.StateCalls
        Close-AgentHarnessCodeModePipelines -Runs $runs -Resources ($retention.ToArray() + @($output, $inputData, $runspace, $state.Wake, $cancel, $deadlineControl)) -Deferred:$abandoned
        Write-AgentHarnessCodeModeEvent $Context 'cleanup' @{ cleanup_pending = [bool]($abandoned -or $state.WorkerCleanupPending) }
    }
}

function New-AgentHarnessCodeModeStopError {
    param([string]$Code, [int]$Seconds, [switch]$CleanupPending)

    $message = if ($Code -eq 'TIMEOUT') { "Script exceeded ${Seconds}s" } else { 'Script was cancelled' }
    if ($CleanupPending) { $message += ' and did not stop cooperatively. Cleanup is pending; a .NET or native call may still be running.' }
    elseif ($Code -eq 'TIMEOUT') { $message += ' and was stopped cooperatively.' }
    else { $message += ' and further dispatch stopped.' }
    [ordered]@{ code = $Code; message = $message; retryable = $false }
}