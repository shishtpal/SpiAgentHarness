function Initialize-AgentHarnessMcpIoTypes {
    Initialize-AgentHarnessTaskCleanup
    if (-not ('SpiAgentHarness.McpLineReader' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'McpLineReader.cs') -ErrorAction Stop
    }
}

function New-AgentHarnessMcpReader {
    param([IO.StreamReader]$Reader, [int]$MaxResponseChars)

    Initialize-AgentHarnessMcpIoTypes
    [SpiAgentHarness.McpLineReader]::new($Reader, $MaxResponseChars)
}