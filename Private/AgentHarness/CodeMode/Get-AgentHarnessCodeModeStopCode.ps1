function Get-AgentHarnessCodeModeStopCode {
    # Also injected into the script runspace. No access to the owning context.
    param([hashtable]$State)

    if ($State.DeadlineToken.IsCancellationRequested -or ($State.DeadlineUtc -and [datetime]::UtcNow -ge $State.DeadlineUtc)) { return 'TIMEOUT' }
    if ($State.CancellationToken.IsCancellationRequested) { return 'CANCELLED' }
}