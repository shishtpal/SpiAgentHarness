function Initialize-AgentHarnessTaskCleanup {
    if (-not ('SpiAgentHarness.AgentHarnessTaskCleanup' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'AgentHarnessTaskCleanup.cs') -ErrorAction Stop
    }
}