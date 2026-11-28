function Test-AgentHarnessCodeModeArguments {
    # Validate nested bridge arguments against the registered tool schema. Returns $null or an error message.
    param([string]$Json, [hashtable]$Arguments, [Collections.IDictionary]$Schema)

    if ($null -eq $Schema) { return $null }
    try { $schemaJson = ConvertTo-Json -InputObject $Schema -Depth 100 -Compress -WarningAction Stop -ErrorAction Stop }
    catch { $schemaJson = $null }
    if ($schemaJson) {
        $schemaErrors = $null
        $valid = Test-Json -Json $Json -Schema $schemaJson -ErrorVariable schemaErrors -ErrorAction SilentlyContinue
        $mismatch = @($schemaErrors | Where-Object { $_.FullyQualifiedErrorId -like 'InvalidJsonAgainstSchema*' })
        if ($mismatch.Count) {
            $message = ([string]$mismatch[0].Exception.Message) -replace '^The JSON is not valid with the schema:\s*', ''
            return Limit-AgentHarnessText -Text "Arguments do not match the tool schema: $message" -Max 500
        }
        # Some nested mismatches return $false without an error record.
        if (-not $valid -and -not $schemaErrors) { return 'Arguments do not match the tool schema (nested property types or constraints).' }
        if (-not $schemaErrors) { return $null }
    }

    # The schema could not be compiled (for example unresolved references): apply the basic object rules.
    foreach ($name in @($Schema.required)) {
        if (-not $Arguments.ContainsKey([string]$name)) { return "Arguments do not match the tool schema: missing required property '$name'." }
    }
    if ($Schema.additionalProperties -eq $false -and $Schema.properties -is [Collections.IDictionary]) {
        foreach ($key in $Arguments.Keys) {
            if (-not $Schema.properties.Contains($key)) { return "Arguments do not match the tool schema: unknown property '$key'." }
        }
    }
    $null
}