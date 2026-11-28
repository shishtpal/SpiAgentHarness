function Get-AgentHarnessCodeModeDiscovery {
    param([hashtable]$Arguments, [Collections.IDictionary]$ToolTable)

    $name = [string]$Arguments.name
    $limit = [int]$Arguments.limit
    $offset = [int]$Arguments.offset
    $terms = @([regex]::Matches(([string]$Arguments.query).ToLowerInvariant(), '[\p{L}\p{Nd}]+') |
        ForEach-Object Value | Select-Object -Unique)
    $ranked = [Collections.Generic.List[string]]::new()
    $descriptors = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($key in $ToolTable.Keys) {
        if ($key -eq 'codemode' -or ($name -and $key -cne $name)) { continue }
        $tool = $ToolTable[$key]
        if ($tool.CodeModeTool -or -not (Test-AgentHarnessCodeModeMetadata -Name $key -Tool $tool)) { continue }
        $description = ([string]$tool.Description -replace '\s+', ' ').Trim()
        $source = if ($tool.McpBinding) { 'mcp' } elseif ($tool.CodeModeSource -eq 'builtin') { 'builtin' } else { 'custom' }
        $item = [ordered]@{ name = $key; summary = Limit-AgentHarnessText -Text $description -Max 240; source = $source }
        if ($name) {
            $item.parameters = $tool.Parameters ?? @{ type = 'object'; properties = @{} }
            return $item
        }
        $score = 0
        $normalizedName = $key.ToLowerInvariant()
        $normalizedDescription = $description.ToLowerInvariant()
        $tags = ($tool.Tags -join ' ').ToLowerInvariant()
        foreach ($term in $terms) {
            if ($normalizedName.Contains($term)) { $score += 8 }
            if ($tags.Contains($term)) { $score += 4 }
            if ($normalizedDescription.Contains($term)) { $score += 2 }
        }
        if ($terms.Count -and -not $score) { continue }
        # Inverse, fixed-width score then ordinal registered name. No culture-dependent tie breaks.
        $ranked.Add(('{0:D5}:{1}' -f (99999 - $score), $key))
        $descriptors.Add($key, $item)
    }
    if ($name) { return $null }
    $ranked.Sort([StringComparer]::Ordinal)
    $page = [Collections.Generic.List[object]]::new()
    $end = [Math]::Min([long]$offset + $limit, $ranked.Count)
    for ($i = $offset; $i -lt $end; $i++) { $page.Add($descriptors[$ranked[$i].Substring(6)]) }
    $next = if ($end -lt $ranked.Count) { $end } else { $null }
    [ordered]@{ tools = $page.ToArray(); next_offset = $next; total = $ranked.Count }
}