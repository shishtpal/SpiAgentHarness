function Invoke-AgentHarnessCodeModeBridge {
    # Drain queued requests on the host (owner) thread, sequentially. The transaction is host-only.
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
            $envelope = Invoke-AgentHarnessCodeModeNestedCall -Id $id -Name ([string]$request.Name) `
                -ArgumentsJson ([string]$request.Arguments) -State $State -Context $Context -Operation ([string]$request.Operation) -Transaction $Transaction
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
        $null = Complete-AgentHarnessCodeModeRequest -Request $request -Response $json
    }
}