# CodeMode Phase 02 tool bridge. Dot-sourced by AgentHarness.CodeMode.Tests.ps1; synthetic tools, mocked providers, fixture MCP server.
$global:CodeModeBridgeLog = [Collections.ArrayList]::Synchronized([Collections.ArrayList]::new())
function New-CodeModeBridgeTable {
    $table = & $module { Get-AgentHarnessToolTable -AllowCodeMode -NoBuiltinTools:$false }
    $table['fake_echo'] = @{
        Description = 'Synthetic echo'
        Parameters = @{ type = 'object'; additionalProperties = $false; required = @('path'); properties = @{ path = @{ type = 'string' }; count = @{ type = 'integer' }; options = @{ type = 'object'; properties = @{ deep = @{ type = 'boolean' } } } } }
        Script = { param($a, $ctx) $null = $global:CodeModeBridgeLog.Add(@{ tool = 'fake_echo'; args = $a; thread = [Threading.Thread]::CurrentThread.ManagedThreadId }); ConvertTo-Json -Compress -Depth 10 -InputObject @{ echoed = $a.path; count = $a.count; deep = $a.options.deep } }
    }
    $table['fake_text'] = @{ Description = 'Plain text'; Parameters = @{ type = 'object'; properties = @{} }; Script = { param($a, $ctx) $null = $global:CodeModeBridgeLog.Add(@{ tool = 'fake_text' }); 'plain text' } }
    $table['fake_fail'] = @{ Description = 'Fails'; Parameters = @{ type = 'object'; properties = @{} }; Script = { param($a, $ctx) 'ERROR: synthetic failure' } }
    $table['fake_throw'] = @{ Description = 'Throws'; Parameters = @{ type = 'object'; properties = @{} }; Script = { param($a, $ctx) throw 'synthetic exception' } }
    $table['fake_slow'] = @{ Description = 'Slow'; Parameters = @{ type = 'object'; properties = @{} }; Script = { param($a, $ctx) Start-Sleep -Milliseconds 2500; $null = $global:CodeModeBridgeLog.Add(@{ tool = 'fake_slow' }); 'slow done' } }
    $table['fake_media'] = @{ Description = 'Media'; Parameters = @{ type = 'object'; properties = @{} }; Script = { param($a, $ctx) return @{ ContentParts = @(@{ type = 'text'; text = 'Image: a.png (10 bytes, image/png)' }, @{ type = 'image_url'; image_url = @{ url = 'data:image/png;base64,AA==' } }) } } }
    # Bound to the module session state so the (mocked) private approval command resolves like a built-in tool.
    $writeScript = & $module { { param($a, $ctx) if (-not (Confirm-AgentHarnessAction $ctx 'fake write')) { return 'ERROR: the user denied this edit.' }; Set-Content -LiteralPath (Join-Path $ctx.Root 'bridge-approval.txt') -Value x; 'written' } }
    $table['fake_write'] = @{ Description = 'Approval-gated write'; RequiresApproval = $true; Parameters = @{ type = 'object'; properties = @{} }; Script = $writeScript }
    $table
}
function Invoke-CodeModeBridgeFixture {
    param([string]$Code, [hashtable]$Context, [int]$Timeout = 30)
    if (-not $Context) { $Context = $codeModeContext.Clone() }
    $table = New-CodeModeBridgeTable
    $Context.CodeModeToolTable = $table
    $json = ConvertTo-Json -Compress -InputObject @{ code = $Code; description = 'bridge'; timeout_seconds = $Timeout }
    $text = & $module {
        param($json, $context, $table)
        (Invoke-AgentHarnessToolCall -Call @{ id = 'codemode_bridge'; function = @{ name = 'codemode'; arguments = $json } } -ToolTable $table -Context $context -MaxOutputChars 100000).content
    } $json $Context $table
    ConvertFrom-CodeModeResult $text
}

# Dependent calls in one execution, validated arguments, structured data, host-thread dispatch.
$global:CodeModeBridgeLog.Clear()
$hostThread = [Threading.Thread]::CurrentThread.ManagedThreadId
$r = Invoke-CodeModeBridgeFixture @'
$a = Invoke-AgentTool -Name fake_echo -Arguments @{ path = 'README.md'; count = 2; options = @{ deep = $true } }
$b = Invoke-AgentTool fake_echo @{ path = "$($a.data.echoed).bak" }
$t = Invoke-AgentTool fake_text
Write-AgentResult -InputObject @($a.ok, $a.data.echoed, $a.data.count, $a.data.deep, $b.data.echoed, $t.data, $a.tool, [bool]$a.call_id, ($null -eq $a.error))
'@
Assert-Harness ($r.ok -and $r.tool_calls -eq 3) "Three nested calls in one execution ($(ConvertTo-Json $r -Compress -Depth 10))"
Assert-Harness ((@($r.results[0]) -join '|') -eq 'True|README.md|2|True|README.md.bak|plain text|fake_echo|True|True') "Nested envelopes return exact structured data and dependent results ($(ConvertTo-Json $r -Compress -Depth 10))"
Assert-Harness ($global:CodeModeBridgeLog.Count -eq 3 -and @($global:CodeModeBridgeLog | Where-Object { $_.thread -and $_.thread -ne $hostThread }).Count -eq 0) 'Handlers run on the host owner thread'
Assert-Harness ($global:CodeModeBridgeLog[0].args.options.deep -eq $true -and $global:CodeModeBridgeLog[0].args.count -eq 2) 'Handler receives validated hashtable arguments'

# Rejections never execute handlers.
$global:CodeModeBridgeLog.Clear()
$r = Invoke-CodeModeBridgeFixture @'
Write-AgentResult -InputObject @(
    (Invoke-AgentTool -Name missing_tool).error.code,
    (Invoke-AgentTool -Name FAKE_ECHO -Arguments @{ path = 'x' }).error.code,
    (Invoke-AgentTool -Name fake_echo -Arguments @{}).error.code,
    (Invoke-AgentTool -Name fake_echo -Arguments @{ path = 'x'; extra = 1 }).error.code,
    (Invoke-AgentTool -Name fake_echo -Arguments @{ path = 5 }).error.code,
    (Invoke-AgentTool -Name fake_echo -Arguments @{ path = 'x'; options = @{ deep = 'no' } }).error.code,
    (Invoke-AgentTool -Name fake_echo -Arguments 'not a hashtable').error.code,
    (Invoke-AgentTool -Name codemode -Arguments @{ code = '1'; description = 'x' }).error.code,
    (Invoke-AgentTool -Name fake_fail).error.code,
    (Invoke-AgentTool -Name fake_throw).error.message)
'@
$codes = @($r.results[0])
Assert-Harness (($codes[0..7] -join ',') -eq 'TOOL_NOT_FOUND,TOOL_NOT_FOUND,INVALID_ARGUMENT,INVALID_ARGUMENT,INVALID_ARGUMENT,INVALID_ARGUMENT,INVALID_ARGUMENT,RECURSION_DENIED') "Unknown, case-mismatched, invalid and recursive calls rejected ($($codes -join ','))"
Assert-Harness ($global:CodeModeBridgeLog.Count -eq 0) 'Rejected calls never execute handlers'
Assert-Harness ($codes[8] -eq 'TOOL_FAILED' -and $codes[9] -like '*synthetic exception*') 'Tool failures and dispatcher exceptions map to TOOL_FAILED'
Assert-Harness ($r.tool_calls -eq 9) 'Locally rejected arguments do not reach the bridge; bridge attempts are counted'

# Budget: every attempt counts, including denied ones.
$global:CodeModeBridgeLog.Clear()
$r = Invoke-CodeModeBridgeFixture @'
$null = Invoke-AgentTool -Name codemode -Arguments @{}
$codes = foreach ($i in 1..101) { (Invoke-AgentTool -Name fake_text).error.code }
Write-AgentResult -InputObject @(@($codes | Where-Object { $null -eq $_ }).Count, $codes[-1], $codes[-2])
'@
Assert-Harness ($r.results[0][0] -eq 99 -and $r.results[0][1] -eq 'BUDGET_EXCEEDED' -and $r.results[0][2] -eq 'BUDGET_EXCEEDED' -and $global:CodeModeBridgeLog.Count -eq 99 -and $r.tool_calls -eq 102) 'Per-execution budget counts denied calls and stops dispatch'

# Nested approval: outer approval does not authorize a gated nested tool; denial has no side effect.
$bridgeMarker = Join-Path $codeModeRoot 'bridge-approval.txt'
$savedBridgeConfirm = & $module { ${function:Confirm-AgentHarnessAction} }
try {
    & $module {
        $script:BridgePrompts = [Collections.Generic.List[string]]::new()
        function script:Confirm-AgentHarnessAction { param($Ctx, [string]$Description) $script:BridgePrompts.Add($Description); $Description -like 'run CodeMode*' }
    }
    $ctx = $codeModeContext.Clone(); $ctx.YOLO = $false
    $r = Invoke-CodeModeBridgeFixture -Context $ctx -Code '$w = Invoke-AgentTool fake_write; Write-AgentResult -InputObject @($w.ok, $w.error.code)'
    $prompts = & $module { @($script:BridgePrompts) }
    Assert-Harness ($r.results[0][0] -eq $false -and $r.results[0][1] -eq 'APPROVAL_DENIED' -and -not (Test-Path -LiteralPath $bridgeMarker)) 'Denied nested approval has no side effect'
    Assert-Harness ($prompts.Count -eq 2 -and $prompts[1] -eq 'fake write') 'Nested tool prompts separately through the host approval UI'
    & $module { function script:Confirm-AgentHarnessAction { param($Ctx, [string]$Description) if ($Description -notlike 'run CodeMode*') { $Ctx.ApprovalFeedback = 'do something else' }; $Description -like 'run CodeMode*' } }
    $r = Invoke-CodeModeBridgeFixture -Context $ctx -Code '$a = Invoke-AgentTool fake_write; $b = Invoke-AgentTool fake_text; Write-AgentResult -InputObject @($a.error.code, $b.error.code)'
    Assert-Harness ($r.results[0][0] -eq 'APPROVAL_DENIED' -and $r.results[0][1] -eq 'APPROVAL_DENIED' -and $ctx.ApprovalFeedback -eq 'do something else') 'Approval guidance skips remaining nested calls and reaches the outer loop'
}
finally { & $module { param($f) ${function:script:Confirm-AgentHarnessAction} = $f } $savedBridgeConfirm }

# Nested media is not attached to the outer result.
$ctx = $codeModeContext.Clone()
$r = Invoke-CodeModeBridgeFixture -Context $ctx -Code '$m = Invoke-AgentTool fake_media; Write-AgentResult -InputObject @($m.ok, $m.media_omitted, $m.data)'
Assert-Harness ($r.results[0][0] -and $r.results[0][1] -and $r.results[0][2] -like '`[image:*' -and $null -eq $ctx._PendingToolMedia) 'Nested media is omitted with a placeholder'

# Timeouts while in flight and while queued: no deadlock, no late dispatch, no leaked runspace.
$global:CodeModeBridgeLog.Clear()
$before = @(Get-Runspace).Count
$timer = [Diagnostics.Stopwatch]::StartNew()
$r = Invoke-CodeModeBridgeFixture -Timeout 1 -Code '$s = Invoke-AgentTool fake_slow; Invoke-AgentTool fake_text; Write-AgentResult $s.error.code'
Assert-Harness ($r.status -eq 'timed_out' -and $timer.ElapsedMilliseconds -lt 10000) "In-flight nested call past the deadline does not deadlock ($($r.status))"
Assert-Harness (@($global:CodeModeBridgeLog | Where-Object { $_.tool -eq 'fake_text' }).Count -eq 0) 'Calls queued after the deadline are not dispatched'
Assert-Harness (@(Get-Runspace).Count -eq $before) 'Bridge timeouts leave no runspace behind'

# Request completion primitives: single completion, late responses and shutdown cancellation.
$completion = & $module {
    $new = { [hashtable]::Synchronized(@{ Id = 'x'; Name = 'fake_text'; Arguments = '{}'; Response = $null; Done = $false; Abandoned = $false; Signal = [Threading.ManualResetEventSlim]::new($false) }) }
    $a = & $new
    $first = Complete-AgentHarnessCodeModeRequest -Request $a -Response '1'
    $second = Complete-AgentHarnessCodeModeRequest -Request $a -Response '2'
    $late = & $new; $late.Abandoned = $true
    $lateResult = Complete-AgentHarnessCodeModeRequest -Request $late -Response '3'
    $state = @{ Requests = [Collections.Concurrent.ConcurrentQueue[object]]::new() }
    $queued = & $new; $state.Requests.Enqueue($queued)
    Invoke-AgentHarnessCodeModeBridge -State $state -Context @{} -Cancel
    @($first, $second, $a.Response, $lateResult, $late.Signal.IsSet, (ConvertFrom-Json $queued.Response).error.code, $state.Requests.Count)
}
Assert-Harness (($completion -join ',') -eq 'True,False,1,False,False,CANCELLED,0') "Requests complete once, late responses are rejected, shutdown cancels queued requests ($($completion -join ','))"

# Worker failure inside the script after nested calls returns a normal failure envelope.
$r = Invoke-CodeModeBridgeFixture -Code '$x = Invoke-AgentTool fake_text; Write-AgentResult $x.data; throw "after bridge"'
Assert-Harness ($r.status -eq 'failed' -and $r.error.code -eq 'SCRIPT_FAILED' -and $r.results[0] -eq 'plain text') 'Worker failure after nested calls keeps partial results'

# End to end: built-in read_file and fixture MCP tools through one outer tool call; MCP connection reused.
Set-Content -LiteralPath (Join-Path $codeModeRoot 'bridge.txt') -Value 'bridge line'
$bridgeMcpLog = Join-Path $codeModeRoot ([guid]::NewGuid().ToString('N') + '.jsonl')
$bridgeMcp = @{ Command = (Get-Command pwsh -ErrorAction Stop).Source; Arguments = @('-NoProfile', '-File', (Join-Path $repo 'Tests/Fixtures/AgentHarness.McpServer.ps1'), '-Mode', 'legacy', '-LogPath', $bridgeMcpLog, '-ReadyPath', ($bridgeMcpLog + '.ready')); AllowedTools = @('echo', 'fail', 'structured'); TimeoutSec = 10 }
$code = @'
$f = Invoke-AgentTool read_file @{ path = 'bridge.txt' }
$one = Invoke-AgentTool mcp_fixture_echo @{ value = 'a' }
$two = Invoke-AgentTool mcp_fixture_echo @{ value = $one.data.calls }
$fail = Invoke-AgentTool mcp_fixture_fail @{}
$s = Invoke-AgentTool mcp_fixture_structured @{}
Write-AgentResult -InputObject @(($f.data -like '*bridge line*'), $one.data.calls, $two.data.calls, ($one.data.pid -eq $two.data.pid), $two.data.arguments.value, $fail.error.code, $fail.error.message, ($s.data -like '*Unsupported MCP content: audio*'), ($s.data -like '*"values":`[1,2`]*'))
'@
$call = New-HarnessCall codemode (ConvertTo-Json -Compress -InputObject @{ code = $code; description = 'bridge e2e' })
Set-HarnessResponses @((New-HarnessResponse '' @($call)), (New-HarnessResponse 'done'))
$null = Invoke-AgentHarness 'bridge' @e2e -CodeMode On -McpServers @{ fixture = $bridgeMcp }
$requests = @(Get-HarnessRequests)
$toolMessages = @($requests[1].Body.messages | Where-Object role -eq 'tool')
$envelope = ConvertFrom-CodeModeResult $toolMessages[0].content
$initializations = @(Get-Content -LiteralPath $bridgeMcpLog | ForEach-Object { ConvertFrom-Json -InputObject $_ -AsHashtable } | Where-Object { $_.method -eq 'initialize' }).Count
Assert-Harness ($requests.Count -eq 2 -and $toolMessages.Count -eq 1 -and $toolMessages[0].tool_call_id -eq $call.id) 'Nested calls create no extra provider request or orphan tool message'
Assert-Harness ((@($envelope.results[0]) -join '|') -eq 'True|1|2|True|1|TOOL_FAILED|synthetic tool failure|True|True' -and $envelope.tool_calls -eq 5) "Built-in and MCP tools callable through the bridge ($(ConvertTo-Json $envelope -Compress -Depth 10))"
Assert-Harness ($initializations -eq 1) 'Existing MCP session reused without reconnecting'
Remove-Variable -Name CodeModeBridgeLog -Scope Global