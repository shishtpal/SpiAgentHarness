function New-AgentHarnessCodeModeError {
    # Pre-execution failures use the harness ERROR: convention with a stable CodeMode code.
    param([string]$Code, [string]$Message)
    "ERROR: ${Code}: $Message"
}