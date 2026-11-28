function Invoke-DecisionModelRequest {
    param(
        [string]$Uri, [string]$ApiKey, [string]$Json,
        [int]$TimeoutSec, [int]$MaxRetries, [scriptblock]$Log, [datetime]$DeadlineUtc = [datetime]::MaxValue,
        [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
    )

    $bounded = $PSBoundParameters.ContainsKey('DeadlineUtc')
    $cancellable = $PSBoundParameters.ContainsKey('CancellationToken')
    if (-not $cancellable) { $headers = @{ Authorization = "Bearer $ApiKey" } }
    # Newer web cmdlets separate connection and read timeouts. PowerShell 7.0 only has TimeoutSec.
    $hasReadTimeout = $bounded -and -not $cancellable -and (Get-Command Invoke-WebRequest).Parameters.ContainsKey('OperationTimeoutSeconds')
    for ($attempt = 0; $attempt -le $MaxRetries; $attempt++) {
        if ($CancellationToken.IsCancellationRequested) { throw [OperationCanceledException]::new($CancellationToken) }
        $requestTimeout = $TimeoutSec
        if ($bounded) {
            $seconds = [Math]::Floor(($DeadlineUtc - [datetime]::UtcNow).TotalSeconds)
            if ($seconds -lt 1) { throw [TimeoutException]::new('Not enough time remains for a decision request.') }
            $requestTimeout = [int][Math]::Min($TimeoutSec, $seconds)
        }
        $timeouts = @{ TimeoutSec = $requestTimeout }
        if ($hasReadTimeout) { $timeouts.OperationTimeoutSeconds = $requestTimeout }
        try {
            if ($cancellable) {
                $http = Invoke-DecisionModelCancellableHttp -Uri $Uri -ApiKey $ApiKey -Json $Json `
                    -TimeoutSec $requestTimeout -CancellationToken $CancellationToken
                $CancellationToken.ThrowIfCancellationRequested()
            }
            else {
                $http = Invoke-WebRequest -Method Post -Uri $Uri -Headers $headers -Body $Json `
                    -ContentType 'application/json; charset=utf-8' @timeouts -ErrorAction Stop
            }
            # Hashtable parsing preserves case-sensitive JSON keys, unlike PSCustomObject parsing.
            # Reject array roots before conversion can unwrap a one-item array into an object.
            if (-not ([string]$http.Content).TrimStart().StartsWith('{', [StringComparison]::Ordinal)) {
                throw 'Decisions endpoint returned a non-object JSON response.'
            }
            $response = ConvertFrom-Json -InputObject $http.Content -AsHashtable -ErrorAction Stop
            if ($response.Contains('error') -and $response.error) {
                $status = 0
                [void][int]::TryParse([string]$response.error.code, [ref]$status)
                $embeddedError = [Exception]::new('Decisions API returned an error object.')
                $embeddedError.Data['Status'] = $status
                throw $embeddedError
            }
            return $response
        }
        catch {
            if ($CancellationToken.IsCancellationRequested) { throw [OperationCanceledException]::new($CancellationToken) }
            if ($bounded -or $cancellable) {
                for ($cause = $_.Exception; $null -ne $cause; $cause = $cause.InnerException) {
                    if ($cause -is [Management.Automation.PipelineStoppedException]) { throw }
                    if ($cause -is [TimeoutException] -or $cause -is [OperationCanceledException] -or
                        ($cause -is [Net.WebException] -and $cause.Status -eq [Net.WebExceptionStatus]::Timeout)) {
                        throw [TimeoutException]::new('The decision request timed out.')
                    }
                }
            }
            $status = 0
            $retryAfter = $null
            if ($_.Exception.Data.Contains('Status')) {
                $status = [int]$_.Exception.Data['Status']
                $retryAfter = $_.Exception.Data['RetryAfterSeconds']
            }
            elseif ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) {
                $status = [int]$_.Exception.Response.StatusCode
                try {
                    $retry = $_.Exception.Response.Headers.RetryAfter
                    if ($retry.Delta) { $retryAfter = $retry.Delta.TotalSeconds }
                    elseif ($retry.Date) { $retryAfter = ($retry.Date - [DateTimeOffset]::UtcNow).TotalSeconds }
                }
                catch { $retryAfter = $null }
            }
            if (($status -eq 429 -or ($status -ge 500 -and $status -le 599)) -and $attempt -lt $MaxRetries) {
                $delay = if ($null -ne $retryAfter) { [int][Math]::Ceiling([Math]::Clamp($retryAfter, 0, 30)) }
                else { [int][Math]::Min([Math]::Pow(2, $attempt + 1), 30) }
                if (-not $bounded -or ($DeadlineUtc - [datetime]::UtcNow).TotalSeconds -ge ($delay + 1)) {
                    & $Log "HTTP $status; retrying decision request in ${delay}s." 'Yellow'
                    if ($cancellable) {
                        $timer = [Diagnostics.Stopwatch]::StartNew()
                        while ($timer.Elapsed.TotalSeconds -lt $delay) {
                            $waitMs = [int][Math]::Clamp($delay * 1000 - $timer.ElapsedMilliseconds, 1, 50)
                            if ($CancellationToken.WaitHandle.WaitOne($waitMs)) { throw [OperationCanceledException]::new($CancellationToken) }
                        }
                    }
                    else { Start-Sleep -Seconds $delay }
                    continue
                }
            }
            # Upstream exceptions/bodies can echo credentials or state. Do not include them.
            $reason = switch ($status) {
                400 { 'Invalid request or unsupported question schema.' }
                401 { 'Authentication failed; check the configured API key.' }
                402 { 'Insufficient provider credits.' }
                403 { 'Access denied by the provider.' }
                404 { 'Model or Decisions endpoint not found.' }
                413 { 'Decision request is too large.' }
                429 { 'Rate limit exceeded.' }
                0 { 'Connection failed, timed out, or returned an invalid API response.' }
                default { 'The provider could not complete the decision request.' }
            }
            $failure = [Exception]::new("Decisions request failed (HTTP $status). $reason")
            $failure.Data['Status'] = $status
            throw $failure
        }
    }
}