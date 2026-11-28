# Isolated CodeMode decision bridge with real protocol adapters and no external HTTP.
& {
    function Invoke-CodeModeDecisionFixture {
        param(
            [string]$Code, [object[]]$Packages = @($questionPackage), [hashtable]$Tools,
            [string]$Mode = 'success', [string]$Reply = 'yolo', [int]$Timeout = 10
        )
        $probe.Requests.Clear()
        $probe.Prompts.Clear()
        $probe.Mode = $Mode; $probe.Reply = $Reply
        $options = $e2e.Clone()
        $options.YOLO = $Reply -ceq 'yolo'
        if ($Packages.Count) { $options.DecisionConfig = $Packages }
        if ($Tools) { $options.Tools = $Tools }
        $call = New-HarnessCall codemode @{ code = $Code; description = 'evaluate synthetic evidence'; timeout_seconds = $Timeout }
        Set-HarnessResponses @((New-HarnessResponse '' @($call)), (New-HarnessResponse 'done'))
        $run = Invoke-AgentHarness 'phase04-chat-only-prompt' @options -CodeMode Only -NoSkills -Instructions 'phase04-chat-only-instructions' -PassThru
        $toolMessage = @($run.Messages | Where-Object { $_.role -ceq 'tool' -and $_.name -ceq 'codemode' })[0]
        [pscustomobject]@{
            Result = ConvertFrom-CodeModeResult $toolMessage.content
            Usage = $run.CodeModeDecisionUsage
            Requests = $probe.Requests.ToArray()
            Prompts = $probe.Prompts.ToArray()
            Chat = @(Get-HarnessRequests)
        }
    }

    $keyName = 'SPI_HARNESS_CODEMODE_DECISION_TEST_KEY'
    $savedKey = [Environment]::GetEnvironmentVariable($keyName)
    $imagePath = Join-Path $codeModeRoot 'phase04-decision.png'
    $probe = @{ KeyName = $keyName; Requests = [Collections.Generic.List[object]]::new(); Prompts = [Collections.Generic.List[object]]::new() }
    $saved = & $module {
        @{
            Confirm = ${function:Confirm-AgentHarnessAction}
            DecisionHttp = ${function:Invoke-DecisionModelCancellableHttp}
            WebRequest = ${function:Invoke-WebRequest}
        }
    }
    try {
        # A loopback listener permits a connection but never sends a response. Do not let host proxy settings
        # route this synthetic request off-machine.
        $inFlight = & $module {
            # Compile the cleanup helper before timing network cancellation. Cold Add-Type can
            # otherwise consume the token before a socket is sent on a busy test host.
            Initialize-AgentHarnessTaskCleanup
            $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
            $source = [Threading.CancellationTokenSource]::new()
            $priorProxy = [Net.Http.HttpClient]::DefaultProxy
            $timer = [Diagnostics.Stopwatch]::new()
            try {
                [Net.Http.HttpClient]::DefaultProxy = [Net.WebProxy]::new()
                $listener.Start()
                $timer.Start()
                $source.CancelAfter(1500)
                $caught = $null
                try {
                    $null = Invoke-DecisionModelRequest -Uri "http://127.0.0.1:$($listener.LocalEndpoint.Port)/decision" `
                        -ApiKey 'synthetic-loopback-test' -Json '{}' -TimeoutSec 8 -MaxRetries 2 -Log {} -CancellationToken $source.Token
                }
                catch { $caught = $_.Exception }
                @{ Sent = $listener.Pending(); Cancelled = $caught -is [OperationCanceledException]; Elapsed = $timer.Elapsed.TotalSeconds }
            }
            finally {
                $source.Dispose()
                $listener.Stop()
                [Net.Http.HttpClient]::DefaultProxy = $priorProxy
            }
        }
        Assert-Harness ($inFlight.Sent -and $inFlight.Cancelled -and $inFlight.Elapsed -lt 5) 'CodeMode decision HTTP cancels an in-flight loopback request before the transport timeout'

        [Environment]::SetEnvironmentVariable($keyName, [guid]::NewGuid().ToString('N'))
        & $module {
            param($p)
            $script:CodeModeDecisionTestProbe = $p
            function script:Confirm-AgentHarnessAction {
                param($Ctx, [string]$Description)
                if ($Ctx.YOLO) { return $true }
                $p = $script:CodeModeDecisionTestProbe
                $p.Prompts.Add(@{ Text = $Description; Requests = $p.Requests.Count })
                if ($Description -like 'run CodeMode*') { return $true }
                switch ($p.Reply) {
                    'allow' { return $true }
                    'guidance' { $Ctx.ApprovalFeedback = 'phase04-guidance: use a local rule instead'; return $false }
                    'expire' { [Threading.Thread]::Sleep(2200); return $true }
                    default { return $false }
                }
            }
            function script:Invoke-WebRequest { throw 'Unexpected uncancellable HTTP request in the CodeMode decision fixture.' }
            function script:Invoke-DecisionModelCancellableHttp {
                param($Uri, $ApiKey, $Json, $TimeoutSec, [Threading.CancellationToken]$CancellationToken)
                $p = $script:CodeModeDecisionTestProbe
                $request = ConvertFrom-Json -InputObject $Json -AsHashtable -NoEnumerate
                $key = [Environment]::GetEnvironmentVariable($p.KeyName)
                $p.Requests.Add(@{
                        Uri = [string]$Uri; Body = $request; Timeout = $TimeoutSec
                        AuthMatches = [bool]($key -and $ApiKey -ceq $key); CanCancel = $CancellationToken.CanBeCanceled
                    })
                switch ($p.Mode) {
                    'http-failure' {
                        $failure = [Exception]::new('phase04-untrusted-upstream-detail')
                        $failure.Data['Status'] = 503
                        throw $failure
                    }
                    'retry-after' {
                        $failure = [Exception]::new('Synthetic rate limit.')
                        $failure.Data['Status'] = 429
                        $failure.Data['RetryAfterSeconds'] = 15
                        throw $failure
                    }
                    'in-flight-deadline' {
                        $p.Requests[$p.Requests.Count - 1].ObservedCancellation = $CancellationToken.WaitHandle.WaitOne(6000)
                        if ($CancellationToken.IsCancellationRequested) { throw [OperationCanceledException]::new($CancellationToken) }
                        throw 'Decision deadline token was not signaled.'
                    }
                    'timeout' { throw [TimeoutException]::new('phase04-untrusted-upstream-detail') }
                }
                $answers = @{
                    route = @{ type = 'choice'; choice = 'keep'; probabilities = @{ keep = 0.8; drop = 0.2 } }
                    related = @{ type = 'noul'; noul = 0.85 }
                    urgency = @{ type = 'score'; score = 1.5; probabilities = @{ '0' = 0.1; '1' = 0.3; '2' = 0.6 } }
                }
                switch -CaseSensitive ([string]$Uri) {
                    'https://phase04.invalid/decisions' {
                        $answers.route.probabilities = @(@{ value = 'keep'; probability = 0.8 }, @{ value = 'drop'; probability = 0.2 })
                        $answers.related = @{ type = 'predicate'; probability = 0.85 }
                        $answers.urgency.probabilities = @(@{ value = 0; probability = 0.1 }, @{ value = 1; probability = 0.3 }, @{ value = 2; probability = 0.6 })
                        $wireAnswers = @(foreach ($question in $request.questions) { $answers[$question.name] })
                    }
                    'https://phase04.invalid/systemone' { $wireAnswers = $answers }
                    'https://phase04.invalid/alpha/decisions' { $wireAnswers = $answers }
                    default { throw 'Unexpected decision endpoint in the fixture.' }
                }
                if ($p.Mode -eq 'invalid-response') { $wireAnswers = @() }
                $response = @{
                    model = 'phase04-served'; usage = @{ input_tokens = 7; output_tokens = 2 }
                    answers = $wireAnswers; raw_detail = 'phase04-untrusted-upstream-detail'
                }
                [pscustomobject]@{ Content = (ConvertTo-Json -InputObject $response -Depth 20 -Compress) }
            }
        } $probe

        $questionPackage = Get-Content -LiteralPath (Join-Path $fixture 'Config/decision.json') -Raw | ConvertFrom-Json -AsHashtable
        $questionPackage.tool.function.name = 'phase04_review'
        $questionPackage.config.profiles.luna.endpoint = 'https://phase04.invalid/decisions'
        $questionPackage.config.profiles.clef.endpoint = 'https://phase04.invalid/systemone'
        $questionPackage.config.profiles['router'] = @{
            provider = 'OpenRouter'; model = 'typesafe/jev-1.14'; protocol = 'openrouter'
            endpoint = 'https://phase04.invalid/alpha/decisions'; input_modalities = @('text')
        }
        foreach ($profile in $questionPackage.config.profiles.Values) { $profile.key_env_var = $keyName }
        $png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII='
        [IO.File]::WriteAllBytes($imagePath, [Convert]::FromBase64String($png))

        $requestCode = @'
$request = @{
    state = @{ evidence = 'phase04-explicit-evidence'; flags = @(); missing = $null }
    questions = [ordered]@{
        route = @{ type = 'choice'; instructions = 'phase04-review-criteria'; criteria = @{ keep = 'Keep'; drop = 'Drop' } }
        related = @{ type = 'noul'; instructions = 'Related?'; criteria = @{ 'true' = 'Related'; 'false' = 'Unrelated' } }
        urgency = @{ type = 'score'; instructions = 'Urgency?'; criteria = @('Low', 'Medium', 'High') }
    }
}
'@
        $addImage = '$request.attachments = @(''phase04-decision.png'')'
        $invoke = 'Invoke-AgentDecision -Name phase04_review -Arguments $request'
        $invokeTool = 'Invoke-AgentTool -Name phase04_review -Arguments $request'
        $decisionCode = "$requestCode`nWrite-AgentResult -InputObject ($invoke)"

        foreach ($route in @(
                @{ Profile = 'luna'; Command = $invoke; Reply = 'allow'; Image = $true },
                @{ Profile = 'clef'; Command = $invokeTool; Reply = 'yolo' },
                @{ Profile = 'router'; Command = $invoke; Reply = 'yolo' })) {
            $questionPackage.config.active_profile = $route.Profile
            $profile = $questionPackage.config.profiles[$route.Profile]
            $code = $requestCode
            if ($route.Image) { $code += "`n$addImage" }
            $code += "`nWrite-AgentResult -InputObject ($($route.Command))"
            $case = Invoke-CodeModeDecisionFixture -Code $code -Reply $route.Reply
            $label = "CodeMode decision ($($profile.protocol))"
            $nested = $case.Result.results[0]
            Assert-Harness ($case.Result.ok -and $case.Result.tool_calls -eq 1 -and $nested.ok -and $null -eq $nested.error -and
                $nested.tool -ceq 'phase04_review' -and $nested.call_id -and -not $nested.truncated) "$label returns one nested envelope and consumes one bridge call"
            $data = $nested.data
            Assert-Harness ($data.Answers.route.choice -ceq 'keep' -and $data.Answers.route.probabilities.keep -eq 0.8 -and
                $data.Answers.related.noul -eq 0.85 -and $data.Answers.urgency.score -eq 1.5) "$label normalizes choice, noul and score answers"
            Assert-Harness ($data.RequestedModel -ceq $profile.model -and $data.Model -ceq 'phase04-served' -and
                $data.Provider -ceq $profile.provider -and $data.Usage.input_tokens -eq 7 -and $data.Usage.output_tokens -eq 2) "$label returns model, provider and usage metadata"
            $dataJson = ConvertTo-Json -InputObject $data -Depth 20 -Compress
            Assert-Harness ($dataJson -notmatch 'RawResponse|phase04-untrusted-upstream-detail') "$label does not return the raw provider response"

            Assert-Harness ($case.Usage -is [array] -and $case.Usage.Count -eq 1) "$label records decision usage exactly once"
            $usage = $case.Usage[0]
            $usageJson = ConvertTo-Json -InputObject $usage -Depth 20 -Compress
            Assert-Harness ($usage.Provider -ceq $profile.provider -and $usage.RequestedModel -ceq $profile.model -and
                $usage.Model -ceq 'phase04-served' -and $usage.Usage.input_tokens -eq 7 -and $usage.Usage.output_tokens -eq 2 -and
                $usageJson -notmatch 'phase04-explicit-evidence|phase04-review-criteria|phase04-decision.png|phase04-untrusted-upstream-detail|"(state|questions|attachments)"\s*:') "$label usage contains metadata, not request or raw response data"

            Assert-Harness ($case.Requests.Count -eq 1 -and $case.Chat.Count -eq 2) "$label makes one decision request and no extra chat turn"
            $sent = $case.Requests[0]
            Assert-Harness ($sent.Uri -ceq $profile.endpoint -and $sent.Body.model -ceq $profile.model -and
                $sent.AuthMatches -and $sent.Timeout -in 1..10 -and $sent.CanCancel) "$label uses the configured endpoint, model, auth and cancellable bounded transport"
            $advertised = ConvertTo-Json -InputObject $case.Chat[0].Body -Depth 30 -Compress
            Assert-Harness ($advertised -cmatch 'Invoke-AgentDecision' -and $case.Chat[0].Body.tools.function.name -notcontains 'phase04_review') "$label advertises the helper without exposing a direct decision tool in Only mode"
            $wireJson = ConvertTo-Json -InputObject $sent.Body -Depth 20 -Compress
            Assert-Harness ($sent.Body.Count -eq 3 -and $wireJson -cmatch 'phase04-review-criteria' -and $wireJson -notmatch 'phase04-chat-only') "$label sends the typed request without chat context"
            if ($route.Image) {
                $nativeInput = $sent.Body.input
                Assert-Harness ($nativeInput -is [array] -and $nativeInput.Count -eq 1 -and $nativeInput[0].role -ceq 'user' -and
                    $nativeInput[0].content.Count -eq 2) 'CodeMode decision sends only explicit evidence and one image to the native adapter'
                $parts = $nativeInput[0].content
                Assert-Harness ($parts[0].type -ceq 'input_text' -and $parts[1].type -ceq 'input_image' -and
                    $parts[1].image_url -ceq "data:image/png;base64,$png") 'CodeMode decision uses the native inline image format'
                $state = ConvertFrom-Json -InputObject $parts[0].text -AsHashtable -NoEnumerate
                $typed = $sent.Body.questions
                Assert-Harness ($typed -is [array] -and $typed.Count -eq 3 -and ($typed | Where-Object name -CEQ 'route').type -ceq 'choice' -and
                    ($typed | Where-Object name -CEQ 'related').type -ceq 'predicate' -and ($typed | Where-Object name -CEQ 'urgency').levels.Count -eq 3) 'CodeMode decision uses the native ordered question schema'
                $approval = $case.Prompts[1].Text
                Assert-Harness ($case.Prompts.Count -eq 2 -and $case.Prompts[0].Text -like 'run CodeMode*' -and $case.Prompts[1].Requests -eq 0 -and
                    $approval -clike '*phase04-explicit-evidence*' -and $approval -clike '*phase04-review-criteria*' -and $approval -clike '*phase04-decision.png*' -and
                    $approval.Contains($profile.endpoint) -and -not $approval.Contains($png)) 'CodeMode decision separately discloses state, questions, attachment and destination before sending'
            }
            else {
                $state = $sent.Body.state
                Assert-Harness ($sent.Body.questions -is [Collections.IDictionary] -and $sent.Body.questions.Count -eq 3 -and
                    $sent.Body.questions.related.type -ceq 'noul') "$label sends named questions through the existing map adapter"
            }
            Assert-Harness ($state.Count -eq 3 -and $state.evidence -ceq 'phase04-explicit-evidence' -and
                $state.flags -is [array] -and $state.flags.Count -eq 0 -and $state.Contains('missing') -and $null -eq $state.missing) "$label preserves explicit state, including empty arrays and null"
        }
        $questionPackage.config.active_profile = 'luna'
        $rejectedCode = $requestCode + "`n" + @'
$override = $request.Clone()
$override.endpoint = 'https://phase04.invalid/generic-chat'
$unsupported = @{ state = 'unused'; questions = @{ route = @{ type = 'completion'; instructions = 'answer'; criteria = @{} } } }
Write-AgentResult -InputObject @(
    (Invoke-AgentDecision -Name phase04_other -Arguments $request),
    (Invoke-AgentDecision -Name PHASE04_REVIEW -Arguments $request),
    (Invoke-AgentDecision -Name phase04_review -Arguments @{ state = 'missing questions' }),
    (Invoke-AgentDecision -Name phase04_review -Arguments $unsupported),
    (Invoke-AgentTool -Name phase04_review -Arguments $override))
'@
        $case = Invoke-CodeModeDecisionFixture -Code $rejectedCode -Reply allow
        $rejected = $case.Result.results[0]
        $codes = @($rejected | ForEach-Object { $_.error.code }) -join ','
        Assert-Harness ($case.Result.ok -and $codes -ceq 'DECISION_UNAVAILABLE,DECISION_UNAVAILABLE,INVALID_ARGUMENT,INVALID_ARGUMENT,INVALID_ARGUMENT' -and
            @($rejected | Where-Object { $_.ok -or $null -ne $_.data }).Count -eq 0) 'CodeMode decision rejects unknown or wrong-case names, malformed requests and endpoint overrides'
        Assert-Harness ($case.Requests.Count -eq 0 -and $case.Prompts.Count -eq 1 -and $case.Usage -is [array] -and $case.Usage.Count -eq 0) 'Rejected decision arguments never prompt for provider approval, send evidence or record usage'

        $probe.Mode = 'retry-after'
        $probe.Requests.Clear()
        $retry = & $module {
            $ErrorActionPreference = 'Continue'
            $source = [Threading.CancellationTokenSource]::new()
            $logState = @{ Text = $null }
            $timer = [Diagnostics.Stopwatch]::StartNew()
            try {
                $caught = $null
                try {
                    $null = Invoke-DecisionModelRequest -Uri 'https://phase04.invalid/decisions' -ApiKey 'synthetic-retry-test' `
                        -Json '{}' -TimeoutSec 5 -MaxRetries 2 -CancellationToken $source.Token -Log {
                            param($message)
                            $logState.Text = $message
                            $source.CancelAfter(250)
                        }
                }
                catch { $caught = $_.Exception }
                @{ Cancelled = $caught -is [OperationCanceledException]; Log = $logState.Text; Elapsed = $timer.Elapsed.TotalSeconds }
            }
            finally { $source.Dispose() }
        }
        Assert-Harness ($retry.Cancelled -and $retry.Log -like 'HTTP 429; retrying decision request in 15s.*' -and
            $retry.Elapsed -lt 5 -and $probe.Requests.Count -eq 1) 'CodeMode decision cancels during Retry-After without a late retry'

        $priorPreference = $ErrorActionPreference
        foreach ($failure in @(
                @{ Mode = 'http-failure'; Code = 'DECISION_FAILED'; Preference = 'Continue' },
                @{ Mode = 'invalid-response'; Code = 'DECISION_FAILED'; Preference = 'Stop' },
                @{ Mode = 'timeout'; Code = 'TIMEOUT'; Preference = 'Stop' })) {
            $ErrorActionPreference = $failure.Preference
            $case = Invoke-CodeModeDecisionFixture -Code $decisionCode -Mode $failure.Mode
            $nested = $case.Result.results[0]
            Assert-Harness ($case.Result.ok -and -not $nested.ok -and $nested.error.code -ceq $failure.Code -and $null -eq $nested.data -and
                $nested.error.message -notlike '*phase04-untrusted-upstream-detail*') "CodeMode normalizes $($failure.Mode) to $($failure.Code) under $($failure.Preference)"
            Assert-Harness ($case.Requests.Count -eq 1 -and $case.Chat.Count -eq 2 -and $case.Usage -is [array] -and $case.Usage.Count -eq 0) "CodeMode $($failure.Mode) records no usage and does not fall back to another endpoint"
        }
        $ErrorActionPreference = $priorPreference

        $policyTools = @{
            phase04_revoke_write = @{
                Description = 'Synthetic CodeMode policy revocation'; Parameters = @{ type = 'object' }
                Script = { param($a, $ctx) $ctx.AllowWrite = $false; 'revoked' }
            }
        }
        $case = Invoke-CodeModeDecisionFixture -Code ('$null = Invoke-AgentTool -Name phase04_revoke_write' + "`n$decisionCode") -Tools $policyTools
        $nested = $case.Result.results[0]
        Assert-Harness ($case.Result.ok -and $case.Result.tool_calls -eq 2 -and -not $nested.ok -and $nested.error.code -ceq 'POLICY_DENIED' -and
            $case.Requests.Count -eq 0 -and $case.Usage.Count -eq 0) 'CodeMode decision honors revoked runtime policy without sending a request'

        $budgetCode = $requestCode + "`n" + @'
for ($i = 0; $i -lt 100; $i++) { $null = Invoke-AgentDecision -Name phase04_other -Arguments $request }
Write-AgentResult -InputObject (Invoke-AgentDecision -Name phase04_review -Arguments $request)
'@
        $case = Invoke-CodeModeDecisionFixture -Code $budgetCode -Timeout 30
        Assert-Harness ($case.Result.ok -and $case.Result.tool_calls -eq 101 -and $case.Result.results[0].error.code -ceq 'BUDGET_EXCEEDED' -and
            $case.Requests.Count -eq 0 -and $case.Usage.Count -eq 0) 'Unavailable decisions count toward the shared CodeMode bridge budget'

        foreach ($command in $invoke, $invokeTool) {
            $case = Invoke-CodeModeDecisionFixture -Code "$requestCode`nWrite-AgentResult -InputObject ($command)" -Reply deny
            $nested = $case.Result.results[0]
            $helper = ($command -split ' ')[0]
            Assert-Harness ($case.Result.ok -and -not $nested.ok -and $nested.error.code -ceq 'APPROVAL_DENIED' -and
                $case.Prompts.Count -eq 2 -and $case.Requests.Count -eq 0 -and $case.Usage.Count -eq 0) "$helper cannot reuse outer approval to send decision evidence"
        }

        $case = Invoke-CodeModeDecisionFixture -Code "$requestCode`nWrite-AgentResult -InputObject @(($invoke), ($invokeTool))" -Reply guidance
        $codes = @($case.Result.results[0] | ForEach-Object { $_.error.code }) -join ','
        $feedback = $case.Chat[-1].Body.messages[-1]
        Assert-Harness ($case.Result.ok -and $codes -ceq 'APPROVAL_DENIED,APPROVAL_DENIED' -and $case.Prompts.Count -eq 2 -and
            $case.Requests.Count -eq 0 -and $case.Usage.Count -eq 0 -and $feedback.role -ceq 'user' -and
            $feedback.content -ceq 'phase04-guidance: use a local rule instead') 'Decision approval guidance stops remaining nested decisions and reaches the caller'

        $case = Invoke-CodeModeDecisionFixture -Code $decisionCode -Reply expire -Timeout 2
        $timeoutCode = if ($case.Result.ok) { $case.Result.results[0].error.code } else { $case.Result.error.code }
        Assert-Harness ($case.Prompts.Count -eq 2 -and $timeoutCode -ceq 'TIMEOUT' -and $case.Requests.Count -eq 0 -and
            $case.Usage.Count -eq 0) 'CodeMode does not send a decision approved after the script deadline'

        $case = Invoke-CodeModeDecisionFixture -Code $decisionCode -Mode in-flight-deadline -Timeout 3
        $timeoutCode = if ($case.Result.ok) { $case.Result.results[0].error.code } else { $case.Result.error.code }
        Assert-Harness ($timeoutCode -ceq 'TIMEOUT' -and $case.Requests.Count -eq 1 -and $case.Requests[0].ObservedCancellation -and
            $case.Usage.Count -eq 0) 'CodeMode signals the decision transport at its deadline and does not deliver a late result or retry'

        $screenPackage = Get-Content -LiteralPath (Join-Path $fixture 'Config/decide_screen_target.json') -Raw | ConvertFrom-Json -AsHashtable
        foreach ($profile in $screenPackage.config.profiles.Values) {
            $profile.key_env_var = $keyName
            $profile.endpoint = 'https://phase04.invalid/screen'
        }
        $shadowed = @{ phase04_review = @{
                Disabled = $true; Description = 'Disabled synthetic override'; Parameters = @{ type = 'object' }
                Script = { throw 'The disabled test tool must not run.' }
            } }
        $presenceCode = 'Write-AgentResult -InputObject ([bool](Get-Command -Name Invoke-AgentDecision -CommandType Function -ErrorAction SilentlyContinue))'
        foreach ($availability in @(
                @{ Label = 'no package'; Packages = @() },
                @{ Label = 'screen-only package'; Packages = @($screenPackage) },
                @{ Label = 'disabled tool'; Packages = @($questionPackage); Tools = $shadowed },
                @{ Label = 'missing key'; Packages = @($questionPackage) })) {
            if ($availability.Label -ceq 'missing key') { [Environment]::SetEnvironmentVariable($keyName, $null) }
            $case = Invoke-CodeModeDecisionFixture -Code $presenceCode -Packages $availability.Packages -Tools $availability.Tools
            $initialChat = ConvertTo-Json -InputObject $case.Chat[0].Body -Depth 30 -Compress
            Assert-Harness ($case.Result.ok -and $case.Result.results[0] -is [bool] -and -not $case.Result.results[0] -and
                $initialChat -notmatch 'Invoke-AgentDecision' -and $case.Requests.Count -eq 0 -and $case.Usage.Count -eq 0) "CodeMode does not install or advertise the decision helper with $($availability.Label)"
        }
    }
    finally {
        & $module {
            param($prior)
            ${function:script:Confirm-AgentHarnessAction} = $prior.Confirm
            ${function:script:Invoke-DecisionModelCancellableHttp} = $prior.DecisionHttp
            if ($prior.WebRequest) { ${function:script:Invoke-WebRequest} = $prior.WebRequest }
            else { Remove-Item -LiteralPath Function:Invoke-WebRequest -ErrorAction SilentlyContinue }
            Remove-Variable -Name CodeModeDecisionTestProbe -Scope Script -ErrorAction SilentlyContinue
        } $saved
        [Environment]::SetEnvironmentVariable($keyName, $savedKey)
        Remove-Item -LiteralPath $imagePath -Force -ErrorAction SilentlyContinue
    }
}