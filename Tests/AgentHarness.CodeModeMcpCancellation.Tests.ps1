# Owner-side cancellation with synthetic stdio and loopback HTTP MCP servers only.
$cancelMcpFixture = Join-Path $fixture 'codemode-mcp-cancellation'
$null = New-Item -ItemType Directory -Path $cancelMcpFixture
$cancelMcpPwsh = (Get-Command pwsh -ErrorAction Stop).Source
$cancelMcpScript = Join-Path $repo 'Tests/Fixtures/AgentHarness.McpServer.ps1'
$cancelMcpStdioLog = Join-Path $cancelMcpFixture 'stdio.jsonl'
$cancelMcpConfig = @{
    Command = $cancelMcpPwsh; TimeoutSec = 12
    Arguments = @('-NoProfile', '-File', $cancelMcpScript, '-LogPath', $cancelMcpStdioLog)
}
$cancelMcpConnection = & $module { param($config, $root) Open-AgentHarnessMcpConnection -Name fixture -Config $config -WorkingDirectory $root } $cancelMcpConfig $cancelMcpFixture
$cancelMcpPid = $cancelMcpConnection.Process.Id
$cancelMcpSource = [Threading.CancellationTokenSource]::new()
try {
    $cancelMcpBinding = @{ Connection = $cancelMcpConnection; OriginalName = 'sleep'; AutoApprove = $true }
    $cancelMcpContext = @{ CodeModeExecution = @{ CancellationToken = $cancelMcpSource.Token; DeadlineUtc = [datetime]::UtcNow.AddMinutes(1) } }
    $cancelMcpId = $cancelMcpConnection.NextId
    $cancelMcpSource.Cancel()
    Assert-HarnessThrows { & $module { param($binding, $ctx) Invoke-AgentHarnessMcpTool -Binding $binding -Arguments @{} -Context $ctx } $cancelMcpBinding $cancelMcpContext } '*canceled*'
    Assert-Harness (-not $cancelMcpConnection.Closed -and $cancelMcpConnection.NextId -eq $cancelMcpId) 'Pre-canceled nested MCP tool leaves stdio open without dispatching'

    $cancelMcpSource.Dispose()
    $cancelMcpSource = [Threading.CancellationTokenSource]::new()
    $cancelMcpContext.CodeModeExecution.CancellationToken = $cancelMcpSource.Token
    $cancelMcpContext.FixtureApprovalSource = $cancelMcpSource
    $cancelMcpBinding.AutoApprove = $false
    $cancelMcpSavedConfirm = & $module { ${function:Confirm-AgentHarnessAction} }
    try {
        & $module { function script:Confirm-AgentHarnessAction { param($Ctx, $Description) $Ctx.FixtureApprovalSource.Cancel(); $true } }
        Assert-HarnessThrows { & $module { param($binding, $ctx) Invoke-AgentHarnessMcpTool -Binding $binding -Arguments @{} -Context $ctx } $cancelMcpBinding $cancelMcpContext } '*canceled*'
        Assert-Harness (-not $cancelMcpConnection.Closed -and $cancelMcpConnection.NextId -eq $cancelMcpId) 'Cancellation during MCP approval prevents dispatch even if approved'
    }
    finally { & $module { param($saved) ${function:script:Confirm-AgentHarnessAction} = $saved } $cancelMcpSavedConfirm }

    $cancelMcpSource.Dispose()
    $cancelMcpSource = [Threading.CancellationTokenSource]::new()
    $cancelMcpContext.CodeModeExecution.CancellationToken = $cancelMcpSource.Token
    $cancelMcpBinding.AutoApprove = $true
    $cancelMcpTimer = [Diagnostics.Stopwatch]::StartNew()
    $cancelMcpSource.CancelAfter(1000)
    Assert-HarnessThrows { & $module { param($binding, $ctx) Invoke-AgentHarnessMcpTool -Binding $binding -Arguments @{} -Context $ctx } $cancelMcpBinding $cancelMcpContext } '*canceled*outcome may be unknown*not retried*'
    Assert-Harness ($cancelMcpTimer.Elapsed.TotalSeconds -lt 4 -and $cancelMcpConnection.Closed -and -not (Get-Process -Id $cancelMcpPid -ErrorAction SilentlyContinue)) 'In-flight stdio cancel stops the wait and retires the owned process before its late reply'
    Assert-HarnessThrows { & $module { param($binding) Invoke-AgentHarnessMcpTool -Binding $binding -Arguments @{} -Context @{} } $cancelMcpBinding } '*connection is closed*'
    $cancelMcpCalls = @(Get-Content -LiteralPath $cancelMcpStdioLog | ForEach-Object { ConvertFrom-Json -InputObject $_ -AsHashtable } | Where-Object method -eq 'tools/call')
    Assert-Harness ($cancelMcpCalls.Count -eq 1 -and $cancelMcpCalls[0].params.name -eq 'sleep') 'Canceled stdio call was dispatched once, with no replay or reconnection'
}
finally {
    $cancelMcpSource.Dispose()
    & $module { param($connection) Close-AgentHarnessMcpConnection -Connection $connection } $cancelMcpConnection
}

# A server that stops reading after discovery leaves a pipe write pending.
$cancelMcpConfig.Arguments += @('-Mode', 'cancel-write')
$cancelMcpConnection = & $module { param($config, $root) Open-AgentHarnessMcpConnection -Name fixture -Config $config -WorkingDirectory $root } $cancelMcpConfig $cancelMcpFixture
$cancelMcpSource = [Threading.CancellationTokenSource]::new()
try {
    $cancelMcpBinding = @{ Connection = $cancelMcpConnection; OriginalName = 'echo'; AutoApprove = $true }
    $cancelMcpContext = @{ CodeModeExecution = @{ CancellationToken = $cancelMcpSource.Token; DeadlineUtc = [datetime]::UtcNow.AddMinutes(1) } }
    $cancelMcpLargeArguments = @{ text = 'x' * (1024 * 1024) }
    $cancelMcpTimer = [Diagnostics.Stopwatch]::StartNew()
    $cancelMcpSource.CancelAfter(1000)
    Assert-HarnessThrows {
        & $module { param($binding, $ctx, $arguments) Invoke-AgentHarnessMcpTool -Binding $binding -Arguments $arguments -Context $ctx } $cancelMcpBinding $cancelMcpContext $cancelMcpLargeArguments
    } '*canceled*outcome may be unknown*not retried*'
    Assert-Harness ($cancelMcpTimer.Elapsed.TotalSeconds -lt 4 -and $cancelMcpConnection.Closed) 'Stdio abort does not wait for an outstanding pipe write to finish'
}
finally {
    $cancelMcpSource.Dispose()
    & $module { param($connection) Close-AgentHarnessMcpConnection -Connection $connection } $cancelMcpConnection
}

$cancelMcpPortFinder = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$cancelMcpPortFinder.Start(); $cancelMcpPort = $cancelMcpPortFinder.LocalEndpoint.Port; $cancelMcpPortFinder.Stop()
$cancelMcpHttpLog = Join-Path $cancelMcpFixture 'http.jsonl'
$cancelMcpReady = $cancelMcpHttpLog + '.ready'
$cancelMcpStart = [Diagnostics.ProcessStartInfo]::new($cancelMcpPwsh)
$cancelMcpStart.UseShellExecute = $false; $cancelMcpStart.CreateNoWindow = $true
foreach ($cancelMcpArg in @('-NoProfile', '-File', $cancelMcpScript, '-Transport', 'http', '-Mode', 'cancel-late', '-LogPath', $cancelMcpHttpLog, '-ReadyPath', $cancelMcpReady, '-Port', [string]$cancelMcpPort)) {
    $cancelMcpStart.ArgumentList.Add($cancelMcpArg)
}
$cancelMcpProcess = [Diagnostics.Process]::Start($cancelMcpStart)
$cancelMcpConnection = $null
try {
    $cancelMcpTimer = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $cancelMcpReady)) {
        if ($cancelMcpProcess.HasExited -or $cancelMcpTimer.Elapsed.TotalSeconds -gt 10) { throw 'Synthetic cancellation MCP server did not start.' }
        Start-Sleep -Milliseconds 50
    }
    $cancelMcpConfig = @{ Url = "http://127.0.0.1:$cancelMcpPort/mcp"; TimeoutSec = 12 }
    $cancelMcpConnection = & $module { param($config, $root) Open-AgentHarnessMcpConnection -Name fixture -Config $config -WorkingDirectory $root } $cancelMcpConfig $cancelMcpFixture
    $cancelMcpBinding = @{ Connection = $cancelMcpConnection; OriginalName = 'echo'; AutoApprove = $true }
    $cancelMcpTimer = [Diagnostics.Stopwatch]::StartNew()
    $cancelMcpContext = @{ CodeModeExecution = @{ CancellationToken = [Threading.CancellationToken]::None; DeadlineUtc = [datetime]::UtcNow.AddSeconds(1) } }
    Assert-HarnessThrows {
        & $module { param($binding, $ctx) Invoke-AgentHarnessMcpTool -Binding $binding -Arguments @{ text = 'pause-body' } -Context $ctx } $cancelMcpBinding $cancelMcpContext
    } '*timed out*not retried*'
    Assert-Harness ($cancelMcpTimer.Elapsed.TotalSeconds -lt 2.8 -and -not $cancelMcpConnection.Closed -and (Test-Path -LiteralPath ($cancelMcpHttpLog + '.headers'))) 'HTTP deadline aborts a pending SSE body without closing the shared MCP connection'
    $cancelMcpText = & $module { param($binding) Invoke-AgentHarnessMcpTool -Binding $binding -Arguments @{ text = 'following-call' } -Context @{} } $cancelMcpBinding
    Assert-Harness ($cancelMcpText -like '*following-call*' -and $cancelMcpText -notlike '*pause-body*' -and (Test-Path -LiteralPath ($cancelMcpHttpLog + '.late'))) 'Late HTTP reply is isolated from the next successful call'
    $cancelMcpCalls = @(Get-Content -LiteralPath $cancelMcpHttpLog | ForEach-Object { ConvertFrom-Json -InputObject $_ -AsHashtable } | Where-Object method -eq 'tools/call')
    Assert-Harness ($cancelMcpCalls.Count -eq 2 -and $cancelMcpCalls[0].id -ne $cancelMcpCalls[1].id) 'Canceled HTTP request is not retried'

    # This call sleeps before publishing response headers, while SendAsync is still pending.
    $cancelMcpBinding.OriginalName = 'sleep'
    $cancelMcpSource = [Threading.CancellationTokenSource]::new()
    try {
        $cancelMcpContext.CodeModeExecution = @{ CancellationToken = $cancelMcpSource.Token; DeadlineUtc = [datetime]::UtcNow.AddMinutes(1) }
        $cancelMcpTimer = [Diagnostics.Stopwatch]::StartNew()
        $cancelMcpSource.CancelAfter(1000)
        Assert-HarnessThrows { & $module { param($binding, $ctx) Invoke-AgentHarnessMcpTool -Binding $binding -Arguments @{} -Context $ctx } $cancelMcpBinding $cancelMcpContext } '*canceled*outcome may be unknown*not retried*'
        $cancelMcpCalls = @(Get-Content -LiteralPath $cancelMcpHttpLog | ForEach-Object { ConvertFrom-Json -InputObject $_ -AsHashtable } | Where-Object method -eq 'tools/call')
        Assert-Harness ($cancelMcpTimer.Elapsed.TotalSeconds -lt 4 -and -not $cancelMcpConnection.Closed -and $cancelMcpCalls.Count -eq 3 -and $cancelMcpCalls[-1].params.name -eq 'sleep') 'Linked cancellation aborts an HTTP send waiting for response headers without retry'
    }
    finally { $cancelMcpSource.Dispose() }
}
finally {
    try { & $module { param($connection) Close-AgentHarnessMcpConnection -Connection $connection } $cancelMcpConnection }
    finally {
        if (-not $cancelMcpProcess.HasExited) { $cancelMcpProcess.Kill($true); $null = $cancelMcpProcess.WaitForExit(1000) }
        $cancelMcpProcess.Dispose()
    }
}