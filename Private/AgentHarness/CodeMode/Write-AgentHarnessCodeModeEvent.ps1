function Write-AgentHarnessCodeModeEvent {
    # Only owner-thread metadata goes to the existing logger and bounded invocation history.
    param([hashtable]$Context, [string]$Event, [hashtable]$Data)

    if (-not $Context.CodeModeTelemetryOuterId) { return }
    if (-not $Context.CodeModeTelemetry) { $Context.CodeModeTelemetry = [Collections.Generic.List[object]]::new() }
    $record = [ordered]@{
        event = $Event; outer_call_id = $Context.CodeModeTelemetryOuterId
        execution_id = $Context.CodeModeTelemetryExecutionId
    }
    foreach ($key in 'call_id', 'tool', 'operation', 'status', 'error_code', 'approval', 'duration_ms', 'requests',
            'output_bytes', 'truncated', 'state_bytes', 'prompt_tokens', 'completion_tokens', 'total_tokens', 'cleanup_pending') {
        $value = $Data[$key]
        if ($null -eq $value) { continue }
        if ($key -in 'prompt_tokens', 'completion_tokens', 'total_tokens' -and $value -isnot [ValueType]) { continue }
        if ($value -is [string]) { $record[$key] = $value.Substring(0, [Math]::Min(256, $value.Length)) }
        elseif ($value -is [ValueType]) { $record[$key] = $value }
    }
    $limit = if ($Context.CodeModeOptions.MaxTelemetryEvents) { $Context.CodeModeOptions.MaxTelemetryEvents } else { 512 }
    if ($Context.CodeModeTelemetry.Count -ge $limit) {
        $drop = $Context.CodeModeTelemetry.Count - $limit + 1
        $Context.CodeModeTelemetry.RemoveRange(0, $drop)
        $Context.CodeModeTelemetryOmitted = $drop + [int]$Context.CodeModeTelemetryOmitted
    }
    $Context.CodeModeTelemetry.Add($record)
    if ($Context.CodeModeLog) {
        try { $null = & $Context.CodeModeLog ('CodeMode: ' + (ConvertTo-Json -InputObject $record -Depth 5 -Compress)) }
        catch [Management.Automation.PipelineStoppedException] { throw }
        catch { } # Diagnostic logging must never replay or turn a completed effect into a tool failure.
    }
}