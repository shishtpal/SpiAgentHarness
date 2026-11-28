function Assert-AgentHarnessMcpExecution {
    param([hashtable]$Execution)

    if (-not $Execution) { return }
    if ([datetime]::UtcNow -ge $Execution.DeadlineUtc) {
        throw [TimeoutException]::new('MCP execution deadline exceeded.')
    }
    if ($Execution.CancellationToken.IsCancellationRequested) {
        throw [OperationCanceledException]::new('MCP execution was canceled.')
    }
}

function Wait-AgentHarnessMcpTask {
    param([Threading.Tasks.Task]$Task, [Diagnostics.Stopwatch]$Timer, [int]$TimeoutSec, [hashtable]$Execution)

    $observed = $false
    try {
        while (-not $Task.IsCompleted) {
            Assert-AgentHarnessMcpExecution $Execution
            if ($Timer.Elapsed.TotalSeconds -ge $TimeoutSec) { throw [TimeoutException]::new('MCP request timed out.') }
            # Short waits keep PowerShell interruption responsive on the owner runspace.
            $null = [Threading.Tasks.Task]::WhenAny($Task, [Threading.Tasks.Task]::Delay(50)).GetAwaiter().GetResult()
        }
        Assert-AgentHarnessMcpExecution $Execution
        $observed = $true
        $Task.GetAwaiter().GetResult()
    }
    finally {
        # The task can still fault or return an HTTP response/stream after the owner leaves.
        if (-not $observed) { [SpiAgentHarness.AgentHarnessTaskCleanup]::ReleaseLater($Task) }
    }
}