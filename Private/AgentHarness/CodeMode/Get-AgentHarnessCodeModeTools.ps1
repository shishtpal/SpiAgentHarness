function Get-AgentHarnessCodeModeTools {
    [ordered]@{
        codemode = @{
            Description = 'Run trusted raw PowerShell 7 in a fresh dedicated runspace (FullLanguage, host privileges, NOT sandboxed). Requires approval unless YOLO. Starts in the working directory without profiles; variables never persist between calls. Return data with Write-AgentResult -InputObject <value> (pipeline input becomes one array) and report host-only progress with Write-AgentProgress <message>. Interactive host prompts fail. Default timeout 60s, clamped to 300s. Returns one JSON envelope: ok, status, error, duration_ms, results, output (incidental pipeline text), errors, warnings, information, truncated.'
            RequiresApproval = $true
            Parameters = @{
                type = 'object'; additionalProperties = $false
                properties = @{
                    code = @{ type = 'string'; minLength = 1; description = 'Raw PowerShell script text.' }
                    description = @{ type = 'string'; minLength = 1; description = 'Short purpose shown in the approval prompt.' }
                    timeout_seconds = @{ type = 'integer'; minimum = 1; description = 'Deadline in seconds; default 60, clamped to 300.' }
                }
                required = @('code', 'description')
            }
            Script = { param($a, $ctx) Invoke-AgentHarnessCodeModeTool -Arguments $a -Context $ctx }
        }
    }
}