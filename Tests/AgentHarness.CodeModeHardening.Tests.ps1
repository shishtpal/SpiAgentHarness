# Phase 06: application ceilings, correlated metadata and a deterministic release workload.
& {
    $ctx = $codeModeContext.Clone()
    $ctx.MaxToolOutputChars = 512
    $text = Invoke-CodeModeFixture @{ code = "throw ('escaped' + [char]0 + ('x' * 20000))"; description = 'large error' } $ctx
    $result = ConvertFrom-CodeModeResult $text
    Assert-Harness ($text.Length -le 512 -and $result.error.code -eq 'SCRIPT_FAILED' -and $result.truncated) 'Large thrown error retains bounded valid JSON and its failure code'

    $ctx = $codeModeContext.Clone()
    $ctx.CodeModeOptions = @{ MaxResults = 2 }
    $result = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = '1..3 | % { Write-AgentResult $null }'; description = 'result count' } $ctx)
    Assert-Harness ($result.error.code -eq 'BUDGET_EXCEEDED' -and $result.results.Count -eq 2) 'Empty explicit results consume the configurable count budget'

    $ctx.CodeModeOptions = @{ MaxScriptChars = 1 }
    Assert-Harness ((Invoke-CodeModeFixture @{ code = '1+1'; description = 'length' } $ctx) -like 'ERROR: INVALID_ARGUMENT:*') 'Configured script ceiling rejects before execution'

    foreach ($limits in @(@{ Unknown = 1 }, @{ MaxConcurrency = 9 }, @{ MaxBridgeRequests = 1.5 }, @{ QueueCapacity = 0 }, @{ MaxStateBytes = '1' })) {
        Assert-HarnessThrows { & $module { param($l) Get-AgentHarnessCodeModeOptions $l } $limits } '*CodeMode*'
    }
    Assert-HarnessThrows { Invoke-AgentHarness 'too small' @e2e -CodeMode On -MaxToolOutputChars 511 } '*CodeMode requires MaxToolOutputChars*'
    $priorConfirm = & $module { ${function:Confirm-AgentHarnessAction} }
    try {
        & $module { function script:Confirm-AgentHarnessAction { param($c, $d) $c.AllowShell = $false; $true } }
        $revoked = $codeModeContext.Clone()
        $denied = Invoke-CodeModeFixture @{ code = 'throw "must not run"'; description = 'revoked permission' } $revoked
        Assert-Harness ($denied -like 'ERROR: POLICY_DENIED:*') 'Outer permission is rechecked after approval before creating an execution'
    }
    finally { & $module { param($f) ${function:script:Confirm-AgentHarnessAction} = $f } $priorConfirm }

    $ctx = $codeModeContext.Clone()
    $ctx.CodeModeOptions = @{ MaxBridgeRequests = 2; MaxConcurrency = 1; MaxDiscoveryPageSize = 1; MaxStateKeys = 1; MaxStateValueBytes = 8; MaxStateBytes = 12 }
    $ctx.CodeModeState = & $module { New-AgentHarnessCodeModeStateStore }
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code @'
$a = Invoke-AgentTool get_datetime
$b = Invoke-AgentTool get_datetime
$c = Invoke-AgentTool get_datetime
Write-AgentResult @($a.ok, $b.ok, $c.error.code)
'@
    Assert-Harness ($result.ok -and ($result.results[0] -join ',') -eq 'True,True,BUDGET_EXCEEDED') "Configured shared request budget is enforced on the host ($(ConvertTo-Json $result -Depth 10 -Compress))"
    $ctx.CodeModeOptions.MaxBridgeRequests = 100
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code 'Get-AgentTools -Limit 2'
    Assert-Harness ($result.error.code -eq 'INVALID_ARGUMENT') 'Configured discovery page ceiling is enforced'
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code "Save-AgentState a '123456789'"
    Assert-Harness ($result.error.code -eq 'STATE_QUOTA_EXCEEDED' -and $ctx.CodeModeState.Values.Count -eq 0) 'Configured state value limit rolls back without committing'
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code 'Save-AgentState a 1; Save-AgentState b 1'
    Assert-Harness ($result.error.code -eq 'STATE_QUOTA_EXCEEDED' -and $ctx.CodeModeState.Values.Count -eq 0) 'Configured state key quota rejects new entries and rolls back the transaction'
    $ctx.CodeModeOptions.MaxStateKeys = 2
    $ctx.CodeModeOptions.MaxStateBytes = 3
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code 'Save-AgentState a 1; Save-AgentState b 1'
    Assert-Harness ($result.error.code -eq 'STATE_QUOTA_EXCEEDED' -and $ctx.CodeModeState.Values.Count -eq 0) 'Configured total state byte quota includes keys'

    $ctx.CodeModeOptions = @{ MaxArgumentChars = 8 }
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code "Write-AgentResult (Invoke-AgentTool get_datetime @{ value = 'too-large' }).error.code"
    Assert-Harness ($result.ok -and $result.results[0] -eq 'INVALID_ARGUMENT') 'Configured argument transport ceiling rejects locally'
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code "Write-AgentResult (Invoke-AgentTool ('n' * 10000)).error.code"
    Assert-Harness ($result.ok -and $result.results[0] -eq 'INVALID_ARGUMENT') 'Oversized tool names cannot inflate a bridge failure envelope'
    $ctx.CodeModeOptions = @{ MaxResultChars = 4 }
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code "Write-AgentResult 'large'"
    Assert-Harness ($result.error.code -eq 'BUDGET_EXCEEDED') 'Configured explicit result character ceiling is enforced'

    $ctx.CodeModeOptions = @{ MaxConcurrency = 1 }
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code 'Write-AgentResult (Invoke-AgentTools @(@{name="get_datetime"}, @{name="get_datetime"}) -ThrottleLimit 8)'
    Assert-Harness ($result.ok -and $result.results[0].Count -eq 2 -and @($result.results[0] | Where-Object { -not $_.ok }).Count -eq 0) 'Configured concurrency clamp retains ordered successful batch results'

    $ctx = $codeModeContext.Clone()
    $ctx.CodeModeOptions = @{ MaxDiagnosticRecords = 2; MaxOutputRecords = 3; MaxTelemetryEvents = 4 }
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code @'
1..12 | % { Write-Warning 'synthetic-private-output'; 'incidental' }
$null = Invoke-AgentTool get_datetime
Write-AgentResult 7
'@
    Assert-Harness ($result.ok -and $result.truncated -and $result.omitted.warnings -eq 10 -and $result.omitted.output -eq 9) 'Diagnostic and incidental record retention reports omitted counts'
    $events = $ctx.CodeModeTelemetry.ToArray()
    $eventJson = ConvertTo-Json -InputObject $events -Depth 10 -Compress
    Assert-Harness ($events.Count -le 4 -and $ctx.CodeModeTelemetryOmitted -gt 0 -and $eventJson -notmatch 'synthetic-private-output|incidental|Write-AgentResult') 'Bounded telemetry contains metadata only and reports dropped events'
    Assert-Harness (@($events | Where-Object { $_.outer_call_id -ne 'codemode_bridge' }).Count -eq 0 -and @($events | Where-Object event -eq 'request').Count -eq 1) 'Nested metadata correlates to the outer provider call ID'
    $ctx.CodeModeLog = { throw 'synthetic logger failure' }
    $result = Invoke-CodeModeBridgeFixture -Context $ctx -Code 'Write-AgentResult 1'
    Assert-Harness ($result.ok -and $result.results[0] -eq 1) 'Metadata logger failure cannot fail or replay execution'

    # One mocked model script discovers a synthetic MCP tool, makes dependent calls, filters,
    # stages state and returns a concise result. Keep measurements separate from provider usage.
    $configPath = Join-Path $codeModeRoot 'phase06-config.json'
    [IO.File]::WriteAllText($configPath, '{"Mode":"Only","Limits":{"MaxConcurrency":1,"MaxBridgeRequests":12}}')
    $workload = @'
$name = (Find-AgentTool 'fixture echo').tools | Where-Object name -eq mcp_fixture_echo | Select-Object -ExpandProperty name
$null = Get-AgentTool $name
$first = Invoke-AgentTool $name @{ value = 'synthetic-alpha' }
if (-not $first.ok) { throw 'First echo failed' }
$next = Invoke-AgentTool $name @{ value = ($first.data.arguments.value + '-beta') }
if (-not $next.ok) { throw 'Dependent echo failed' }
$matches = @(@($first.data.arguments.value, $next.data.arguments.value) | Where-Object { $_ -like '*-beta' })
Save-AgentState phase06.matches $matches
Write-AgentResult @{ matches = $matches; count = $matches.Count }
'@
    $contextPath = Join-Path $codeModeRoot 'phase06-context.json'
    $runOptions = $e2e.Clone()
    $runOptions.McpServers = @{ fixture = $bridgeMcp }
    $runOptions.NoPromptHistory = $true
    $measurements = @()
    foreach ($mode in 'On', 'Only') {
        $call = New-HarnessCall codemode @{ code = $workload; description = 'synthetic release workload' } "phase06-$mode"
        Set-HarnessResponses @((New-HarnessResponse '' @($call)), (New-HarnessResponse 'done'))
        $run = Invoke-AgentHarness 'Synthetic release workload' @runOptions -CodeMode $mode -CodeModeConfigPath $configPath -SaveContextPath $contextPath -PassThru
        $requests = @(Get-HarnessRequests)
        $tools = @($run.Messages | Where-Object role -eq tool)
        $value = ConvertFrom-CodeModeResult $tools[0].content
        Assert-Harness ($requests.Count -eq 2 -and $tools.Count -eq 1 -and $tools[0].tool_call_id -ceq $call.id -and $value.ok -and
            $value.results[0].matches.Count -eq 1 -and $value.results[0].matches[0] -ceq 'synthetic-alpha-beta') "Release workload $mode discovers, calls, filters and returns one coherent outer result"
        $snapshot = Get-Content -LiteralPath $contextPath -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
        Assert-Harness ($snapshot.codeModeState.values['phase06.matches'] -ceq '["synthetic-alpha-beta"]') "Release workload $mode persists only committed state"
        $nested = @($run.CodeModeTelemetry | Where-Object { $_.event -eq 'request' -and $_.tool -eq 'mcp_fixture_echo' })
        Assert-Harness ($nested.Count -eq 2 -and $nested[0].call_id -cne $nested[1].call_id -and @($nested | Where-Object outer_call_id -ne $call.id).Count -eq 0) "Release workload $mode correlates nested IDs without provider tool messages"
        $measurements += @{ mode = $mode; schema_estimate = $run.ToolSchemaTokenEstimate; requests = $requests.Count; output_bytes = [Text.Encoding]::UTF8.GetByteCount($tools[0].content) }
    }
    Assert-Harness ($measurements[1].schema_estimate -lt $measurements[0].schema_estimate -and $measurements[0].requests -eq $measurements[1].requests) 'Measured Only schema exposure decreases for the same deterministic workload with identical inference count'
    Write-Host ('CodeMode release measurements: ' + (ConvertTo-Json -InputObject $measurements -Compress))

    Set-HarnessResponses @((New-HarnessResponse 'off'))
    $off = Invoke-AgentHarness 'Rollback to Off' @e2e -CodeMode Off -ContextPath $contextPath -PassThru
    Assert-Harness ($null -eq $off.PSObject.Properties['CodeModeTelemetry'] -and @(Get-HarnessRequests)[0].Body.tools.function.name -notcontains 'codemode') 'Rollback Off resumes a CodeMode snapshot without telemetry or helper exposure'
}