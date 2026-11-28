function Complete-AgentHarnessCodeModeRequest {
    # Complete a request once; late or duplicate responses are rejected.
    param([hashtable]$Request, [string]$Response)

    [Threading.Monitor]::Enter($Request.SyncRoot)
    try {
        if ($Request.Done -or $Request.Abandoned) { return $false }
        $Request.Response = $Response
        $Request.Done = $true
        $Request.Signal.Set()
        $true
    }
    finally { [Threading.Monitor]::Exit($Request.SyncRoot) }
}