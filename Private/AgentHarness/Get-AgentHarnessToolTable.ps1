function Get-AgentHarnessToolTable {
    param(
        [hashtable]$Tools,
        [switch]$NoBuiltinTools,
        [switch]$AllowWrite = $true,
        [switch]$AllowShell = $true,
        [switch]$AllowSubAgents = $true,
        [switch]$AllowSkills = $true,
        [switch]$AllowCodeMode,
        [hashtable]$DecisionState,
        [hashtable]$CodeModeParallelHandlers
    )

    $table = [ordered]@{}
    if (-not $NoBuiltinTools) {
        $builtin = Get-AgentHarnessBuiltinTools -AllowWrite:$AllowWrite -AllowShell:$AllowShell -AllowSubAgents:$AllowSubAgents -AllowSkills:$AllowSkills -AllowCodeMode:$AllowCodeMode
        foreach ($name in $builtin.Keys) {
            if ($AllowCodeMode) { $builtin[$name].CodeModeSource = 'builtin' }
            $table[$name] = $builtin[$name]
        }
        if ($AllowCodeMode -and $null -ne $CodeModeParallelHandlers) {
            # These handlers use only their arguments and an absolute working root, with text output and no host UI.
            foreach ($name in 'get_datetime', 'list_directory', 'read_file') { $CodeModeParallelHandlers[$name] = $builtin[$name].Script }
        }
    }
    if ($DecisionState -and -not $NoBuiltinTools) {
        $decisionTools = Get-AgentHarnessDecisionTools -State $DecisionState
        foreach ($name in $decisionTools.Keys) {
            if ($table.Contains($name)) { throw 'Decision tool name conflicts with a built-in tool.' }
            if ($AllowCodeMode) { $decisionTools[$name].CodeModeSource = 'builtin' }
            $table[$name] = $decisionTools[$name]
        }
    }
    if ($Tools) {
        foreach ($name in $Tools.Keys) {
            $table[$name] = $Tools[$name]
            if ($null -ne $CodeModeParallelHandlers) { $CodeModeParallelHandlers.Remove($name) }
        }
    }
    foreach ($name in $table.Keys) {
        if ($table[$name].Script -isnot [scriptblock]) {
            throw "Tool '$name' must provide a Script scriptblock."
        }
    }
    $table
}