function Read-AgentHarnessCodeModeConsoleKey {
    # Called on the owner thread from the existing interactive console helpers.
    param([hashtable]$Execution,
        [scriptblock]$KeyAvailable = { [Console]::KeyAvailable },
        [scriptblock]$ReadKey = { [Console]::ReadKey($true) })

    while (-not (Get-AgentHarnessCodeModeStopCode -State $Execution)) {
        if (& $KeyAvailable) {
            $key = & $ReadKey
            if (-not (Get-AgentHarnessCodeModeStopCode -State $Execution)) { return $key }
            break
        }
        [Threading.Thread]::Sleep(50)
    }
}