function Resolve-AgentHarnessCodeMode {
    param([string]$Mode, [switch]$Explicit, [string]$ConfigPath, [string]$Root,
        [switch]$AllowShell, [switch]$AllowWrite, [switch]$NoBuiltinTools)

    if ($ConfigPath) {
        try {
            $path = [IO.Path]::GetFullPath($ConfigPath, $Root)
            $config = ConvertFrom-AgentHarnessContextJson -Json (Get-Content -LiteralPath $path -Raw -ErrorAction Stop)
            if ($config -isnot [hashtable] -or $config.Count -ne 1 -or $config.Mode -isnot [string] -or
                $config.Mode -notin @('Off', 'On', 'Only')) { throw 'Invalid CodeMode configuration.' }
        }
        catch { throw 'Invalid CodeModeConfigPath. Provide a readable JSON object with exactly one Mode property: Off, On or Only.' }
        if (-not $Explicit) { $Mode = $config.Mode }
    }
    if ($Mode -eq 'Only' -and (-not $AllowShell -or -not $AllowWrite -or $NoBuiltinTools)) {
        throw 'CodeMode Only requires built-in tools and both shell and write permission. Choose -CodeMode Off or On to keep the current restrictions.'
    }
    if ($AllowShell -and $AllowWrite -and -not $NoBuiltinTools) { return $Mode }
    'Off'
}