function Get-AgentHarnessCodeModeHelpers {
    # Function bodies injected into each fresh CodeMode runspace. They only touch the per-invocation collector.
    [ordered]@{
        'Write-AgentResult' = @'
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromPipeline = $true)][AllowNull()][object]$InputObject,
    [ValidateRange(1, 64)][int]$Depth = 20
)
begin {
    $items = [System.Collections.Generic.List[object]]::new()
    $piped = $MyInvocation.ExpectingInput
}
process { if ($piped) { $items.Add($InputObject) } }
end {
    # Pipeline input becomes one JSON array; an explicit -InputObject is stored exactly, without enumeration.
    $value = $InputObject
    if ($piped) { $value = $items.ToArray() }
    $warnings = $null
    try {
        $json = ConvertTo-Json -InputObject $value -Depth $Depth -Compress -EnumsAsStrings -WarningVariable warnings -WarningAction SilentlyContinue -ErrorAction Stop
    }
    catch { throw "SERIALIZATION_FAILED: Write-AgentResult could not convert the value to JSON: $($_.Exception.Message)" }
    if ($warnings) { throw "SERIALIZATION_FAILED: Write-AgentResult value exceeds JSON depth $Depth or contains a cycle. Select plain properties first." }
    $collector = $__AgentCodeModeState
    [System.Threading.Monitor]::Enter($collector.SyncRoot)
    try {
        if ($collector.ResultChars + $json.Length -gt $collector.MaxResultChars) {
            throw "BUDGET_EXCEEDED: explicit results exceed $($collector.MaxResultChars) JSON characters."
        }
        $collector.Results.Add($json)
        $collector.ResultChars += $json.Length
    }
    finally { [System.Threading.Monitor]::Exit($collector.SyncRoot) }
}
'@
        'Write-AgentProgress' = @'
[CmdletBinding()]
param([Parameter(Mandatory = $true, Position = 0, ValueFromPipeline = $true)][AllowEmptyString()][string]$Message)
process {
    if ($Message.Length -gt 500) { $Message = $Message.Substring(0, 500) + '...' }
    $__AgentCodeModeState.Progress.Enqueue($Message)
}
'@
    }
}