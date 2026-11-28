function Get-AgentHarnessCodeModeOptions {
    # Invocation limits may tighten these application ceilings; they cannot grant permissions.
    param([object]$Limits)

    $defaults = @{
        MaxScriptChars = 1048576; DefaultTimeoutSeconds = 60; MaxTimeoutSeconds = 300
        MaxBridgeRequests = 100; QueueCapacity = 1; MaxConcurrency = 8
        MaxArgumentChars = 1048576; MaxNestedResultChars = 4194304; MaxResultChars = 4194304
        MaxResults = 1000; MaxDiagnosticRecords = 20; MaxOutputRecords = 200
        MaxProgressRecords = 16; MaxProgressChars = 500; MaxBatchResultChars = 4194304
        MaxDiscoveryPageSize = 50; MaxDiscoveryQueryChars = 256
        MaxStateKeys = 256; MaxStateValueBytes = 65536; MaxStateBytes = 1048576
        MaxTelemetryEvents = 512
    }
    if ($null -ne $Limits) {
        if ($Limits -isnot [Collections.IDictionary]) { throw 'CodeMode Limits must be a JSON object.' }
        foreach ($key in $Limits.Keys) {
            $value = $Limits[$key]
            $minimum = switch -Exact ($key) {
                'MaxNestedResultChars' { 4096 }
                'MaxBatchResultChars' { 262144 }
                default { 1 }
            }
            if ($key -cnotin @($defaults.Keys) -or ($value -isnot [int] -and $value -isnot [long]) -or
                $value -lt $minimum -or $value -gt $defaults[$key]) {
                throw "Invalid CodeMode limit '$key'. Use an integer within the documented range."
            }
            $defaults[$key] = [int]$value
        }
        if ($defaults.DefaultTimeoutSeconds -gt $defaults.MaxTimeoutSeconds) {
            if ($Limits.Contains('DefaultTimeoutSeconds')) { throw 'DefaultTimeoutSeconds cannot exceed MaxTimeoutSeconds.' }
            $defaults.DefaultTimeoutSeconds = $defaults.MaxTimeoutSeconds
        }
    }
    $defaults
}