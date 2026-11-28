function Invoke-AgentHarnessCodeModeBatch {
    # The owner is the only budget writer/dispatcher. Validate shape and reserve as one operation.
    param([hashtable]$Request, [hashtable]$State, [hashtable]$Context)

    $failBatch = {
        param($code, $message)
        ConvertTo-Json -InputObject (New-AgentHarnessCodeModeBatchError -Item $Request -Code $code -Message $message) -Compress
    }
    try { $batch = ConvertFrom-AgentHarnessContextJson -Json $Request.Arguments -MaxDepth 66 }
    catch { return & $failBatch 'INVALID_ARGUMENT' 'Batch arguments could not be decoded.' }
    if ($batch -isnot [hashtable] -or $batch.calls -isnot [array] -or $batch.throttle -isnot [long] -or $batch.throttle -lt 1 -or $batch.throttle -gt 8) {
        return & $failBatch 'INVALID_ARGUMENT' 'Expected a calls array and throttle from 1 to 8.'
    }
    $count = $batch.calls.Count
    $remaining = $State.MaxToolCalls - $State.ToolCalls - [int]$State.DiscoveryCalls - [int]$State.StateCalls
    if ($count -gt [Math]::Max(0, $remaining)) {
        return & $failBatch 'BUDGET_EXCEEDED' "The batch requires $count slots; $([Math]::Max(0, $remaining)) bridge slots remain. Nothing was dispatched or reserved."
    }
    $items = @(
        foreach ($entry in $batch.calls) {
            $name = ''
            if ($entry -is [hashtable] -and $entry.name -is [string] -and $entry.name.Length -le 256) { $name = $entry.name }
            $item = @{ Name = $name; Id = [guid]::NewGuid().ToString('N'); Arguments = '{}'; Invalid = $false; Envelope = $null }
            if ([string]::IsNullOrWhiteSpace($name) -or @($entry.Keys | Where-Object { $_ -cnotin 'name', 'arguments' }).Count -or
                ($null -ne $entry.arguments -and $entry.arguments -isnot [hashtable])) { $item.Invalid = $true }
            elseif ($null -ne $entry.arguments) {
                $item.Arguments = ConvertTo-Json -InputObject $entry.arguments -Depth 64 -Compress -WarningAction Stop
            }
            $item
        }
    )
    $stopCode = Get-AgentHarnessCodeModeStopCode -State $State
    if ($stopCode) { return & $failBatch $stopCode 'CodeMode stopped before the batch was reserved; nothing was dispatched.' }
    $State.ToolCalls += $count
    $maxConcurrency = if ($State.Options) { $State.Options.MaxConcurrency } else { 8 }
    $throttle = [int][Math]::Min($batch.throttle, $maxConcurrency)
    # Bound both each envelope and the entire serialized response, independently of the public limit.
    $batchLimit = if ($State.Options) { $State.Options.MaxBatchResultChars } else { 4MB }
    $slotLimit = [int][Math]::Min($State.MaxNestedResultChars, [Math]::Floor(($batchLimit - $count - 128) / [Math]::Max(1, $count)))
    $results = [Collections.Generic.List[string]]::new($count)
    $runtime = @{ Pool = $null }
    try {
        for ($i = 0; $i -lt $count;) {
            Write-AgentHarnessCodeModeProgress -State $State -Context $Context
            $item = $items[$i]
            $waveTimer = [Diagnostics.Stopwatch]::StartNew()
            $width = 1
            $stopCode = Get-AgentHarnessCodeModeStopCode -State $State
            if ($stopCode) {
                $item.Envelope = New-AgentHarnessCodeModeBatchError $item $stopCode 'CodeMode stopped before dispatch; the tool was not run.'
            }
            elseif ($item.Invalid) {
                $item.Envelope = New-AgentHarnessCodeModeBatchError $item 'INVALID_ARGUMENT' 'Each entry needs a nonblank name (at most 256 characters) and optional object arguments.'
            }
            else {
                if ($throttle -gt 1 -and (Test-AgentHarnessCodeModeParallelTool -Name $item.Name -Context $Context)) {
                    while ($width -lt $throttle -and $i + $width -lt $count -and -not $items[$i + $width].Invalid -and
                        (Test-AgentHarnessCodeModeParallelTool -Name $items[$i + $width].Name -Context $Context)) { $width++ }
                }
                if ($width -gt 1) {
                    Invoke-AgentHarnessCodeModeBatchWave -Items $items[$i..($i + $width - 1)] -Throttle $throttle -Runtime $runtime -State $State -Context $Context
                }
                else { $item.Envelope = Invoke-AgentHarnessCodeModeBatchSlot -Item $item -State $State -Context $Context }
            }
            foreach ($slot in $items[$i..($i + $width - 1)]) {
                $json = Format-AgentHarnessCodeModeBatchItem -Item $slot -Limit $slotLimit
                $results.Add($json)
                $reported = ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate
                Write-AgentHarnessCodeModeEvent $Context 'request' @{
                    call_id = $slot.Id; tool = $slot.Name; operation = 'batch_item'; duration_ms = $waveTimer.ElapsedMilliseconds
                    status = $(if ($reported.ok) { 'completed' } else { 'failed' }); error_code = $reported.error.code
                    truncated = [bool]$reported.truncated; output_bytes = [Text.Encoding]::UTF8.GetByteCount($json)
                }
            }
            $i += $width
        }
    }
    finally { if ($runtime.Pool) { $runtime.Pool.Dispose() } }
    '{"ok":true,"data":[' + ($results -join ',') + ']}'
}

function Invoke-AgentHarnessCodeModeBatchSlot {
    param([hashtable]$Item, [hashtable]$State, [hashtable]$Context, [switch]$Prepare)
    try {
        Invoke-AgentHarnessCodeModeNestedCall -Id $Item.Id -Name $Item.Name -ArgumentsJson $Item.Arguments `
            -State $State -Context $Context -Reserved -Prepare:$Prepare
    }
    catch [Management.Automation.PipelineStoppedException] { throw }
    catch { New-AgentHarnessCodeModeBatchError $Item 'TOOL_FAILED' 'The batch item failed; the call was not replayed.' }
}

function New-AgentHarnessCodeModeBatchError {
    param([hashtable]$Item, [string]$Code, [string]$Message, [switch]$Truncated)

    [ordered]@{
        ok = $false; tool = ([string]$Item.Name).Substring(0, [Math]::Min(256, ([string]$Item.Name).Length)); call_id = $Item.Id; data = $null; truncated = [bool]$Truncated
        error = [ordered]@{ code = $Code; message = $Message; retryable = $false }
    }
}

function Format-AgentHarnessCodeModeBatchItem {
    param([hashtable]$Item, [int]$Limit)

    try { $json = ConvertTo-Json -InputObject $Item.Envelope -Depth 100 -Compress -WarningAction Stop -ErrorAction Stop }
    catch { return ConvertTo-Json -InputObject (New-AgentHarnessCodeModeBatchError $Item 'SERIALIZATION_FAILED' 'The tool result could not be serialized.') -Compress }
    if ($json.Length -le $Limit) { return $json }
    ConvertTo-Json -InputObject (New-AgentHarnessCodeModeBatchError $Item 'BUDGET_EXCEEDED' 'This batch result exceeded its size limit and was omitted.' -Truncated) -Compress
}