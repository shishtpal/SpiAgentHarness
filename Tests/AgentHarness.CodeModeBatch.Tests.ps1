# Phase 05 batch acceptance: synthetic, locally executed tools; no providers.
& {
    function Invoke-BatchFixture {
        param([string]$Code, [int]$Timeout = 20, [Threading.CancellationToken]$Token = [Threading.CancellationToken]::None)
        $text = & $module {
            param($a, $c, $t)
            Invoke-AgentHarnessCodeModeTool -Arguments $a -Context $c -CancellationToken $t
        } @{ code = $Code; description = 'synthetic batch'; timeout_seconds = $Timeout } $batchContext $Token
        if ($text -like 'ERROR:*') { return $text }
        ConvertFrom-CodeModeResult $text
    }

    $batchContext = $codeModeContext.Clone()
    $batchContext.CodeModeParallelHandlers = @{}
    $batchContext.CodeModeToolTable = & $module {
        param($handlers)
        Get-AgentHarnessToolTable -AllowCodeMode -CodeModeParallelHandlers $handlers
    } $batchContext.CodeModeParallelHandlers
    $owner = [Threading.Thread]::CurrentThread.ManagedThreadId
    $trace = [Collections.Generic.List[int]]::new()
    $serial = { param($a, $ctx) $trace.Add($a.id); [string][Threading.Thread]::CurrentThread.ManagedThreadId }.GetNewClosure()
    $batchContext.CodeModeToolTable['serial_probe'] = @{ Script = $serial; CodeModeSource = 'builtin'; CodeModeParallel = $true }
    $batchContext.CodeModeToolTable['always_fails'] = @{ Script = { 'ERROR: synthetic error' } }

    $result = Invoke-BatchFixture @'
$r = Invoke-AgentTools -ThrottleLimit 2 -Calls @(
    @{ name = 'serial_probe'; arguments = @{ id = 1 } },
    @{ name = 'always_fails' },
    @{ name = 'serial_probe'; arguments = @() },
    $null,
    @{ name = 'READ_FILE'; arguments = @{ path = 'fixture.txt' } },
    @{ name = 'read_file'; arguments = @{ path = 1 } },
    @{ name = 'codemode' },
    @{ name = 'serial_probe'; arguments = @{ id = 2 } })
Write-AgentResult -InputObject $r
Write-AgentResult -InputObject (Invoke-AgentTools -Calls @(@{ name = 'get_datetime' }))
Write-AgentResult -InputObject (Invoke-AgentTools -Calls @())
'@
    $items = $result.results[0]
    Assert-Harness ($result.ok -and $result.tool_calls -eq 9 -and $items.Count -eq 8) 'Batch reserves one shared bridge attempt per slot, including per-item errors'
    Assert-Harness (($items[1..6].error.code -join ',') -ceq 'TOOL_FAILED,INVALID_ARGUMENT,INVALID_ARGUMENT,TOOL_NOT_FOUND,INVALID_ARGUMENT,RECURSION_DENIED') 'Batch returns per-item errors without erasing successes'
    Assert-Harness (($trace -join ',') -ceq '1,2' -and $items[0].data -eq $owner -and $items[7].data -eq $owner) 'Unknown/unsafe handlers serialize on the owner despite custom metadata'
    Assert-Harness (@($items.call_id | Sort-Object -Unique).Count -eq 8 -and $items[0].call_id -match '^[a-f0-9]{32}$') 'Each batch slot has a distinct invocation ID'
    Assert-Harness ($result.results[1] -is [array] -and $result.results[1].Count -eq 1 -and
        $result.results[2] -is [array] -and $result.results[2].Count -eq 0) 'Batch preserves singleton and empty arrays'

    $trace.Clear()
    $result = Invoke-BatchFixture @'
$null = Get-AgentTools -Limit 1
$null = Invoke-AgentTools -Calls (1..98 | ForEach-Object { @{ name = 'missing_tool' } })
try { $null = Invoke-AgentTools @(@{ name = 'serial_probe'; arguments = @{ id = 9 } }, @{ name = 'missing_tool' }) }
catch { Write-AgentResult $_.Exception.Message }
Write-AgentResult (Invoke-AgentTool serial_probe @{ id = 3 }).ok
'@
    Assert-Harness ($result.ok -and $result.tool_calls -eq 99 -and $result.results[0] -like 'BUDGET_EXCEEDED:*' -and
        $result.results[1] -and ($trace -join ',') -ceq '3') 'Over-budget batch runs nothing and leaves the shared bridge balance untouched'

    # A test-only allowlisted handler uses disposable marker files to prove actual overlap,
    # out-of-order completion, worker isolation and the throttle without relying on total elapsed time.
    $parallel = {
        param($a, $ctx)
        $base = Join-Path $ctx.Root 'phase05-wave'
        [IO.File]::WriteAllText("$base-$($a.id).started", '')
        $paths = @()
        if ($a.peer) { $paths += "$base-$($a.peer).started" }
        if ($a.wait) { $paths += "$base-$($a.wait).done" }
        $ready = $true
        $timer = [Diagnostics.Stopwatch]::StartNew()
        foreach ($path in $paths) {
            while (-not [IO.File]::Exists($path) -and $timer.ElapsedMilliseconds -lt 3000) { Start-Sleep -Milliseconds 10 }
            if (-not [IO.File]::Exists($path)) { $ready = $false }
        }
        $priorWave = [IO.File]::Exists("$base-1.done") -and [IO.File]::Exists("$base-2.done")
        $overtook = -not [IO.File]::Exists("$base-1.done")
        $keys = ($ctx.Keys | Sort-Object) -join ','
        [IO.File]::WriteAllText("$base-$($a.id).done", '')
        ConvertTo-Json -Compress -InputObject @{ id = $a.id; ready = $ready; priorWave = $priorWave; overtook = $overtook;
            thread = [Threading.Thread]::CurrentThread.ManagedThreadId; keys = $keys }
    }
    $batchContext.CodeModeToolTable['parallel_probe'] = @{ Script = $parallel }
    $batchContext.CodeModeParallelHandlers.parallel_probe = $parallel
    $before = @(Get-Runspace).Count
    $result = Invoke-BatchFixture @'
Write-AgentResult (Invoke-AgentTools -ThrottleLimit 2 -Calls @(
    @{ name = 'parallel_probe'; arguments = @{ id = 1; peer = 2; wait = 2 } },
    @{ name = 'parallel_probe'; arguments = @{ id = 2; peer = 1 } },
    @{ name = 'parallel_probe'; arguments = @{ id = 3; peer = 4 } },
    @{ name = 'parallel_probe'; arguments = @{ id = 4; peer = 3 } },
    @{ name = 'serial_probe'; arguments = @{ id = 8 } }))
Write-AgentResult (Invoke-AgentTools -ThrottleLimit 1 -Calls @(
    @{ name = 'parallel_probe'; arguments = @{ id = 5 } },
    @{ name = 'parallel_probe'; arguments = @{ id = 6 } }))
'@
    $wave = $result.results[0]
    $safe = $wave[0..3].data
    Assert-Harness ($result.ok -and ($safe.id -join ',') -ceq '1,2,3,4' -and $safe[1].overtook -and $safe[0].ready -and $safe[1].ready) "Safe handlers really overlap and complete out of order but return in input order: $(ConvertTo-Json $wave -Compress -Depth 6)"
    Assert-Harness ($safe[2].priorWave -and $safe[3].priorWave -and $safe[2].ready -and $safe[3].ready) 'No calls in the next throttle window start before all slots in the preceding window finish'
    Assert-Harness ($safe[0].thread -ne $safe[1].thread -and $safe.thread -notcontains $owner -and
        @($safe | Where-Object keys -cne 'PayloadCallId,Quiet,Root').Count -eq 0) 'Concurrent workers own isolated runspaces with no shared session context'
    Assert-Harness ($wave[4].data -eq $owner -and $result.results[1][0].data.thread -eq $owner -and @(Get-Runspace).Count -eq $before) 'Unsafe barriers and throttle-one run on owner, and worker runspaces are disposed'

    $source = [Threading.CancellationTokenSource]::new()
    $probeKey = 'phase05-wave-' + [guid]::NewGuid().ToString('N')
    [AppDomain]::CurrentDomain.SetData($probeKey, $source)
    try {
        $hold = {
            param($a, $ctx)
            [IO.File]::WriteAllText((Join-Path $ctx.Root "wave-$($a.id).started"), '')
            if ($a.id -eq 2) {
                $peer = Join-Path $ctx.Root 'wave-1.started'
                $timer = [Diagnostics.Stopwatch]::StartNew()
                while (-not [IO.File]::Exists($peer) -and $timer.ElapsedMilliseconds -lt 3000) { Start-Sleep -Milliseconds 10 }
                [AppDomain]::CurrentDomain.GetData($a.key).Cancel()
            }
            Start-Sleep -Seconds 10
            [IO.File]::WriteAllText((Join-Path $ctx.Root "wave-$($a.id).done"), '')
        }
        $batchContext.CodeModeToolTable['hold_probe'] = @{ Script = $hold }
        $batchContext.CodeModeParallelHandlers.hold_probe = $hold
        $code = @'
$null = Invoke-AgentTools -ThrottleLimit 2 -Calls @(1..3 | ForEach-Object { @{ name = 'hold_probe'; arguments = @{ id = $_; key = 'fixture-key' } } })
'@
        $result = Invoke-BatchFixture -Token $source.Token -Code ($code.Replace('fixture-key', $probeKey))
        Assert-Harness ($result.status -ceq 'cancelled' -and $result.tool_calls -eq 3 -and
            [IO.File]::Exists((Join-Path $codeModeRoot 'wave-1.started')) -and [IO.File]::Exists((Join-Path $codeModeRoot 'wave-2.started')) -and
            -not [IO.File]::Exists((Join-Path $codeModeRoot 'wave-3.started')) -and
            -not [IO.File]::Exists((Join-Path $codeModeRoot 'wave-1.done')) -and @(Get-Runspace).Count -eq $before) 'Cancellation stops active safe workers, rejects the next queued slot and disposes the pool'
    }
    finally { [AppDomain]::CurrentDomain.SetData($probeKey, $null); $source.Dispose() }

    $batchContext.CodeModeToolTable['wide_result'] = @{ Script = { 'x' * 70000 } }
    $result = Invoke-BatchFixture @'
$r = Invoke-AgentTools @(@{ name = 'wide_result' }, @{ name = 'get_datetime' })
Write-AgentResult @($r[0].error.code, $r[0].truncated, $r[1].ok)
'@
    Assert-Harness ($result.ok -and ($result.results[0] -join ',') -ceq 'BUDGET_EXCEEDED,True,True') 'Oversized batch item gets a bounded error without dropping another result'

    $registrations = @{}
    $null = & $module {
        param($handlers)
        Get-AgentHarnessToolTable -AllowCodeMode -CodeModeParallelHandlers $handlers -Tools @{ read_file = @{ Script = { 'custom' }; CodeModeSource = 'builtin' } }
    } $registrations
    Assert-Harness ($registrations.ContainsKey('get_datetime') -and -not $registrations.ContainsKey('read_file')) 'A custom override never inherits the built-in parallel capability'

    $batchFile = Join-Path $codeModeRoot 'phase05-read.txt'
    [IO.File]::WriteAllText($batchFile, 'synthetic read')
    $call = New-HarnessCall codemode @{ description = 'read two fixtures'; code = @'
$r = Invoke-AgentTools @(@{name = 'read_file'; arguments = @{path = 'phase05-read.txt'}}, @{name = 'list_directory'})
Write-AgentResult @($r[0].data, ($r[1].data -like '*phase05-read.txt*'))
'@ }
    Set-HarnessResponses @((New-HarnessResponse '' @($call)), (New-HarnessResponse 'done'))
    $null = Invoke-AgentHarness 'read fixtures' @e2e -CodeMode Only
    $requests = @(Get-HarnessRequests)
    $messages = @($requests[-1].Body.messages | Where-Object role -eq 'tool')
    $result = ConvertFrom-CodeModeResult $messages[0].content
    Assert-Harness ($requests.Count -eq 2 -and $messages.Count -eq 1 -and $result.ok -and $result.tool_calls -eq 2 -and
        $result.results[0][0] -like '*synthetic read' -and $result.results[0][1]) 'Provider round trip keeps one outer result and audited built-ins retain their dispatcher/path semantics'
}