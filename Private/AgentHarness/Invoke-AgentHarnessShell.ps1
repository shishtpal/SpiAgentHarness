function Invoke-AgentHarnessShell {
    param(
        [string]$Command,
        [string]$WorkingDirectory,
        [ValidateRange(1, 86400)][int]$TimeoutSec = 60,
        [int]$MaxOutputChars = 8000,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
    )

    $CancellationToken.ThrowIfCancellationRequested()
    $process = New-AgentHarnessShellProcess -Command $Command -WorkingDirectory $WorkingDirectory -TimeoutSec $TimeoutSec
    try {
        Wait-AgentHarnessNativeProcess -Process $process -CancellationToken $CancellationToken
        Format-AgentHarnessShellResult -Process $process -MaxOutputChars $MaxOutputChars
    }
    finally { $process.Dispose() }
}