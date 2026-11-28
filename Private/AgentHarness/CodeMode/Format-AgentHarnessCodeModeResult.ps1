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

    $itemChars = [Math]::Max(32, [int]($Limit / 8))
    $recordLimit = if ($State.Options) { $State.Options.MaxDiagnosticRecords } else { 20 }
    $omitted = [ordered]@{}
    $fieldTruncated = $false
    $clipped = @{ Value = $false }
    $limitStream = {
        param($records)
        $list = @($records | Select-Object -First $recordLimit | ForEach-Object {
                $value = ([string]$_).Trim()
                if ($value.Length -gt $itemChars) { $clipped.Value = $true }
                Limit-AgentHarnessText -Text $value -Max $itemChars
            })
        , $list
    }
    $results = [Collections.Generic.List[object]]::new()
    foreach ($json in $State.Results) {
        $results.Add((ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -Depth 100))
    }
    $incidental = ''
    if ($null -ne $Output -and $Output.Count) {
        $rawText = (@($Output) | Out-String -Width 200).Trim("`r", "`n")
        $outputLimit = [Math]::Max(32, [int]($Limit / 2))
        if ($rawText.Length -gt $outputLimit) { $fieldTruncated = $true }
        $incidental = Limit-AgentHarnessText -Text $rawText -Max $outputLimit
    }
    $errors = @(foreach ($record in $Streams.Error) {
            $line = if ($record.InvocationInfo -and $record.InvocationInfo.ScriptLineNumber) { "line $($record.InvocationInfo.ScriptLineNumber): " } else { '' }
            "$line$($record.Exception.Message)"
        })
    $ok = $Status -eq 'completed'
    foreach ($name in 'output', 'errors', 'warnings', 'information', 'verbose', 'debug', 'progress') {
        $retentionName = switch ($name) { 'errors' { 'error' } 'warnings' { 'warning' } default { $name } }
        $lost = if ($State.Retention -and $State.Retention[$retentionName]) { $State.Retention[$retentionName].Omitted } else { 0L }
        if ($lost -gt 0) { $omitted[$name] = $lost }
    }
    if ($ErrorInfo) {
        $copy = [ordered]@{}
        foreach ($key in $ErrorInfo.Keys) { $copy[$key] = $ErrorInfo[$key] }
        if (([string]$copy.message).Length -gt $itemChars) {
            $copy.message = Limit-AgentHarnessText -Text $copy.message -Max $itemChars
            $fieldTruncated = $true
        }
        $ErrorInfo = $copy
    }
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
        truncated   = $fieldTruncated -or $omitted.Count -gt 0
    }
    if ($clipped.Value) { $envelope.truncated = $true }
    if ($omitted.Count) { $envelope.omitted = $omitted }
    # Nested bridge calls are internal telemetry; report only the attempt count.
    if ($State.ToolCalls) { $envelope.tool_calls = [int]$State.ToolCalls }
    $text = ConvertTo-Json -InputObject $envelope -Depth 100 -Compress
    if ($text.Length -le $Limit) { return $text }

    # Drop diagnostics first, then explicit results, so the envelope stays valid JSON.
    $envelope.truncated = $true
    if ($incidental) { $omitted.output = [long]$omitted.output + $Output.Count }
    $envelope.output = ''
    foreach ($name in 'information', 'warnings', 'errors') {
        if ($envelope[$name].Count) { $omitted[$name] = [long]$omitted[$name] + $envelope[$name].Count }
        $envelope[$name] = @()
    }
    $envelope.omitted = $omitted
    $text = ConvertTo-Json -InputObject $envelope -Depth 100 -Compress
    if ($text.Length -le $Limit) { return $text }
    $envelope.results = @()
    $omitted.results = $results.Count
    $envelope.ok = $false
    if ($null -ne $Succeeded) { $Succeeded.Value = $false }
    if ($ok) {
        $envelope.status = 'failed'
        $envelope.error = [ordered]@{ code = 'BUDGET_EXCEEDED'; message = "Explicit results exceeded the $Limit character tool output limit and were omitted. The script already ran; write a smaller summary instead of replaying side effects."; retryable = $false }
    }
    $envelope.output = ''
    $text = ConvertTo-Json -InputObject $envelope -Depth 100 -Compress
    if ($text.Length -le $Limit) { return $text }
    # A compact final envelope reserves the error code and status before spending space on prose.
    $compact = [ordered]@{ ok = $false; status = $envelope.status; error = $envelope.error; results = @(); truncated = $true; omitted = $omitted }
    if ($compact.error) { $compact.error.message = 'Output omitted to fit the tool limit; effects were not replayed.' }
    $text = ConvertTo-Json -InputObject $compact -Depth 100 -Compress
    if ($text.Length -le $Limit) { return $text }
    $compact.Remove('omitted')
    ConvertTo-Json -InputObject $compact -Depth 100 -Compress
}