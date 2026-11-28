function Test-AgentHarnessCodeModeParallelTool {
    param([string]$Name, [hashtable]$Context)

    # The capability is recorded by the registry, not advertised tool metadata or custom definitions.
    if (-not $Context.CodeModeParallelHandlers -or $Context.ToolPayloadDiagnostics) { return $false }
    $registered = $Context.CodeModeParallelHandlers[$Name]
    $tool = $Context.CodeModeToolTable[$Name]
    $null -ne $registered -and [object]::ReferenceEquals($registered, $tool.Script) -and
        -not ($tool.RequiresApproval -or $tool.McpBinding -or $tool.DecisionTool -or $tool.QuestionDecisionDefinition -or
            $tool.FileWriteTool -or $tool.CodeModeTool -or $tool.OutputMustFit)
}

function New-AgentHarnessCodeModeBatchPool {
    param([int]$Throttle)

    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    foreach ($name in 'Invoke-AgentHarnessToolCall', 'Format-AgentHarnessToolArguments', 'Write-AgentHarnessBlock',
            'Write-AgentHarnessPayloadDiagnostic', 'Resolve-AgentHarnessPath') {
        $body = (Get-Item -LiteralPath "Function:$name").ScriptBlock.ToString()
        $iss.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, $body))
    }
    $pool = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool($iss)
    try {
        if (-not $pool.SetMaxRunspaces($Throttle)) { throw 'Could not set the CodeMode pool throttle.' }
        $pool.Open()
        $pool
    }
    catch { $pool.Dispose(); throw }
}

function Invoke-AgentHarnessCodeModeBatchWave {
    # At most Throttle plain-data calls are in flight. An owner-affine item cannot overlap the wave.
    param([hashtable[]]$Items, [int]$Throttle, [hashtable]$Runtime, [hashtable]$State, [hashtable]$Context)

    if (-not $Runtime.Pool) {
        try { $Runtime.Pool = New-AgentHarnessCodeModeBatchPool -Throttle $Throttle }
        catch [Management.Automation.PipelineStoppedException] { throw }
        catch {
            # No effects were started: fall back to the normal owner path if the pool is unavailable.
            foreach ($item in $Items) {
                $item.Envelope = Invoke-AgentHarnessCodeModeBatchSlot -Item $item -State $State -Context $Context
            }
            return
        }
    }
    $runs = [Collections.Generic.List[hashtable]]::new()
    $worker = {
        param($name, $id, $json, $scriptText, $root, $maxChars, [Threading.CancellationToken]$token)
        $ErrorActionPreference = 'Stop'
        $token.ThrowIfCancellationRequested()
        $table = @{}
        $table[$name] = @{ Script = [scriptblock]::Create($scriptText) }
        $call = @{ id = $id; function = @{ name = $name; arguments = $json } }
        (Invoke-AgentHarnessToolCall -Call $call -ToolTable $table -Context @{ Root = $root; Quiet = $true } -MaxOutputChars $maxChars).content
    }.ToString()
    try {
        foreach ($item in $Items) {
            $prepared = Invoke-AgentHarnessCodeModeBatchSlot -Item $item -State $State -Context $Context -Prepare
            if (-not $prepared.Call) { $item.Envelope = $prepared; continue }
            $stopCode = Get-AgentHarnessCodeModeStopCode -State $State
            if ($stopCode) {
                $item.Envelope = New-AgentHarnessCodeModeBatchError $item $stopCode 'CodeMode stopped before dispatch; the tool was not run.'
                continue
            }
            $pipeline = [PowerShell]::Create()
            $run = @{ Pipeline = $pipeline; Async = $null; Stop = $null; Observed = $false; Item = $item; Prepared = $prepared }
            $runs.Add($run)
            try {
                $pipeline.RunspacePool = $Runtime.Pool
                $null = $pipeline.AddScript($worker)
                foreach ($value in @($item.Name, $prepared.Call.id, $item.Arguments, $prepared.ScriptText,
                        [string]$Context.Root, [int]$State.MaxNestedResultChars, $State.CancellationToken)) {
                    $null = $pipeline.AddArgument($value)
                }
                if (-not $Context.Quiet) {
                    Write-AgentHarnessBlock -Title "Tool: $($item.Name)" -Text (Format-AgentHarnessToolArguments $item.Arguments) -Color Magenta
                }
                $stopCode = Get-AgentHarnessCodeModeStopCode -State $State
                if ($stopCode) {
                    $item.Envelope = New-AgentHarnessCodeModeBatchError $item $stopCode 'CodeMode stopped before dispatch; the tool was not run.'
                    continue
                }
                $run.Async = $pipeline.BeginInvoke()
            }
            catch [Management.Automation.PipelineStoppedException] { throw }
            catch { $item.Envelope = New-AgentHarnessCodeModeBatchError $item 'TOOL_FAILED' 'The batch worker could not start; the call was not replayed.' }
        }
        while (-not ($stopCode = Get-AgentHarnessCodeModeStopCode -State $State)) {
            $pending = [Collections.Generic.List[Threading.WaitHandle]]::new()
            foreach ($run in $runs) {
                if (-not $run.Async -or $run.Observed) { continue }
                if (-not $run.Async.IsCompleted) { $pending.Add($run.Async.AsyncWaitHandle); continue }
                $run.Observed = $true
                try {
                    $output = $run.Pipeline.EndInvoke($run.Async)
                    try { $text = [string]$output[0] } finally { $output.Dispose() }
                    if (Get-AgentHarnessCodeModeStopCode -State $State) { break }
                    $run.Item.Envelope = ConvertTo-AgentHarnessCodeModeNestedResult -Envelope $run.Prepared.Envelope -Content $text
                    $color = if ($run.Item.Envelope.ok) { 'Cyan' } else { 'Red' }
                    Write-AgentHarnessBlock -Title ("Result: {0} ({1:N0} chars)" -f $run.Item.Name, $text.Length) -Text $text -Color $color -Quiet:$Context.Quiet
                }
                catch [Management.Automation.PipelineStoppedException] { throw }
                catch { $run.Item.Envelope = New-AgentHarnessCodeModeBatchError $run.Item 'TOOL_FAILED' 'The batch worker failed; the call was not replayed.' }
            }
            if (-not $pending.Count) { break }
            Write-AgentHarnessCodeModeProgress -State $State -Context $Context
            $pending.Add($State.CancellationToken.WaitHandle)
            $null = [Threading.WaitHandle]::WaitAny($pending.ToArray(), 50)
        }
        foreach ($item in $Items) {
            if (-not $item.Envelope) {
                $item.Envelope = New-AgentHarnessCodeModeBatchError $item ($stopCode ?? (Get-AgentHarnessCodeModeStopCode -State $State) ?? 'CANCELLED') `
                    'No reply arrived before CodeMode stopped; this call was not replayed.'
            }
        }
    }
    finally {
        if (Stop-AgentHarnessCodeModePipelines -Runs $runs.ToArray()) {
            Close-AgentHarnessCodeModePipelines -Runs $runs.ToArray()
        }
        else {
            $State.WorkerCleanupPending = $true
            $pool = $Runtime.Pool; $Runtime.Pool = $null
            Close-AgentHarnessCodeModePipelines -Runs $runs.ToArray() -Resources @($pool) -Deferred
        }
    }
}