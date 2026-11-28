function Write-AgentHarnessMcpLine {
    param([hashtable]$Connection, [string]$Json, [Diagnostics.Stopwatch]$Timer, [hashtable]$Execution, [hashtable]$Dispatch)

    Assert-AgentHarnessMcpExecution $Execution
    $Dispatch.Writing = $true
    $Dispatch.Started = $true
    $writer = $Connection.Process.StandardInput
    Wait-AgentHarnessMcpTask -Task ($writer.WriteLineAsync($Json)) -Timer $Timer -TimeoutSec $Connection.TimeoutSec -Execution $Execution | Out-Null
    Assert-AgentHarnessMcpExecution $Execution
    Wait-AgentHarnessMcpTask -Task ($writer.FlushAsync()) -Timer $Timer -TimeoutSec $Connection.TimeoutSec -Execution $Execution | Out-Null
    $Dispatch.Writing = $false
}

function Stop-AgentHarnessMcpStdioRequest {
    param([hashtable]$Connection, [hashtable]$Message, [hashtable]$Dispatch)

    # Never write over an outstanding write or send a cancellation for a notification.
    if ($Dispatch.Writing -or -not $Message.ContainsKey('id')) { return }
    $cancelTask = $null
    try {
        $json = @{ jsonrpc = '2.0'; method = 'notifications/cancelled'; params = @{ requestId = $Message.id; reason = 'Request interrupted.' } } | ConvertTo-Json -Compress
        $cancelTask = $Connection.Process.StandardInput.WriteLineAsync($json)
        $null = [Threading.Tasks.Task]::WhenAny($cancelTask, [Threading.Tasks.Task]::Delay(100)).GetAwaiter().GetResult()
    }
    catch [Management.Automation.PipelineStoppedException] { throw }
    catch { }
    finally { if ($cancelTask) { [SpiAgentHarness.AgentHarnessTaskCleanup]::ReleaseLater($cancelTask) } }
}

function Invoke-AgentHarnessMcpRequest {
    param([hashtable]$Connection, [string]$Method, [hashtable]$Parameters = @{}, [switch]$Notification, [hashtable]$Execution)

    $ErrorActionPreference = 'Stop'
    Assert-AgentHarnessMcpExecution $Execution
    if ($Connection.Closed) { throw 'MCP connection is closed. Start a new harness invocation to reconnect.' }
    Initialize-AgentHarnessMcpIoTypes
    $dispatch = @{ Started = $false; Writing = $false; Completed = $false }
    $Connection.NextId++
    $message = @{ jsonrpc = '2.0'; method = $Method; params = $Parameters.Clone() }
    if (-not $Notification) { $message.id = $Connection.NextId }
    if ($Connection.ProtocolVersion -eq '2026-07-28') {
        $message.params['_meta'] = @{
            'io.modelcontextprotocol/protocolVersion' = $Connection.ProtocolVersion
            'io.modelcontextprotocol/clientInfo' = @{ name = 'SpiAgentHarness'; version = '1.0.0' }
            'io.modelcontextprotocol/clientCapabilities' = @{}
        }
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        if ($Connection.Transport -eq 'stdio') {
            $json = $message | ConvertTo-Json -Depth 100 -Compress
            Write-AgentHarnessMcpLine -Connection $Connection -Json $json -Timer $timer -Execution $Execution -Dispatch $dispatch
            if (-not $Notification) {
                $response = Read-AgentHarnessMcpResponse -Reader $Connection.Reader -Connection $Connection -Id $message.id -Timer $timer -Execution $Execution -Dispatch $dispatch
            }
        }
        else {
            $response = Invoke-AgentHarnessMcpHttp -Connection $Connection -Message $message -Timer $timer -Notification:$Notification -Execution $Execution -Dispatch $dispatch
        }
        $dispatch.Completed = $true
        Assert-AgentHarnessMcpExecution $Execution
        if ($Notification) { return }
        if ($response.ContainsKey('error')) {
            if ($response.error -isnot [hashtable] -or $response.error.code -isnot [ValueType] -or
                $response.error.code -is [bool] -or [double]$response.error.code -lt [int]::MinValue -or
                [double]$response.error.code -gt [int]::MaxValue -or [double]$response.error.code -ne [Math]::Truncate([double]$response.error.code)) {
                throw 'Invalid MCP error code.'
            }
            # Server error messages/data can echo authentication. Only expose the code.
            $code = [int]$response.error.code
            $ex = [Exception]::new("MCP '$($Connection.Name)' request '$Method' failed (JSON-RPC $code).")
            $ex.Data['McpCode'] = $code
            if ($response.__HttpStatus) { $ex.Data['HttpStatus'] = $response.__HttpStatus }
            if ($response.error.data.supported) { $ex.Data['SupportedVersions'] = $response.error.data.supported }
            throw $ex
        }
        if (-not $response.ContainsKey('result') -or $response.result -isnot [hashtable]) { throw 'MCP response must contain a result object.' }
        return $response.result
    }
    catch [Management.Automation.PipelineStoppedException] {
        if ($dispatch.Started -and -not $dispatch.Completed -and $Connection.Transport -eq 'stdio') {
            Close-AgentHarnessMcpConnection -Connection $Connection -AbortStdio
        }
        throw
    }
    catch {
        $expired = $Execution -and [datetime]::UtcNow -ge $Execution.DeadlineUtc
        $canceled = $Execution -and $Execution.CancellationToken.IsCancellationRequested
        $timedOut = $expired -or $_.Exception -is [TimeoutException]
        if ($canceled -or $timedOut) {
            if ($dispatch.Started -and -not $dispatch.Completed -and $Connection.Transport -eq 'stdio') {
                try { Stop-AgentHarnessMcpStdioRequest -Connection $Connection -Message $message -Dispatch $dispatch }
                finally { Close-AgentHarnessMcpConnection -Connection $Connection -AbortStdio }
            }
            if (-not $Execution) {
                # Retain existing non-CodeMode timeout behavior and diagnostics.
                Close-AgentHarnessMcpConnection -Connection $Connection
                throw "MCP '$($Connection.Name)' transport failed; the connection was closed. Calls are not retried."
            }
            # HTTP requests have isolated response streams; the canceled exchange is disposed by the transport.
            $detail = if ($dispatch.Started) { ' Its outcome may be unknown. It was not retried.' } else { ' It was not dispatched.' }
            if ($timedOut) { throw [TimeoutException]::new('MCP request timed out.' + $detail) }
            throw [OperationCanceledException]::new('MCP request was canceled.' + $detail)
        }
        if ($_.Exception.Data.Contains('McpCode') -or $_.Exception.Data.Contains('HttpStatus')) { throw }
        if ($Execution -and -not $dispatch.Started) { throw 'MCP request setup failed; nothing was dispatched.' }
        # A malformed stream cannot safely be reused.
        Close-AgentHarnessMcpConnection -Connection $Connection -AbortStdio:($Connection.Transport -eq 'stdio' -and $dispatch.Writing)
        throw "MCP '$($Connection.Name)' transport failed; the connection was closed. Calls are not retried."
    }
    finally { $timer.Stop() }
}