function Invoke-AgentHarnessCodeModeBridge {
    # Dispatch from the owner thread. Only a batch's audited text workers may overlap.
    # Requests are plain data; only strings cross the runspace boundary in either direction.
    param([hashtable]$State, [hashtable]$Context, [hashtable]$Transaction, [switch]$Cancel, [string]$CancelCode = 'CANCELLED')

    $request = $null
    while ($State.Requests.TryDequeue([ref]$request)) {
        $id = [string]$request.Id
        if ($Cancel) {
            $envelope = [ordered]@{
                ok = $false; tool = [string]$request.Name; call_id = $id; data = $null; truncated = $false
                error = [ordered]@{ code = $CancelCode; message = 'The CodeMode execution ended before this tool call was dispatched; the tool was not run.'; retryable = $false }
            }
        }
        else {
            [Threading.Monitor]::Enter($request.SyncRoot)
            try { $skip = $request.Abandoned } finally { [Threading.Monitor]::Exit($request.SyncRoot) }
            if ($skip) { continue } # The worker stopped waiting; never run a tool nobody will observe.
            if ($request.Operation -eq 'batch') {
                try { $json = Invoke-AgentHarnessCodeModeBatch -Request $request -State $State -Context $Context }
                catch [Management.Automation.PipelineStoppedException] { throw }
                catch {
                    $json = ConvertTo-Json -InputObject (New-AgentHarnessCodeModeBatchError $request 'TOOL_FAILED' 'The batch dispatcher failed; no calls were replayed.') -Compress
                }
                $null = Complete-AgentHarnessCodeModeRequest -Request $request -Response $json
                break
            }
            $envelope = Invoke-AgentHarnessCodeModeNestedCall -Id $id -Name ([string]$request.Name) `
                -ArgumentsJson ([string]$request.Arguments) -State $State -Context $Context -Operation ([string]$request.Operation) -Transaction $Transaction
            $stopCode = Get-AgentHarnessCodeModeStopCode -State $State
            if ($stopCode) {
                $envelope = New-AgentHarnessCodeModeBatchError $request $stopCode 'CodeMode stopped before this reply. Tool effects may already have occurred; the call was not replayed.'
            }
        }
        try { $json = ConvertTo-Json -InputObject $envelope -Depth 100 -Compress -WarningAction Stop -ErrorAction Stop }
        catch {
            $json = ConvertTo-Json -Compress -InputObject ([ordered]@{
                    ok = $false; tool = [string]$request.Name; call_id = $id; data = $null; truncated = $false
                    error = [ordered]@{ code = 'SERIALIZATION_FAILED'; message = 'The tool result could not be converted to JSON within depth 100.'; retryable = $false }
                })
        }
        if ($request.Operation -eq 'discover' -and $json.Length -gt $State.MaxNestedResultChars) {
            $json = ConvertTo-Json -Compress -InputObject @{
                ok = $false; data = $null
                error = @{ code = 'BUDGET_EXCEEDED'; message = 'Discovery response exceeds the size limit. Request a smaller page or increase MaxToolOutputChars.' }
            }
        }
        elseif ($json.Length -gt $State.MaxNestedResultChars -and ($request.Operation -eq 'decision' -or
                ($Context.CodeModeToolTable -and $Context.CodeModeToolTable[[string]$request.Name].QuestionDecisionDefinition))) {
            $json = ConvertTo-Json -Compress -InputObject @{
                ok = $false; tool = [string]$request.Name; call_id = $id; data = $null; truncated = $true
                error = @{ code = 'BUDGET_EXCEEDED'; message = 'Decision result exceeds the bridge size limit; no partial decision was returned.'; retryable = $false }
            }
        }
        elseif ($State.MaxNestedResultChars -gt 0 -and $json.Length -gt $State.MaxNestedResultChars) {
            $json = ConvertTo-Json -InputObject (New-AgentHarnessCodeModeBatchError $request 'BUDGET_EXCEEDED' 'The serialized bridge reply exceeded its limit and was omitted.' -Truncated) -Compress
        }
        if (-not $Cancel) {
            Write-AgentHarnessCodeModeEvent $Context 'reply' @{
                call_id = $id; tool = [string]$request.Name; operation = [string]$request.Operation
                output_bytes = [Text.Encoding]::UTF8.GetByteCount($json)
            }
        }
        $null = Complete-AgentHarnessCodeModeRequest -Request $request -Response $json
        if (-not $Cancel) { break }
    }
}

function Close-AgentHarnessCodeModeQueue {
    param([hashtable]$State, [hashtable]$Context, [string]$Code = 'CANCELLED')

    # Use the same gate as enqueue; no new waiter can race the drain or wake a disposed event.
    [Threading.Monitor]::Enter($State.SyncRoot)
    try { $State.Closed = $true } finally { [Threading.Monitor]::Exit($State.SyncRoot) }
    Invoke-AgentHarnessCodeModeBridge -State $State -Context $Context -Cancel -CancelCode $Code
}