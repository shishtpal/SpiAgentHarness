# Phase 04 state across context exports, independent resume branches, and failed atomic replacement.
$stateContextOptions = @{
    Model = 'mock-model'; ChatUri = 'https://fixture.invalid/v1/chat'; WorkingDirectory = $codeModeRoot
    Quiet = $true; YOLO = $true; NoStream = $true; NoAgentsFile = $true; NoSkills = $true
    NoPromptHistory = $true; NoCompletionPrompt = $true; NoModelRecovery = $true; PassThru = $true
}
function Invoke-CodeModeStateContextFixture {
    param([string]$Code, [hashtable]$Options = @{}, [string]$Summary)
    $argsJson = ConvertTo-Json -Compress -InputObject @{ code = $Code; description = 'state context fixture' }
    $responses = @((New-HarnessResponse '' @((New-HarnessCall 'codemode' $argsJson))), (New-HarnessResponse 'done'))
    if ($Summary) { $responses += New-HarnessResponse $Summary }
    Set-HarnessResponses $responses
    Invoke-AgentHarness 'Synthetic state workflow' @stateContextOptions -CodeMode Only @Options
}
function Read-CodeModeStateContextFixture {
    param([string]$Path)
    & $module { param($r, $p) Read-AgentHarnessContext -Root $r -Path $p } $codeModeRoot $Path
}
function Get-CodeModeStateContextFixtureResult {
    param([object]$Run)
    ConvertFrom-CodeModeResult (@($Run.Messages | Where-Object role -eq tool)[-1].content)
}

$stateParentPath = Join-Path $codeModeRoot 'state-parent.json'
$null = Invoke-CodeModeStateContextFixture 'Save-AgentState value ("state-fixture-" + "not-forwarded"); Save-AgentState null $null' @{ SaveContextPath = $stateParentPath }
$stateParent = Read-CodeModeStateContextFixture $stateParentPath
Assert-Harness ($stateParent.codeModeState.version -eq 1 -and $stateParent.codeModeState.values.value -ceq '"state-fixture-not-forwarded"' -and $stateParent.codeModeState.values['null'] -ceq 'null') 'An atomic raw context export includes committed state'
$stateParentRequests = ConvertTo-Json -Depth 100 -Compress -InputObject @(Get-HarnessRequests)
Assert-Harness ($stateParentRequests -notlike '*state-fixture-not-forwarded*' -and $stateParentRequests -like '*Save-AgentState -Key*') 'The model sees available helpers but not the committed state automatically'

$stateBranch = Invoke-CodeModeStateContextFixture 'Write-AgentResult (Get-AgentState value); Save-AgentState value fork; $null = Remove-AgentState null' @{
    ContextPath = $stateParentPath; SaveContextPath = 'state-child.json'; ContextMode = 'Pruned'
}
$stateChild = Read-CodeModeStateContextFixture 'state-child.json'
$stateBranchResult = Get-CodeModeStateContextFixtureResult $stateBranch
Assert-Harness ($stateBranchResult.results[0].value -ceq 'state-fixture-not-forwarded' -and $stateChild.parentSessionId -ceq $stateParent.sessionId -and $stateChild.sessionId -cne $stateParent.sessionId) 'Resume inherits saved state under a new session ID'
Assert-Harness ($stateChild.mode -ceq 'pruned' -and $stateChild.codeModeState.values.value -ceq '"fork"' -and -not $stateChild.codeModeState.values.ContainsKey('null')) 'A branch exports its own committed changes in pruned mode'
$stateSibling = Invoke-CodeModeStateContextFixture 'Write-AgentResult (Get-AgentState value); Write-AgentResult (Get-AgentState null).exists' @{ ContextPath = $stateParentPath }
$stateSiblingResult = Get-CodeModeStateContextFixtureResult $stateSibling
Assert-Harness ($stateSiblingResult.results[0].value -ceq 'state-fixture-not-forwarded' -and $stateSiblingResult.results[1]) 'A sibling resume reads the original snapshot, not branch mutations'
$stateFresh = Invoke-CodeModeStateContextFixture 'Write-AgentResult (Get-AgentState value).exists; Save-AgentState local 2'
Assert-Harness ($null -eq $stateFresh.ContextPath -and -not (Get-CodeModeStateContextFixtureResult $stateFresh).results[0]) 'Separate sessions are isolated and no file is created without exporting'

$stateSummary = '{"goal":"Fixture","constraints":"None recorded","decisions":"None recorded","completed_work":"Finished","verification":"Mocked","unfinished_work":"None recorded","next_steps":"None recorded"}'
$null = Invoke-CodeModeStateContextFixture '$null = 1' @{ ContextPath = $stateParentPath; SaveContextPath = 'state-summary.json'; ContextMode = 'Summary' } $stateSummary
$stateSummaryRequest = @(Get-HarnessRequests)[-1].Body | ConvertTo-Json -Depth 100 -Compress
Assert-Harness ($stateSummaryRequest -notlike '*state-fixture-not-forwarded*' -and (Read-CodeModeStateContextFixture 'state-summary.json').codeModeState.values.value -ceq '"state-fixture-not-forwarded"') 'Summary export preserves state without sending it to the summary model'

Set-HarnessResponses @((New-HarnessResponse 'off'))
$null = Invoke-AgentHarness 'CodeMode off resume' @stateContextOptions -ContextPath $stateParentPath -SaveContextPath 'state-off.json'
$firstOffRequest = @(Get-HarnessRequests)[0].Body
Assert-Harness ($firstOffRequest.messages[0].content -notlike '*Save-AgentState -Key*' -and (Read-CodeModeStateContextFixture 'state-off.json').codeModeState.values.value -ceq '"state-fixture-not-forwarded"') 'CodeMode Off hides helpers and preserves inherited state on re-export'

foreach ($case in 'version', 'invalid-json') {
    $badState = Read-CodeModeStateContextFixture $stateParentPath
    if ($case -eq 'version') { $badState.codeModeState.version = 99 }
    else { $badState.codeModeState.values.value = '{ malformed' }
    [IO.File]::WriteAllText((Join-Path $codeModeRoot 'state-corrupt.json'), (ConvertTo-Json -InputObject $badState -Depth 30), [Text.UTF8Encoding]::new($false))
    Set-HarnessResponses @((New-HarnessResponse 'must not send'))
    Assert-HarnessThrows { Invoke-AgentHarness 'Invalid snapshot' @stateContextOptions -CodeMode On -ContextPath 'state-corrupt.json' } '*codeModeState is invalid or unsupported*'
    Assert-Harness (@(Get-HarnessRequests).Count -eq 0) "Corrupt state ($case) fails before any provider traffic"
}

$stateParentText = [IO.File]::ReadAllText($stateParentPath)
$stateResolver = & $module { ${function:Resolve-AgentHarnessContextPath} }
try {
    & $module {
        param($original)
        $script:StateFixturePathResolver = $original
        function script:Resolve-AgentHarnessContextPath {
            param($Root, $Path)
            $full = & $script:StateFixturePathResolver -Root $Root -Path $Path
            if (Get-ChildItem -LiteralPath $Root -Filter '.context-*.tmp' -File) { throw 'Synthetic pre-replacement failure after temporary write.' }
            $full
        }
    } $stateResolver
    Assert-HarnessThrows {
        Invoke-CodeModeStateContextFixture 'Save-AgentState value replacement' @{ ContextPath = $stateParentPath; SaveContextPath = $stateParentPath }
    } '*Context save failed*previous context file was preserved*'
}
finally {
    & $module {
        param($original)
        ${function:script:Resolve-AgentHarnessContextPath} = $original
        Remove-Variable StateFixturePathResolver -Scope Script
    } $stateResolver
}
Assert-Harness ([IO.File]::ReadAllText($stateParentPath) -ceq $stateParentText -and -not (Get-ChildItem -LiteralPath $codeModeRoot -Filter '.context-*.tmp' -File)) 'A failed context replacement preserves the previous state snapshot and cleans the temporary file'