function Write-AgentHarnessCodeModeProgress {
    # Drain script progress on the host thread; progress is host UI only, never model output.
    param([hashtable]$State, [hashtable]$Context)
    $message = $null
    while ($State.Progress.TryDequeue([ref]$message)) {
        Write-LogMessage -Message "codemode: $message" -Color DarkGray -NoTimestamp -Silent:([bool]$Context.Quiet)
    }
}