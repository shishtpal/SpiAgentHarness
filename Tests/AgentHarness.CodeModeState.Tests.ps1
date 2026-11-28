# Phase 04 state transactions, exercised in fresh runspaces using the existing isolated fixture.
function Invoke-CodeModeStateFixture {
    param([string]$Code, [hashtable]$Context = $codeModeStateContext, [int]$Timeout = 20)
    ConvertFrom-CodeModeResult (Invoke-CodeModeFixture @{ code = $Code; description = 'synthetic state test'; timeout_seconds = $Timeout } $Context)
}

$codeModeStateContext = $codeModeContext.Clone()
$codeModeStateContext.CodeModeState = & $module { New-AgentHarnessCodeModeStateStore }
$stateResult = Invoke-CodeModeStateFixture @'
$object = [pscustomobject]@{ z = @(7); a = '2025-01-01T01:55:00+06:30' }
Save-AgentState Demo $object
Save-AgentState demo $null
Save-AgentState count @()
$object.z[0] = 99
$copy = Get-AgentState Demo
$copy.value.z[0] = 42
$read = Get-AgentState Demo
Write-AgentResult @{
    read = $read; null_value = Get-AgentState demo; missing = Get-AgentState missing
    empty = ((Get-AgentState count).value -is [array] -and (Get-AgentState count).value.Count -eq 0)
    string_preserved = ($read.value.a -is [string] -and $read.value.a -ceq '2025-01-01T01:55:00+06:30')
    no_host_store = (-not $__AgentCodeModeState.ContainsKey('Transaction'))
}
'@
Assert-Harness ($stateResult.ok -and $stateResult.results[0].read.exists -and $stateResult.results[0].read.value.z.Count -eq 1 -and $stateResult.results[0].read.value.z[0] -eq 7) "State reads staged values and returns defensive copies ($($stateResult.error.message))"
Assert-Harness ($stateResult.results[0].null_value.exists -and $null -eq $stateResult.results[0].null_value.value -and -not $stateResult.results[0].missing.exists) 'State distinguishes null from missing and treats keys as case-sensitive'
Assert-Harness ($stateResult.results[0].empty -and $stateResult.results[0].string_preserved -and $stateResult.results[0].no_host_store) 'State preserves empty arrays, ISO text, and does not share the transaction with the worker'
Assert-Harness ($codeModeStateContext.CodeModeState.Values['Demo'] -ceq '{"a":"2025-01-01T01:55:00+06:30","z":[7]}') 'State object properties serialize in ordinal order with minimal JSON'
$stateResult = Invoke-CodeModeStateFixture @'
Write-AgentResult (Get-AgentState Demo).value.z[0]
Write-AgentResult (Remove-AgentState Demo)
Write-AgentResult (Remove-AgentState Demo)
Write-AgentResult (Get-AgentState Demo).exists
'@
Assert-Harness ($stateResult.ok -and $stateResult.results[0] -eq 7 -and $stateResult.results[1] -and -not $stateResult.results[2] -and -not $stateResult.results[3]) 'Separate scripts see committed state and a staged removal immediately'
Assert-Harness (-not (Invoke-CodeModeStateFixture 'Write-AgentResult (Get-AgentState Demo).exists').results[0]) 'Removal commits across invocations'

foreach ($case in @(
        @{ Code = 'Save-AgentState "" 1'; Error = 'STATE_INVALID_KEY' },
        @{ Code = 'Save-AgentState "bad key" 1'; Error = 'STATE_INVALID_KEY' },
        @{ Code = 'Save-AgentState ("a" * 129) 1'; Error = 'STATE_INVALID_KEY' },
        @{ Code = 'Save-AgentState ("a" + [char]10) 1'; Error = 'STATE_INVALID_KEY' },
        @{ Code = '$a = @{}; $a.self = $a; Save-AgentState cycle $a'; Error = 'STATE_INVALID_VALUE' },
        @{ Code = 'Save-AgentState unsupported (Get-Date)'; Error = 'STATE_INVALID_VALUE' },
        @{ Code = 'Save-AgentState number ([double]::NaN)'; Error = 'STATE_INVALID_VALUE' },
        @{ Code = 'Save-AgentState member @{ 1 = "not a string key" }'; Error = 'STATE_INVALID_VALUE' })) {
    $stateResult = Invoke-CodeModeStateFixture $case.Code
    Assert-Harness (-not $stateResult.ok -and $stateResult.error.code -ceq $case.Error) "State rejects invalid input: $($case.Code) ($($stateResult.error.code))"
}

$stateResult = Invoke-CodeModeStateFixture @'
$s = [string][char]0x754c * 21844 + 'ab' # 65536 JSON UTF-8 bytes including quotes.
Save-AgentState utf8 $s
try { Save-AgentState utf8 ($s + 'c') } catch { Write-AgentResult ($_.Exception.Message -like 'STATE_QUOTA_EXCEEDED:*') }
Write-AgentResult ((Get-AgentState utf8).value -ceq $s)
'@
Assert-Harness ($stateResult.ok -and $stateResult.results[0] -and $stateResult.results[1]) "UTF-8 quota counts bytes, not characters, and rejects oversized replacements without losing the value ($($stateResult.error.message))"
$stateResult = Invoke-CodeModeStateFixture @'
$s = 'x' * 65534
for ($i = 1; $i -lt 15; $i++) { Save-AgentState "large.$i" $s }
try { Save-AgentState too-large $s } catch { Write-AgentResult ($_.Exception.Message -like 'STATE_QUOTA_EXCEEDED: Total*') }
Write-AgentResult (Get-AgentState too-large).exists
'@
Assert-Harness ($stateResult.ok -and $stateResult.results[0] -and -not $stateResult.results[1]) "Total state quota includes keys and values ($($stateResult.error.message))"
$stateFullContext = $codeModeContext.Clone()
$stateFullContext.CodeModeState = & $module {
    $data = @{}
    1..256 | ForEach-Object { $data["key$_"] = 'null' }
    ConvertFrom-AgentHarnessCodeModeStateSnapshot -Snapshot @{ version = 1L; values = $data }
}
$stateResult = Invoke-CodeModeStateFixture @'
try { Save-AgentState overflow 1 } catch { Write-AgentResult ($_.Exception.Message -like 'STATE_QUOTA_EXCEEDED:*256 keys*') }
Save-AgentState key1 1
Write-AgentResult (Get-AgentState key1).value
'@ $stateFullContext
Assert-Harness ($stateResult.ok -and $stateResult.results[0] -and $stateResult.results[1] -eq 1) 'The key quota permits replacements but not a 257th key'

$null = Invoke-CodeModeStateFixture 'Save-AgentState rollback before'
$stateSmallContext = $codeModeStateContext.Clone(); $stateSmallContext.MaxToolOutputChars = 1000
foreach ($case in @(
        @{ Code = "Set-Content -LiteralPath 'state-effect.txt' -Value synthetic; throw 'stop'"; Error = 'SCRIPT_FAILED'; Context = $codeModeStateContext; Timeout = 20 },
        @{ Code = "Write-Error 'nonterminating'"; Error = 'STATE_ROLLED_BACK'; Context = $codeModeStateContext; Timeout = 20 },
        @{ Code = 'Write-AgentResult ("x" * 3000)'; Error = 'BUDGET_EXCEEDED'; Context = $stateSmallContext; Timeout = 20 },
        @{ Code = 'Start-Sleep -Seconds 20'; Error = 'TIMEOUT'; Context = $codeModeStateContext; Timeout = 2 })) {
    $stateResult = Invoke-CodeModeStateFixture -Code ("Save-AgentState rollback after; " + $case.Code) -Context $case.Context -Timeout $case.Timeout
    Assert-Harness (-not $stateResult.ok -and $stateResult.error.code -ceq $case.Error -and $codeModeStateContext.CodeModeState.Values['rollback'] -ceq '"before"') "Failed CodeMode result discards staged state ($($case.Error), actual $($stateResult.error.code))"
}
Assert-Harness (Test-Path -LiteralPath (Join-Path $codeModeRoot 'state-effect.txt')) 'State rollback does not revert other script side effects'

$stateConflict = & $module {
    $store = New-AgentHarnessCodeModeStateStore
    $first = New-AgentHarnessCodeModeStateTransaction -Store $store
    $second = New-AgentHarnessCodeModeStateTransaction -Store $store
    $first.Values['key'] = '1'; $first.Dirty = $true
    $second.Values['key'] = '2'; $second.Dirty = $true
    $initial = Complete-AgentHarnessCodeModeStateCommit -Store $store -Transaction $first
    $conflict = Complete-AgentHarnessCodeModeStateCommit -Store $store -Transaction $second
    $null -eq $initial -and $conflict.code -ceq 'STATE_CONFLICT' -and $conflict.retryable -and $store.Values['key'] -ceq '1' -and $store.Revision -eq 1
}
Assert-Harness $stateConflict 'Interleaved updates on the same session revision cannot overwrite each other silently'