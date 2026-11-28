function Write-AgentHarnessCodeModeProgress {
    # Drain script progress on the host thread; progress is host UI only, never model output.
    param([hashtable]$State, [hashtable]$Context)
    if ($Context.Quiet -or $State.Progress.IsEmpty) { return }
    $now = [Diagnostics.Stopwatch]::GetTimestamp()
    if ($now -lt $State.NextProgressTick) { return }
    $State.NextProgressTick = $now + [Diagnostics.Stopwatch]::Frequency / 4
    $message = $null
    for ($i = 0; $i -lt 4 -and $State.Progress.TryDequeue([ref]$message); $i++) {
        Write-LogMessage -Message "codemode: $message" -Color DarkGray -NoTimestamp
    }
}