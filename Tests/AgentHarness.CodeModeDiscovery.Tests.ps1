# CodeMode Phase 03: configuration, deferred discovery and bridge policy. Dot-sourced by AgentHarness.CodeMode.Tests.ps1.
function New-CodeModeDiscoveryTable {
    $table = New-CodeModeBridgeTable
    foreach ($name in 'aa_discovery', 'zz_discovery') {
        $table[$name] = @{
            Description = 'Needle summary'
            Tags = @('needle')
            Parameters = @{ type = 'object'; properties = @{ value = @{ type = 'string' } } }
            Script = { param($a, $ctx) 'synthetic discovery tool' }
        }
    }
    $table['discovery_sensitive'] = @{
        Description = 'Sensitive needle tool'; Sensitive = $true
        Parameters = @{ type = 'object'; properties = @{} }
        Script = { param($a, $ctx) 'must not run' }
    }
    $table['discovery_disabled'] = @{
        Description = 'Disabled needle tool'; Disabled = $true
        Parameters = @{ type = 'object'; properties = @{} }
        Script = { param($a, $ctx) 'must not run' }
    }
    $table['discovery_mcp'] = @{
        Description = 'MCP needle tool'; McpBinding = @{ Connection = @{ Closed = $false; Secrets = @() } }
        Parameters = @{ type = 'object'; properties = @{} }
        Script = { param($a, $ctx) 'synthetic MCP' }
    }
    $table['discovery_closed_mcp'] = @{
        Description = 'Closed MCP needle tool'; McpBinding = @{ Connection = @{ Closed = $true; Secrets = @() } }
        Parameters = @{ type = 'object'; properties = @{} }
        Script = { param($a, $ctx) 'must not run' }
    }
    $table
}
function Invoke-CodeModeDiscoveryFixture {
    param([string]$Code, [hashtable]$Table)
    $context = $codeModeContext.Clone()
    $context.CodeModeToolTable = $Table
    $json = ConvertTo-Json -Compress -InputObject @{ code = $Code; description = 'discovery test' }
    $text = & $module {
        param($json, $ctx, $toolTable)
        (Invoke-AgentHarnessToolCall -Call @{ id = 'codemode_discovery'; function = @{ name = 'codemode'; arguments = $json } } `
            -ToolTable $toolTable -Context $ctx -MaxOutputChars 100000).content
    } $json $context $Table
    ConvertFrom-CodeModeResult $text
}

# Search and pagination operate on the live registry; ordering is ordinal for equal scores.
$discoveryTable = New-CodeModeDiscoveryTable
$discovery = Invoke-CodeModeDiscoveryFixture @'
$all = Get-AgentTools -Limit 50
$first = Get-AgentTools -Limit 1
$second = Get-AgentTools -Limit 1 -Offset $first.next_offset
$found = Find-AgentTool -Query 'NeEdLe' -Limit 50
$one = Get-AgentTool -Name 'aa_discovery'
$wrongCase = Get-AgentTool -Name 'AA_discovery'
$allNames = @($all.tools.name)
$foundNames = @($found.tools.name)
$equalRankNames = @($found.tools | Where-Object { $_.name -in @('aa_discovery', 'zz_discovery') } | ForEach-Object name)
Write-AgentResult -InputObject @{
    total = $all.total; count = $all.tools.Count; next_offset = $all.next_offset; all_names = $allNames
    first_name = $first.tools[0].name; first_next = $first.next_offset; second_name = $second.tools[0].name
    found_names = $foundNames; equal_rank_names = $equalRankNames
    mcp_source = ($found.tools | Where-Object name -eq 'discovery_mcp').source
    builtin_source = (Get-AgentTool -Name 'get_datetime').source
    one = $one; wrong_case_is_null = ($null -eq $wrongCase)
}
'@ $discoveryTable
Assert-Harness ($discovery.ok -and $discovery.results.Count -eq 1) "Discovery commands run in a fresh CodeMode runspace ($($discovery.error.message))"
$discoveryValue = $discovery.results[0]
Assert-Harness ($discoveryValue.total -gt 3 -and $discoveryValue.count -eq [Math]::Min(50, $discoveryValue.total) -and $null -eq $discoveryValue.next_offset) 'Get-AgentTools returns a complete paged result envelope'
Assert-Harness ($discoveryValue.first_name -and $discoveryValue.first_next -eq 1 -and $discoveryValue.second_name) 'Get-AgentTools honors limit and offset'
Assert-Harness ($discoveryValue.found_names -contains 'aa_discovery' -and $discoveryValue.found_names -contains 'zz_discovery') 'Find-AgentTool searches names, summaries and tags without case sensitivity'
Assert-Harness (($discoveryValue.equal_rank_names -join ',') -ceq 'aa_discovery,zz_discovery') 'Equal discovery scores use ordinal tool-name ordering'
Assert-Harness ($discoveryValue.one.name -ceq 'aa_discovery' -and $discoveryValue.one.source -ceq 'custom' -and $discoveryValue.one.parameters.properties.value.type -ceq 'string' -and $discoveryValue.wrong_case_is_null) 'Get-AgentTool returns exact-case metadata and full parameters'
Assert-Harness ($discoveryValue.all_names -notcontains 'codemode' -and $discoveryValue.all_names -notcontains 'discovery_sensitive' -and $discoveryValue.all_names -notcontains 'discovery_disabled' -and $discoveryValue.all_names -notcontains 'discovery_closed_mcp') 'Discovery omits CodeMode, Sensitive, Disabled and closed MCP entries'
Assert-Harness ($discoveryValue.mcp_source -ceq 'mcp' -and $discoveryValue.builtin_source -ceq 'builtin') 'Discovery labels MCP and built-in tools accurately'

# Direct bridge guesses cannot bypass metadata filtering; open safe entries remain callable.
$bridgePolicy = Invoke-CodeModeDiscoveryFixture @'
$secret = Invoke-AgentTool -Name discovery_sensitive
$disabled = Invoke-AgentTool -Name discovery_disabled
$closed = Invoke-AgentTool -Name discovery_closed_mcp
$safe = Invoke-AgentTool -Name aa_discovery
Write-AgentResult -InputObject @($secret.ok, $disabled.ok, $closed.ok, $safe.ok, $safe.data, $safe.error.code, $safe.error.message)
'@ $discoveryTable
Assert-Harness ($bridgePolicy.ok -and (@($bridgePolicy.results[0])[0..2] -join ',') -eq 'False,False,False' -and $bridgePolicy.results[0][3] -eq $true -and $bridgePolicy.results[0][4] -eq 'synthetic discovery tool') "Sensitive, disabled and closed MCP tools are blocked from the bridge while safe tools execute ($(@($bridgePolicy.results[0]) -join ','))"

# Registry updates take effect between requests, and credential-bearing schema metadata stays private.
$discoveryTable['metadata_private'] = @{
    Description = 'synthetic metadata fixture'
    McpBinding = @{ Connection = @{ Secrets = @('synthetic"metadata-secret') } }
    Parameters = @{ type = 'object'; description = 'synthetic"metadata-secret' }
    Script = { throw 'private fixture should not run' }
}
$discoveryTable['toggle_discovery'] = @{
    Description = 'synthetic registry update'; Parameters = @{ type = 'object' }
    Script = {
        param($a, $ctx)
        $live = $ctx.CodeModeToolTable
        $live['discovery_mcp'].McpBinding.Connection.Closed = $true
        $live['aa_discovery'].Disabled = $true
        $live['zz_discovery'].Parameters.properties.value.type = 'integer'
        $live['new_discovery'] = @{ Description = 'Live fixture'; Tags = @('uniquetag'); Script = { 'new' } }
        'updated'
    }
}
$changed = Invoke-CodeModeDiscoveryFixture @'
$prior = Get-AgentTool 'discovery_mcp'
$update = Invoke-AgentTool 'toggle_discovery'
$new = Find-AgentTool 'UNIQUETAG' -Limit 1
$page = Get-AgentTools -Offset 2147483647
Write-AgentResult @($prior.source, $update.ok, $new.tools[0].name, ($null -eq $new.tools[0].parameters), $page.tools.Count, ($null -eq $page.next_offset), (Get-AgentTool 'zz_discovery').parameters.properties.value.type, ($null -eq (Get-AgentTool 'discovery_mcp')), (Invoke-AgentTool 'aa_discovery').error.code, ($null -eq (Get-AgentTool 'metadata_private')), (Invoke-AgentTool 'metadata_private').error.code)
'@ $discoveryTable
Assert-Harness ($changed.ok -and ($changed.results[0] -join '|') -ceq 'mcp|True|new_discovery|True|0|True|integer|True|TOOL_NOT_FOUND|True|TOOL_NOT_FOUND') 'Discovery rechecks registry, live connections, schemas and secret metadata on each request'

# Config paths resolve against WorkingDirectory; an explicitly supplied CLI mode wins.
$codeModeConfigPath = Join-Path $codeModeRoot 'codemode-config.json'
[IO.File]::WriteAllText($codeModeConfigPath, '{"Mode":"Only"}')
try {
    $configOptions = $e2e.Clone()
    Set-HarnessResponses @((New-HarnessResponse 'configured only'))
    $null = Invoke-AgentHarness 'config mode' @configOptions -CodeModeConfigPath 'codemode-config.json'
    $configSpecs = @(Get-HarnessRequests)[0].Body.tools
    $configNames = @($configSpecs.function.name)
    $allowedOnlyNames = @($onNames | Where-Object { $_ -in @('codemode', 'ask_user', 'show_interactive_menu', 'stop_powershell', 'stop_agent', 'abort_file_write') })
    Assert-Harness ($configNames -contains 'codemode' -and (@($configNames | Where-Object { $_ -notin @('codemode', 'ask_user', 'show_interactive_menu', 'stop_powershell', 'stop_agent', 'abort_file_write') }).Count -eq 0) -and (@($configNames | Sort-Object -CaseSensitive) -join ',') -ceq (@($allowedOnlyNames | Sort-Object -CaseSensitive) -join ',')) 'CodeModeConfigPath is relative to WorkingDirectory and Only exposes registered exceptions'

    Set-HarnessResponses @((New-HarnessResponse 'CLI On wins'))
    $null = Invoke-AgentHarness 'CLI override on' @configOptions -CodeMode On -CodeModeConfigPath 'codemode-config.json'
    $onSpecs = @(Get-HarnessRequests)[0].Body.tools
    Assert-Harness ($onSpecs.function.name -contains 'list_directory') 'Explicit CLI On overrides valid Only configuration'

    Set-HarnessResponses @((New-HarnessResponse 'CLI Off wins'))
    $null = Invoke-AgentHarness 'CLI override off' @configOptions -CodeMode Off -CodeModeConfigPath 'codemode-config.json'
    $offSpecs = @(Get-HarnessRequests)[0].Body.tools
    Assert-Harness ($offSpecs.function.name -notcontains 'codemode') 'Explicit CLI Off overrides valid Only configuration'
    $ordinaryOff = @($offSpecs.function.name | Sort-Object -CaseSensitive) -join ','
    $ordinaryOn = @($onSpecs.function.name | Where-Object { $_ -ne 'codemode' } | Sort-Object -CaseSensitive) -join ','
    Assert-Harness ($ordinaryOff -ceq $ordinaryOn -and $onSpecs.function.name -contains 'codemode') 'On adds CodeMode without changing the ordinary provider-facing tool names'
    $exceptionSchemas = @(@($offSpecs, $onSpecs, $configSpecs) | ForEach-Object {
            ConvertTo-Json -InputObject ($_ | Where-Object { $_.function.name -eq 'ask_user' }).function.parameters -Depth 30 -Compress
        })
    Assert-Harness ($exceptionSchemas.Count -eq 3 -and $exceptionSchemas[0] -ceq $exceptionSchemas[1] -and $exceptionSchemas[1] -ceq $exceptionSchemas[2]) 'Off, On and Only send an unchanged interaction schema'
    Set-HarnessResponses @((New-HarnessResponse 'no sub-agents'))
    $null = Invoke-AgentHarness 'Disable one exception' @configOptions -CodeMode Only -NoSubAgents
    Assert-Harness (@(Get-HarnessRequests)[0].Body.tools.function.name -notcontains 'stop_agent') 'Only does not re-enable a disabled control exception'

    foreach ($restriction in @(
            @{ Name = 'NoShellTool'; Arguments = @{ NoShellTool = $true } },
            @{ Name = 'AllowShell false'; Arguments = @{ AllowShell = $false } },
            @{ Name = 'AllowWrite false'; Arguments = @{ AllowWrite = $false } },
            @{ Name = 'NoBuiltinTools'; Arguments = @{ NoBuiltinTools = $true } })) {
        Assert-HarnessThrows { $onlyRestriction = $restriction.Arguments; Invoke-AgentHarness 'invalid Only policy' @configOptions -CodeMode Only @onlyRestriction } '*CodeMode Only*'
    }
    Assert-HarnessThrows { Invoke-AgentHarness 'invalid mode' @configOptions -CodeMode Invalid } '*CodeMode*'
    [IO.File]::WriteAllText($codeModeConfigPath, '{"Mode":"Only", "Other": true}')
    Assert-HarnessThrows { Invoke-AgentHarness 'invalid config' @configOptions -CodeMode Off -CodeModeConfigPath 'codemode-config.json' } '*CodeModeConfigPath*'
}
finally { Remove-Item -LiteralPath $codeModeConfigPath -Force -ErrorAction SilentlyContinue }

# Real fixture MCP registration; direct guesses are denied but discovery and bridge calls work.
$code = @'
$m = (Find-AgentTool 'fixture echo').tools | Where-Object name -eq 'mcp_fixture_echo'
$c = Get-AgentTool 'custom_lookup'
$echo = Invoke-AgentTool $m.name @{ value = 'phase03' }
$customResult = Invoke-AgentTool $c.name @{ value = 7 }
$excluded = Invoke-AgentTool 'mcp_fixture_fail'
Write-AgentResult @($m.source, $c.parameters.properties.value.type, $echo.data.arguments.value, $customResult.data, $excluded.error.code, ($null -eq (Get-AgentTool 'mcp_fixture_fail')))
'@
$onlyCall = New-HarnessCall codemode @{ code = $code; description = 'Only discovery and bridge' }
$customFixture = @{ custom_lookup = @{
    Description = 'Synthetic schema marker'; Parameters = @{ type = 'object'; properties = @{ value = @{ type = 'integer' } } }
    Script = { param($a, $ctx) "custom:$($a.value)" }
} }
$onlyMcp = $bridgeMcp.Clone()
$onlyMcp.AllowedTools = @('echo')
$onlyMcpLog = Join-Path $codeModeRoot 'phase03-mcp.jsonl'
$onlyMcp.Arguments = $bridgeMcp.Arguments[0..4] + @('-LogPath', $onlyMcpLog, '-ReadyPath', ($onlyMcpLog + '.ready'))
$directCall = New-HarnessCall custom_lookup @{ value = 42 } 'direct_guess'
Set-HarnessResponses @((New-HarnessResponse '' @($directCall, $onlyCall)), (New-HarnessResponse 'Only done'))
$onlyResult = Invoke-AgentHarness 'Only bridge policy' @e2e -CodeMode Only -Tools $customFixture -McpServers @{ fixture = $onlyMcp } -PassThru
$onlyRequests = @(Get-HarnessRequests)
$onlyResults = @($onlyRequests[1].Body.messages | Where-Object role -eq 'tool')
$nested = ConvertFrom-CodeModeResult $onlyResults[1].content
Assert-Harness ($onlyResults[0].content -like 'ERROR: unknown tool*' -and $nested.ok -and ($nested.results[0] -join '|') -ceq 'mcp|integer|phase03|custom:7|TOOL_NOT_FOUND|True') 'Only rejects direct guesses and unauthorized MCP calls, and invokes discovered hidden MCP and custom tools'
$schemaJson = ConvertTo-Json -InputObject $onlyRequests[0].Body.tools -Compress -Depth 30
Assert-Harness ($onlyRequests.Count -eq 2 -and $onlyResults.Count -eq 2 -and $schemaJson -notmatch 'custom_lookup|mcp_fixture_echo|Synthetic schema marker') 'Only sends no deferred full schema and returns one CodeMode tool result'

# Resume regenerates instructions for the selected mode, including after history compaction.
$largeHistory = @(
    @{ role = 'user'; content = 'Previous request' },
    @{ role = 'assistant'; content = $null; tool_calls = @((New-HarnessCall custom_lookup '{}' 'past_call')) },
    @{ role = 'tool'; tool_call_id = 'past_call'; name = 'custom_lookup'; content = ('x' * 30000) },
    @{ role = 'assistant'; content = 'Previous answer' }
)
Set-HarnessResponses @((New-HarnessResponse 'saved'))
$null = Invoke-AgentHarness 'Save the synthetic history' @e2e -History $largeHistory -CodeMode Only -SaveContextPath 'phase03-context.json'
Set-HarnessResponses @((New-HarnessResponse 'resumed'))
$onlyResume = Invoke-AgentHarness 'Resume in Only' @e2e -ContextPath 'phase03-context.json' -CodeMode Only -AutoCompact -AutoCompactBudget 4000 -PassThru
$resumedRequest = @(Get-HarnessRequests)[0].Body
Assert-Harness ($onlyResume.Compactions -gt 0 -and $resumedRequest.messages[0].content -like '*Find-AgentTool*Only mode defers*') 'CodeMode discovery instructions survive context resume and compaction'
Set-HarnessResponses @((New-HarnessResponse 'switched off'))
$offResume = Invoke-AgentHarness 'Resume in Off' @e2e -ContextPath 'phase03-context.json' -PassThru
$offRequest = @(Get-HarnessRequests)[0].Body
Assert-Harness ($offRequest.messages[0].content -notlike '*CodeMode (native PowerShell 7)*' -and $offRequest.tools.function.name -contains 'read_file') 'Resuming without opt-in clears old CodeMode instructions and restores ordinary exposure'
Set-HarnessResponses @((New-HarnessResponse 'On comparison'))
$onComparison = Invoke-AgentHarness 'Compare schemas' @e2e -CodeMode On -PassThru
Assert-Harness ($onlyResult.ToolSchemaTokenEstimate -lt $offResume.ToolSchemaTokenEstimate -and $offResume.ToolSchemaTokenEstimate -lt $onComparison.ToolSchemaTokenEstimate -and $onComparison.PromptTokens -gt 0) 'Schema estimates reflect exposure, separately from reported provider input tokens'