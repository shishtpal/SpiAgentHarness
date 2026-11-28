# CodeMode Phases 01-02: isolated fixture, fresh runspaces and mocked providers. No live requests.
function Invoke-CodeModeFixture {
    param([hashtable]$Arguments, [hashtable]$Context = $codeModeContext)
    $json = ConvertTo-Json -InputObject $Arguments -Depth 10 -Compress
    & $module {
        param($json, $context)
        $table = Get-AgentHarnessToolTable -AllowCodeMode
        (Invoke-AgentHarnessToolCall -Call @{ id = 'codemode_fixture'; function = @{ name = 'codemode'; arguments = $json } } `
            -ToolTable $table -Context $context -MaxOutputChars 100000).content
    } $json $Context
}
function ConvertFrom-CodeModeResult { param([string]$Text) ConvertFrom-Json -InputObject $Text -AsHashtable -NoEnumerate }

$codeModeRoot = Join-Path $fixture 'codemode-root'
$null = New-Item -ItemType Directory -Path $codeModeRoot -Force
$codeModeContext = @{ Root = $codeModeRoot; YOLO = $true; Quiet = $true; CodeMode = 'On'; AllowShell = $true; AllowWrite = $true; MaxToolOutputChars = 8000 }

# Off by default: tool exposure is identical and contains no codemode.
$defaultNames = & $module { @((Get-AgentHarnessToolTable).Keys) }
$offNames = & $module { @((Get-AgentHarnessToolTable -AllowCodeMode:$false).Keys) }
Assert-Harness ($defaultNames -notcontains 'codemode' -and (($defaultNames -join ',') -ceq ($offNames -join ','))) 'CodeMode Off keeps identical tool exposure'
$onNames = & $module { @((Get-AgentHarnessToolTable -AllowCodeMode).Keys) }
Assert-Harness ($onNames -contains 'codemode' -and (@($onNames | Where-Object { $_ -ne 'codemode' }) -join ',') -ceq ($defaultNames -join ',')) 'CodeMode On adds only codemode'
Assert-Harness (-not (& $module { (Get-AgentHarnessToolTable -AllowCodeMode -AllowShell:$false).Contains('codemode') })) 'Shell denial omits codemode'
Assert-Harness (-not (& $module { (Get-AgentHarnessToolTable -AllowCodeMode -AllowWrite:$false).Contains('codemode') })) 'Write denial omits codemode'
Assert-Harness (-not (& $module { (Get-AgentHarnessToolTable -AllowCodeMode -NoBuiltinTools).Contains('codemode') })) 'NoBuiltinTools omits codemode'

# Policy and approval denial: no side effect.
$marker = Join-Path $codeModeRoot 'side-effect.txt'
$sideEffect = "Set-Content -LiteralPath '$marker' -Value x"
foreach ($case in @(
        @{ Name = 'shell'; Change = @{ AllowShell = $false }; Code = 'POLICY_DENIED' },
        @{ Name = 'write'; Change = @{ AllowWrite = $false }; Code = 'POLICY_DENIED' },
        @{ Name = 'off'; Change = @{ CodeMode = 'Off' }; Code = 'DISABLED' })) {
    $ctx = $codeModeContext.Clone(); foreach ($key in $case.Change.Keys) { $ctx[$key] = $case.Change[$key] }
    $text = Invoke-CodeModeFixture @{ code = $sideEffect; description = 'deny' } $ctx
    Assert-Harness ($text -like "ERROR: $($case.Code):*" -and -not (Test-Path -LiteralPath $marker)) "Denied $($case.Name) policy has no side effect"
}
$savedCodeModeConfirm = & $module { ${function:Confirm-AgentHarnessAction} }
try {
    & $module { function script:Confirm-AgentHarnessAction { param($c, $d) $script:CodeModeApproval = $d; $false } }
    $ctx = $codeModeContext.Clone(); $ctx.YOLO = $false
    $text = Invoke-CodeModeFixture @{ code = $sideEffect; description = 'write marker' } $ctx
    $approvalText = & $module { $script:CodeModeApproval }
    Assert-Harness ($text -like 'ERROR: APPROVAL_DENIED:*' -and -not (Test-Path -LiteralPath $marker)) 'Rejected approval has no side effect'
    Assert-Harness ($approvalText -like '*write marker*' -and $approvalText -like "*$sideEffect*") 'Approval shows description and exact script'
}
finally { & $module { param($f) ${function:script:Confirm-AgentHarnessAction} = $f } $savedCodeModeConfirm }

# Argument validation and syntax errors never execute.
Assert-Harness ((Invoke-CodeModeFixture @{ code = "$sideEffect; if (" ; description = 'bad' }) -like 'ERROR: INVALID_ARGUMENT: PowerShell syntax error*' -and -not (Test-Path -LiteralPath $marker)) 'Invalid syntax is rejected before execution'
Assert-Harness ((Invoke-CodeModeFixture @{ code = '1'; description = 'x'; extra = 1 }) -like 'ERROR: INVALID_ARGUMENT: Unknown*') 'Unknown arguments rejected'
Assert-Harness ((Invoke-CodeModeFixture @{ code = '1'; description = ' ' }) -like 'ERROR: INVALID_ARGUMENT: description*') 'Blank description rejected'
Assert-Harness ((Invoke-CodeModeFixture @{ code = '1'; description = 'x'; timeout_seconds = 0 }) -like 'ERROR: INVALID_ARGUMENT: timeout*') 'Nonpositive timeout rejected'

# Arithmetic, loops, pipelines and structured values.
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ description = 'compute'; code = @'
$sum = 0; foreach ($i in 1..10) { $sum += $i }
Write-AgentResult -InputObject $sum
1..3 | ForEach-Object { $_ * 2 } | Write-AgentResult
Write-AgentResult -InputObject @(7)
Write-AgentResult -InputObject $null
Write-AgentResult -InputObject ([ordered]@{ name = 'Zoë ✓ 日本'; nested = @{ list = @(1, @{ deep = $true }) } })
'@ })
Assert-Harness ($r.ok -and $r.status -eq 'completed' -and $r.results.Count -eq 5) 'Successful script returns five explicit results'
Assert-Harness ($r.results[0] -eq 55 -and (@($r.results[1]) -join ',') -eq '2,4,6') 'Scalar and pipeline array results'
Assert-Harness ($r.results[2] -is [array] -and $r.results[2].Count -eq 1 -and $r.results[2][0] -eq 7) 'Explicit single-element array is not enumerated'
Assert-Harness ($null -eq $r.results[3]) 'Null result preserved'
Assert-Harness ($r.results[4].name -ceq 'Zoë ✓ 日本' -and $r.results[4].nested.list[1].deep -eq $true) 'Nested JSON and Unicode preserved'

# Empty output, nonterminating errors, streams and incidental output.
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = '$null = 1'; description = 'empty' })
Assert-Harness ($r.ok -and $r.results.Count -eq 0 -and $r.output -eq '' -and $r.errors.Count -eq 0) 'Empty script result'
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = "'incidental'; Write-Error 'soft'; Write-Warning 'warn'; Write-Information 'info'; Write-AgentProgress 'step'; Write-AgentResult 1"; description = 'streams' })
Assert-Harness ($r.ok -and $r.output -eq 'incidental' -and $r.errors[0] -like '*soft' -and $r.warnings[0] -eq 'warn' -and $r.information[0] -eq 'info' -and $r.results[0] -eq 1) 'Nonterminating error and streams stay separate'
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = "Write-AgentResult 1`nthrow 'boom'"; description = 'throw' })
Assert-Harness (-not $r.ok -and $r.status -eq 'failed' -and $r.error.code -eq 'SCRIPT_FAILED' -and $r.error.message -eq 'boom' -and $r.error.line -eq 2 -and $r.results[0] -eq 1) 'Throw yields failure with partial results'
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = '$a = @{}; $a.self = $a; Write-AgentResult $a'; description = 'cycle' })
Assert-Harness ($r.error.code -eq 'SERIALIZATION_FAILED' -and -not $r.error.Contains('line')) 'Cyclic value rejected as serialization failure'
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = 'Read-Host "Name"; Write-AgentResult done'; description = 'prompt' })
Assert-Harness ($r.ok -and $r.errors[0] -like '*user interaction*' -and $r.results[0] -eq 'done') 'Host prompts fail instead of hanging'

# Oversize output stays valid JSON within the limit.
$small = $codeModeContext.Clone(); $small.MaxToolOutputChars = 1000
$text = Invoke-CodeModeFixture @{ code = "Write-AgentResult ('x' * 5000); 'y' * 5000"; description = 'big' } $small
$r = ConvertFrom-CodeModeResult $text
Assert-Harness ($text.Length -le 1000 -and $r.truncated -and -not $r.ok -and $r.error.code -eq 'BUDGET_EXCEEDED') 'Oversize output returns bounded valid JSON'
$text = Invoke-CodeModeFixture @{ code = "Write-AgentResult ('x' * 300000)"; description = 'huge' }
Assert-Harness ((ConvertFrom-CodeModeResult $text).error.code -eq 'BUDGET_EXCEEDED') 'Explicit result budget enforced inside runspace'

# Timeout: cooperative stop and no lingering runspace.
$before = @(Get-Runspace).Count
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = 'while ($true) { }'; description = 'spin'; timeout_seconds = 1 })
Assert-Harness ($r.status -eq 'timed_out' -and $r.error.code -eq 'TIMEOUT' -and $r.error.message -like '*cooperatively*' -and $r.duration_ms -lt 5000) 'Timeout stops a loop cooperatively'
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = '1'; description = 'clamp'; timeout_seconds = 100000 })
Assert-Harness ($r.ok) 'Large timeout is clamped rather than rejected'
Assert-Harness (@(Get-Runspace).Count -eq $before) 'Runspaces disposed after success, error and timeout'

# Isolation: variables, host location and module state.
$hostLocation = (Get-Location).Path
$null = Invoke-CodeModeFixture @{ code = '$global:leak = 42; $script:leak2 = 1; Set-Location ..'; description = 'set' }
$r = ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = 'Write-AgentResult -InputObject @(($null -eq $global:leak), (Get-Location).Path)'; description = 'get' })
Assert-Harness ($r.results[0][0] -eq $true -and $r.results[0][1] -eq $codeModeRoot) "Invocations do not share variables ($(ConvertTo-Json $r.results -Compress)) "
Assert-Harness ((Get-Location).Path -eq $hostLocation -and $null -eq $global:leak -and $null -eq (& $module { $script:leak2 })) 'Host location and module variables unchanged'

# End to end: provider sees codemode only when enabled; no extra provider call inside execution.
$e2e = @{ Model = 'custom-model'; ChatUri = 'https://provider.invalid/chat'; WorkingDirectory = $codeModeRoot; Quiet = $true; YOLO = $true; NoAgentsFile = $true; NoModelRecovery = $true; NoPromptSound = $true }
Set-HarnessResponses @((New-HarnessResponse 'done'))
$null = Invoke-AgentHarness 'plain' @e2e
Assert-Harness (@(Get-HarnessRequests)[0].Body.tools.function.name -notcontains 'codemode') 'Default provider request omits codemode'
$call = New-HarnessCall codemode '{"code":"$t = 0; 1..4 | % { $t += $_ }; Write-AgentResult -InputObject @{ total = $t }","description":"sum"}'
Set-HarnessResponses @((New-HarnessResponse '' @($call)), (New-HarnessResponse 'done'))
$null = Invoke-AgentHarness 'sum' @e2e -CodeMode On
$requests = @(Get-HarnessRequests)
$toolMessage = @($requests[1].Body.messages | Where-Object role -eq 'tool')[0].content
Assert-Harness ($requests.Count -eq 2 -and $requests[0].Body.tools.function.name -contains 'codemode' -and $toolMessage -like '*"total":10*') 'Model-facing codemode executes with no extra provider call'
Set-HarnessResponses @((New-HarnessResponse 'done'))
$null = Invoke-AgentHarness 'noshell' @e2e -CodeMode On -NoShellTool
Assert-Harness (@(Get-HarnessRequests)[0].Body.tools.function.name -notcontains 'codemode') 'NoShellTool omits codemode even when On'

# Phase 02: Invoke-AgentTool bridge.
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeBridge.Tests.ps1')

# Phase 03: discovery, Only exposure and config precedence.
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeDiscovery.Tests.ps1')

# Phase 04: transactional state, context persistence and typed decisions.
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeState.Tests.ps1')
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeStateContext.Tests.ps1')
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeDecision.Tests.ps1')

# Phase 05: bounded batches and cancellation.
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeBatch.Tests.ps1')
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeLifecycle.Tests.ps1')
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeMcpCancellation.Tests.ps1')

# Phase 06: telemetry, resource ceilings and release regressions.
. (Join-Path $PSScriptRoot 'AgentHarness.CodeModeHardening.Tests.ps1')