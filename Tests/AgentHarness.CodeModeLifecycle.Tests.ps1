# Phase 05 lifecycle acceptance; all effects are confined to the isolated fixture.
& {
    function Invoke-LifecycleFixture {
        param([string]$Code, [int]$Timeout = 10, [Threading.CancellationToken]$Token = [Threading.CancellationToken]::None)
        $text = & $module {
            param($a, $c, $t)
            Invoke-AgentHarnessCodeModeTool -Arguments $a -Context $c -CancellationToken $t
        } @{ code = $Code; description = 'synthetic lifecycle'; timeout_seconds = $Timeout } $lifecycleContext $Token
        if ($text -like 'ERROR:*') { return $text }
        ConvertFrom-CodeModeResult $text
    }

    $lifecycleContext = $codeModeContext.Clone()
    $lifecycleContext.CodeModeState = & $module { New-AgentHarnessCodeModeStateStore }
    $lifecycleContext.CodeModeToolTable = & $module { Get-AgentHarnessToolTable -AllowCodeMode }
    $lifecycleContext.CodeModeToolTable['lifecycle_effect'] = @{ Script = {
            param($a, $ctx)
            [IO.File]::WriteAllText((Join-Path $ctx.Root ('phase05-' + $a.id + '.txt')), 'completed')
            'complete'
        } }
    $lifecycleContext.CodeModeToolTable['lifecycle_cancel'] = @{ Script = { param($a, $ctx) $ctx.FixtureCancelSource.Cancel(); 'late' } }
    $before = @(Get-Runspace).Count
    $source = [Threading.CancellationTokenSource]::new()
    try {
        $source.Cancel()
        $result = Invoke-LifecycleFixture -Code "Invoke-AgentTool lifecycle_effect @{id='pre-cancel'}" -Token $source.Token
        Assert-Harness ($result -like 'ERROR: CANCELLED:*' -and -not [IO.File]::Exists((Join-Path $codeModeRoot 'phase05-pre-cancel.txt'))) 'Pre-cancelled invocation does not create a runspace or dispatch'
    }
    finally { $source.Dispose() }

    for ($i = 0; $i -lt 8; $i++) {
        $source = [Threading.CancellationTokenSource]::new()
        $lifecycleContext.FixtureCancelSource = $source
        try {
            $result = Invoke-LifecycleFixture -Token $source.Token -Code @'
Save-AgentState cancelled 1
Write-AgentResult 'before cancellation'
$null = Invoke-AgentTools @(
    @{ name = 'lifecycle_effect'; arguments = @{ id = 'first' } },
    @{ name = 'lifecycle_cancel' },
    @{ name = 'lifecycle_effect'; arguments = @{ id = 'undispatched' } })
$null = Invoke-AgentTool lifecycle_effect @{ id = 'after-cancel' }
'@
            Assert-Harness ($result.status -ceq 'cancelled' -and $result.error.code -ceq 'CANCELLED' -and $result.tool_calls -eq 3 -and
                $result.results[0] -ceq 'before cancellation' -and -not $lifecycleContext.ContainsKey('CodeModeExecution')) "Run/cancel cycle $i returns partial output and releases the per-execution context"
        }
        finally { $source.Dispose() }
    }
    Assert-Harness ([IO.File]::Exists((Join-Path $codeModeRoot 'phase05-first.txt')) -and
        -not [IO.File]::Exists((Join-Path $codeModeRoot 'phase05-undispatched.txt')) -and
        -not [IO.File]::Exists((Join-Path $codeModeRoot 'phase05-after-cancel.txt'))) 'Cancellation preserves a completed effect but prevents undispatched and later calls'
    $result = Invoke-LifecycleFixture -Code 'Write-AgentResult (Get-AgentState cancelled)'
    Assert-Harness ($result.ok -and -not $result.results[0].exists -and @(Get-Runspace).Count -eq $before) 'Stress loop leaves no runspace and cancelled state never commits'

    # A host-side wait can be cancelled without accepting a partially typed approval.
    $source = [Threading.CancellationTokenSource]::new()
    $lifecycleContext.YOLO = $false; $lifecycleContext.NoPromptSound = $true
    $lifecycleContext.FixtureCancelSource = $source
    $lifecycleContext.CodeModeToolTable['lifecycle_gated'] = @{ RequiresApproval = $true; Script = (& $module {
            { param($a, $ctx) if (Confirm-AgentHarnessAction $ctx 'synthetic gated operation') {
                    [IO.File]::WriteAllText((Join-Path $ctx.Root 'phase05-approval.txt'), 'approved')
                }
                else { 'Denied: no operation' } }
        }) }
    $saved = & $module { @{ Read = ${function:Read-Host}; Console = ${function:Test-InteractiveConsole}; Key = ${function:Read-AgentHarnessCodeModeConsoleKey} } }
    try {
        & $module {
            param($src, $reader)
            $script:LifecycleCancelSource = $src; $script:LifecycleKeyReader = $reader; $script:LifecycleKeyCalls = 0
            function script:Read-Host { param($Prompt) 'y' } # outer approval only
            function script:Test-InteractiveConsole { $true }
            function script:Read-AgentHarnessCodeModeConsoleKey {
                param($Execution)
                & $script:LifecycleKeyReader -Execution $Execution -KeyAvailable {
                    if ($script:LifecycleKeyCalls++ -eq 0) { $script:LifecycleCancelSource.CancelAfter(150) }
                    $false
                }
            }
        } $source $saved.Key
        $result = Invoke-LifecycleFixture -Code '$null = Invoke-AgentTool lifecycle_gated' -Token $source.Token
        Assert-Harness ($result.status -ceq 'cancelled' -and (& $module { $script:LifecycleKeyCalls }) -ge 1 -and
            -not [IO.File]::Exists((Join-Path $codeModeRoot 'phase05-approval.txt')) -and -not $lifecycleContext.ApprovalFeedback) 'Engine-driven cancellation interrupts an owner-console approval without executing or redirecting'
    }
    finally {
        & $module {
            param($prior)
            if ($prior.Read) { ${function:script:Read-Host} = $prior.Read } else { Remove-Item -LiteralPath Function:Read-Host }
            ${function:script:Test-InteractiveConsole} = $prior.Console
            ${function:script:Read-AgentHarnessCodeModeConsoleKey} = $prior.Key
            Remove-Variable -Scope Script -Name LifecycleCancelSource,LifecycleKeyReader,LifecycleKeyCalls -ErrorAction SilentlyContinue
        } $saved
        $source.Dispose()
        $lifecycleContext.YOLO = $true
    }

    # Only reliably tracked shell processes are owned. Cancellation must not stop a prior sibling.
    $shell = & $module {
        param($root)
        New-AgentHarnessShellProcess -Command 'Start-Sleep -Seconds 30' -WorkingDirectory $root -TimeoutSec 30
    } $codeModeRoot
    $lifecycleContext.ShellProcesses = [ordered]@{ ($shell.Id) = $shell }
    try {
        $result = Invoke-LifecycleFixture -Timeout 5 -Code @'
$start = Invoke-AgentTool start_powershell @{ command = 'Start-Sleep -Seconds 30'; timeout_sec = 30 }
Write-AgentResult $start.ok
$null = Invoke-AgentTool run_powershell @{ command = "Set-Content -LiteralPath 'phase05-owned-pid.txt' -Value `$PID; Start-Sleep -Seconds 30"; timeout_sec = 30 }
'@
        $owned = @($lifecycleContext.ShellProcesses.Values | Where-Object Id -ne $shell.Id)
        $pidPath = Join-Path $codeModeRoot 'phase05-owned-pid.txt'
        Assert-Harness ($result.status -ceq 'timed_out' -and $result.results[0] -and $owned.Count -eq 1 -and
            (Test-Path -LiteralPath $pidPath) -and -not (Get-Process -Id ([int][IO.File]::ReadAllText($pidPath)) -ErrorAction SilentlyContinue)) 'Deadline stops the owned synchronous child while retaining partial output'
        Assert-Harness ($owned[0].Wait(4000) -and $owned[0].Snapshot().State -ceq 'cancelled' -and -not $shell.Completed) 'Shutdown requests stop only for background processes launched by this script'
    }
    finally { & $module { param($ctx) Close-AgentHarnessShellProcesses -Context $ctx } $lifecycleContext }

    # A finite blocking .NET call never justifies a hard-kill claim; dispose only after it returns.
    $release = [Threading.ManualResetEventSlim]::new($false)
    $key = 'phase05-' + [guid]::NewGuid().ToString('N')
    [AppDomain]::CurrentDomain.SetData($key, $release)
    try {
        $result = Invoke-LifecycleFixture -Timeout 1 -Code "Write-AgentResult 'pre-stall'; [AppDomain]::CurrentDomain.GetData('$key').Wait(10000)"
        Assert-Harness ($result.status -ceq 'timed_out' -and $result.error.message -like '*Cleanup is pending*' -and
            $result.results[0] -ceq 'pre-stall' -and $result.duration_ms -lt 6000) 'Non-cooperative .NET work returns a bounded partial timeout and reports pending cleanup'
        $release.Set()
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (@(Get-Runspace).Count -gt $before -and $timer.ElapsedMilliseconds -lt 4000) { Start-Sleep -Milliseconds 25 }
        Assert-Harness (@(Get-Runspace).Count -eq $before) 'Deferred cleanup disposes engine resources after blocked code exits'
    }
    finally {
        [AppDomain]::CurrentDomain.SetData($key, $null)
        $release.Set(); $release.Dispose()
    }

    # Rate/buffer limits should never add progress text to the provider result.
    $savedLog = & $module { ${function:Write-LogMessage} }
    $progressLog = [Collections.Generic.List[string]]::new()
    try {
        & $module {
            param($messages)
            $script:LifecycleProgressLog = $messages
            function script:Write-LogMessage { param($Message, $Color, [switch]$NoTimestamp) $script:LifecycleProgressLog.Add($Message) }
        } $progressLog
        $lifecycleContext.Quiet = $false
        $code = @'
for ($i = 0; $i -lt 500; $i++) { Write-AgentProgress "only-host-progress $i" }
Write-AgentResult $__AgentCodeModeState.Progress.Count
'@
        $result = Invoke-LifecycleFixture -Code $code
        Assert-Harness ($result.ok -and $result.results[0] -le 16 -and $progressLog.Count -gt 0 -and
            $progressLog.Count -le (4 * (1 + [Math]::Floor($result.duration_ms / 250))) -and
            (ConvertTo-Json -InputObject $result -Compress) -notlike '*only-host-progress*') 'Progress is buffered and rate-limited on the host, not returned to the provider'
        $progressLog.Clear(); $lifecycleContext.Quiet = $true
        $result = Invoke-LifecycleFixture -Code $code
        Assert-Harness ($result.ok -and $result.results[0] -eq 0 -and $progressLog.Count -eq 0) 'Quiet skips progress buffering and display'
    }
    finally {
        & $module {
            param($prior)
            ${function:script:Write-LogMessage} = $prior
            Remove-Variable -Scope Script -Name LifecycleProgressLog -ErrorAction SilentlyContinue
        } $savedLog
        $lifecycleContext.Quiet = $true
    }

    # EndInvoke of the owner pipeline behaves like Ctrl+C: a caller may not receive an envelope,
    # but the runspace waiting on an owner call still has to be stopped and disposed.
    $ownerPipeline = [PowerShell]::Create()
    try {
        $ownerScript = {
            param($manifest, $root)
            $h = Import-Module -Name $manifest -PassThru -ErrorAction Stop
            & $h {
                param($root)
                $ctx = @{ Root = $root; Quiet = $true; YOLO = $true; CodeMode = 'On'; AllowWrite = $true; AllowShell = $true }
                $ctx.CodeModeToolTable = Get-AgentHarnessToolTable -AllowCodeMode
                $ctx.CodeModeToolTable['owner_wait'] = @{ Script = {
                        param($a, $ctx)
                        [IO.File]::WriteAllText((Join-Path $ctx.Root 'phase05-owner-ready'), '')
                        Start-Sleep -Seconds 10
                    } }
                try { Invoke-AgentHarnessCodeModeTool -Arguments @{ code = '$null = Invoke-AgentTool owner_wait'; description = 'interrupt' } -Context $ctx }
                finally { [IO.File]::WriteAllText((Join-Path $root 'phase05-owner-done'), [string]$ctx.ContainsKey('CodeModeExecution')) }
            } $root
        }.ToString()
        $null = $ownerPipeline.AddScript($ownerScript).AddArgument((Join-Path $fixture 'SpiAgentHarness.psd1')).AddArgument($codeModeRoot)
        $original = $ownerPipeline.BeginInvoke()
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $readyPath = Join-Path $codeModeRoot 'phase05-owner-ready'
        while (-not [IO.File]::Exists($readyPath) -and -not $original.IsCompleted -and $timer.ElapsedMilliseconds -lt 6000) { Start-Sleep -Milliseconds 20 }
        Assert-Harness ([IO.File]::Exists($readyPath)) 'Owner pipeline reached the pending nested call before interruption'
        $stop = $ownerPipeline.BeginStop($null, $null)
        Assert-Harness ($stop.AsyncWaitHandle.WaitOne(6000)) 'Owner stop completes without deadlocking a pending script request'
        $ownerPipeline.EndStop($stop)
        try { $null = $ownerPipeline.EndInvoke($original) } catch { }
        $donePath = Join-Path $codeModeRoot 'phase05-owner-done'
        Assert-Harness ($ownerPipeline.InvocationStateInfo.State -eq 'Stopped' -and [IO.File]::Exists($donePath) -and
            [IO.File]::ReadAllText($donePath) -ceq 'False') 'Owner interruption unwinds the session execution and clears control state'
    }
    finally { $ownerPipeline.Dispose() }
    Assert-Harness (@(Get-Runspace).Count -eq $before) 'Owner interruption leaves no extra runspace'
}