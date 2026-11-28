function Invoke-DecisionModelCancellableHttp {
    param(
        [string]$Uri, [string]$ApiKey, [string]$Json, [int]$TimeoutSec,
        [Threading.CancellationToken]$CancellationToken
    )

    $CancellationToken.ThrowIfCancellationRequested()
    Initialize-AgentHarnessTaskCleanup
    $handler = $client = $request = $response = $send = $null
    $observed = $false
    try {
        $handler = [Net.Http.HttpClientHandler]::new()
        # Approval covers this endpoint, not a server-directed destination.
        $handler.AllowAutoRedirect = $false
        $handler.AutomaticDecompression = [Net.DecompressionMethods]'GZip, Deflate, Brotli'
        $client = [Net.Http.HttpClient]::new($handler, $false)
        $client.Timeout = [timespan]::FromSeconds($TimeoutSec)
        $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, $Uri)
        $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $ApiKey)
        $request.Content = [Net.Http.StringContent]::new($Json, [Text.Encoding]::UTF8, 'application/json')
        $CancellationToken.ThrowIfCancellationRequested()
        # ResponseContentRead buffers the body under the same token and request timeout.
        $send = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseContentRead, $CancellationToken)
        while (-not $send.IsCompleted) {
            $CancellationToken.ThrowIfCancellationRequested()
            # Keep the owner pipeline interruptible (Ctrl+C) independently of the linked token.
            $null = [Threading.Tasks.Task]::WhenAny($send, [Threading.Tasks.Task]::Delay(50)).GetAwaiter().GetResult()
        }
        $observed = $true
        $response = $send.GetAwaiter().GetResult()
        $CancellationToken.ThrowIfCancellationRequested()
        if (-not $response.IsSuccessStatusCode) {
            $failure = [Exception]::new('Decisions endpoint returned an HTTP error.')
            $failure.Data['Status'] = [int]$response.StatusCode
            $retry = $response.Headers.RetryAfter
            if ($retry) {
                if ($null -ne $retry.Delta) { $failure.Data['RetryAfterSeconds'] = $retry.Delta.TotalSeconds }
                elseif ($null -ne $retry.Date) { $failure.Data['RetryAfterSeconds'] = ($retry.Date - [DateTimeOffset]::UtcNow).TotalSeconds }
            }
            throw $failure
        }
        [pscustomobject]@{ Content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
    }
    finally {
        if ($response) { $response.Dispose() }
        if ($request) { $request.Dispose() }
        if ($client) { $client.Dispose() }
        if ($handler) { $handler.Dispose() }
        if ($send -and -not $observed) { [SpiAgentHarness.AgentHarnessTaskCleanup]::ReleaseLater($send) }
    }
}