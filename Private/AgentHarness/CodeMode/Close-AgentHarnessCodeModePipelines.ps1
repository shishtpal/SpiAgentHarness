function Stop-AgentHarnessCodeModePipelines {
    param([hashtable[]]$Runs)

    # Ask every pipeline to stop first, then wait against one bounded grace period.
    foreach ($run in $Runs) {
        if ($run.Async -and -not $run.Async.IsCompleted -and -not $run.Stop) {
            try { $run.Stop = $run.Pipeline.BeginStop($null, $null) } catch { }
        }
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    foreach ($run in $Runs) {
        foreach ($operation in @($run.Async, $run.Stop)) {
            if ($operation -and -not $operation.IsCompleted -and
                -not $operation.AsyncWaitHandle.WaitOne([int][Math]::Max(0, 2000 - $timer.ElapsedMilliseconds))) { return $false }
        }
    }
    $true
}

function Close-AgentHarnessCodeModePipelines {
    param([hashtable[]]$Runs, [IDisposable[]]$Resources, [switch]$Deferred)

    if ($Deferred) {
        try {
            if (-not ('SpiAgentHarness.CodeModeCleanup' -as [type])) {
                Add-Type -Path (Join-Path $PSScriptRoot 'CodeModeCleanup.cs') -ErrorAction Stop
            }
            # Preserve null/observed positions when transferring ownership to .NET.
            $pipelines = [PowerShell[]]::new($Runs.Count)
            $invocations = [IAsyncResult[]]::new($Runs.Count)
            $stops = [IAsyncResult[]]::new($Runs.Count)
            for ($i = 0; $i -lt $Runs.Count; $i++) {
                $pipelines[$i] = $Runs[$i].Pipeline
                if (-not $Runs[$i].Observed) { $invocations[$i] = $Runs[$i].Async }
                $stops[$i] = $Runs[$i].Stop
            }
            [SpiAgentHarness.CodeModeCleanup]::ReleaseLater($pipelines, $invocations, $stops, $Resources)
        }
        catch { Write-Warning 'CodeMode could not schedule deferred runspace disposal; cleanup could not be confirmed.' -WarningAction Continue }
        return
    }
    foreach ($run in $Runs) {
        if ($run.Stop) { try { $run.Pipeline.EndStop($run.Stop) } catch { } }
        if ($run.Async -and -not $run.Observed) {
            try { $buffer = $run.Pipeline.EndInvoke($run.Async); if ($buffer) { $buffer.Dispose() } } catch { } # observe cancellation/failure
        }
        try { $run.Pipeline.Dispose() } catch { Write-Warning 'CodeMode pipeline disposal failed.' -WarningAction Continue }
    }
    foreach ($resource in $Resources) {
        if ($resource) { try { $resource.Dispose() } catch { Write-Warning 'CodeMode resource disposal failed.' -WarningAction Continue } }
    }
}