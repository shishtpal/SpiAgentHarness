function Confirm-AgentHarnessAction {
    param($Ctx, [string]$Description)

    $approved = Confirm-AgentHarnessActionCore -Ctx $Ctx -Description $Description
    if ($Ctx.CodeModeExecution) {
        Write-AgentHarnessCodeModeEvent $Ctx 'approval' @{
            call_id = $Ctx.CodeModeTelemetryNestedId ?? $Ctx.PayloadCallId
            approval = $(if (Get-AgentHarnessCodeModeStopCode -State $Ctx.CodeModeExecution) { 'cancelled' }
                elseif ($approved) { if ($Ctx.YOLO) { 'auto_approved' } else { 'approved' } }
                elseif ($Ctx.ApprovalFeedback) { 'redirected' } else { 'denied' })
        }
    }
    $approved
}

function Confirm-AgentHarnessActionCore {
    param($Ctx, [string]$Description)
    $Ctx.ApprovalFeedback = $null
    $execution = $Ctx.CodeModeExecution
    if ($execution -and (Get-AgentHarnessCodeModeStopCode -State $execution)) { return $false }
    if ($Ctx.YOLO) { return $true }

    Write-AgentHarnessBlock -Title 'Approval required' -Text $Description -Color Yellow
    if (-not $Ctx.NoPromptSound) {
        try { Invoke-Sound }
        catch { } # Audio must not prevent the user from approving or denying an action.
    }

    $prompt = 'Allow? [y/N, or type guidance to skip and redirect the agent]'
    $reply = if ($execution -and $Host.Name -eq 'ConsoleHost' -and (Test-InteractiveConsole)) {
        Read-InteractiveText -Title $prompt -Description 'The CodeMode deadline includes this prompt.' -AllowEmpty `
            -KeyReader { Read-AgentHarnessCodeModeConsoleKey -Execution $execution }
    }
    else {
        if ($execution -and (Get-AgentHarnessCodeModeStopCode -State $execution)) { return $false }
        Read-Host $prompt
    }
    if ($execution -and (Get-AgentHarnessCodeModeStopCode -State $execution)) { return $false }
    $choice = ([string]$reply).Trim()
    Write-AgentHarnessPromptHistory -Context $Ctx -Type 'approval_reply' -Text ([string]$reply)

    if ($choice -match '^(y|yes)$') { return $true }

    if ($choice -and $choice -notmatch '^(n|no)$') {
        $Ctx.ApprovalFeedback = [string]$reply
    }
    return $false
}