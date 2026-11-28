function Resolve-AgentHarnessCodeMode {
    param([string]$Mode, [switch]$Explicit, [string]$ConfigPath, [string]$Root,
        [switch]$AllowShell, [switch]$AllowWrite, [switch]$NoBuiltinTools, [ref]$Options)

    $limits = $null
    if ($ConfigPath) {
        try {
            $path = [IO.Path]::GetFullPath($ConfigPath, $Root)
            $config = ConvertFrom-AgentHarnessContextJson -Json (Get-Content -LiteralPath $path -Raw -ErrorAction Stop)
            if ($config -isnot [hashtable] -or @($config.Keys | Where-Object { $_ -cnotin 'Mode', 'Limits' }).Count -or $config.Mode -isnot [string] -or
                $config.Mode -notin @('Off', 'On', 'Only')) { throw 'Invalid CodeMode configuration.' }
            if ($config.ContainsKey('Limits') -and $config.Limits -isnot [hashtable]) { throw 'Invalid CodeMode limits.' }
            $limits = Get-AgentHarnessCodeModeOptions -Limits $config.Limits
        }
        catch { throw 'Invalid CodeModeConfigPath. Provide a readable JSON object with Mode (Off, On or Only) and optional documented Limits.' }
        if (-not $Explicit) { $Mode = $config.Mode }
    }
    if ($null -eq $limits) { $limits = Get-AgentHarnessCodeModeOptions }
    if ($null -ne $Options) { $Options.Value = $limits }
    if ($Mode -eq 'Only' -and (-not $AllowShell -or -not $AllowWrite -or $NoBuiltinTools)) {
        throw 'CodeMode Only requires built-in tools and both shell and write permission. Choose -CodeMode Off or On to keep the current restrictions.'
    }
    if ($AllowShell -and $AllowWrite -and -not $NoBuiltinTools) { return $Mode }
    'Off'
}