function Format-AgentHarnessCodeModeResult {
    # Build one bounded JSON envelope: explicit results stay separate from incidental output and diagnostics.
    param(
        [string]$Status,
        [Collections.IDictionary]$ErrorInfo,
        [long]$DurationMs,
        [hashtable]$State,
        [object]$Output,
        [object]$Streams,
        [int]$Limit,
        [ref]$Succeeded
    )

    $itemChars = [Math]::Max(200, [int]($Limit / 8))
    $limitStream = {
        param($records)
        $list = @($records | Select-Object -First 20 | ForEach-Object { Limit-AgentHarnessText -Text ([string]$_).Trim() -Max $itemChars })
        if (@($records).Count -gt 20) { $list += "... $(@($records).Count - 20) more" }
        , $list
    }
    $results = [Collections.Generic.List[object]]::new()
    foreach ($json in $State.Results) {
        $results.Add((ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -Depth 100))
    }
    $incidental = ''
    if ($null -ne $Output -and $Output.Count) {
        $incidental = Limit-AgentHarnessText -Text ((@($Output) | Out-String -Width 200).Trim("`r", "`n")) -Max ([Math]::Max(200, [int]($Limit / 2)))
    }
    $errors = @(foreach ($record in $Streams.Error) {
            $line = if ($record.InvocationInfo -and $record.InvocationInfo.ScriptLineNumber) { "line $($record.InvocationInfo.ScriptLineNumber): " } else { '' }
            "$line$($record.Exception.Message)"
        })
    $ok = $Status -eq 'completed'
    if ($null -ne $Succeeded) { $Succeeded.Value = $ok }
    $envelope = [ordered]@{
        ok          = $ok
        status      = $Status
        error       = $ErrorInfo
        duration_ms = $DurationMs
        results     = $results.ToArray()
        output      = $incidental
        errors      = & $limitStream $errors
        warnings    = & $limitStream @($Streams.Warning | ForEach-Object { $_.Message })
        information = & $limitStream @($Streams.Information | ForEach-Object { $_.MessageData })
        truncated   = $false
    }
    # Nested bridge calls are internal telemetry; report only the attempt count.
    if ($State.ToolCalls) { $envelope.tool_calls = [int]$State.ToolCalls }
    $text = ConvertTo-Json -InputObject $envelope -Depth 100 -Compress
    if ($text.Length -le $Limit) { return $text }

    # Drop diagnostics first, then explicit results, so the envelope stays valid JSON.
    $envelope.truncated = $true
    $envelope.output = Limit-AgentHarnessText -Text $incidental -Max 200
    foreach ($name in 'information', 'warnings', 'errors') { $envelope[$name] = @($envelope[$name] | Select-Object -First 3) }
    $text = ConvertTo-Json -InputObject $envelope -Depth 100 -Compress
    if ($text.Length -le $Limit) { return $text }
    $envelope.results = @()
    $envelope.ok = $false
    if ($null -ne $Succeeded) { $Succeeded.Value = $false }
    if ($ok) {
        $envelope.error = [ordered]@{ code = 'BUDGET_EXCEEDED'; message = "Explicit results exceeded the $Limit character tool output limit and were omitted. The script already ran; write a smaller summary instead of replaying side effects."; retryable = $false }
    }
    $envelope.output = ''
    foreach ($name in 'information', 'warnings', 'errors') { $envelope[$name] = @($envelope[$name] | Select-Object -First 1 | ForEach-Object { Limit-AgentHarnessText -Text $_ -Max 200 }) }
    ConvertTo-Json -InputObject $envelope -Depth 100 -Compress
}