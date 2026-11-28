function Invoke-DecisionModelPreparedRequest {
    # Shared transport and response validation for the public command and host-approved CodeMode decisions.
    param(
        [psobject]$Request, [psobject]$Connection, [string]$Model, [string]$Provider, [string]$Protocol,
        [int]$TimeoutSec, [int]$MaxRetries, [scriptblock]$Log, [datetime]$DeadlineUtc
    )

    $options = @{ Uri = $Connection.Uri; ApiKey = $Connection.ApiKey; Json = $Request.Json; TimeoutSec = $TimeoutSec; MaxRetries = $MaxRetries; Log = $Log }
    if ($PSBoundParameters.ContainsKey('DeadlineUtc')) { $options.DeadlineUtc = $DeadlineUtc }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try { $response = Invoke-DecisionModelRequest @options }
    finally { $timer.Stop() }
    $normalized = ConvertFrom-DecisionModelProtocolResponse -Response $response -Questions $Request.Questions -Protocol $Protocol
    $result = ConvertFrom-DecisionModelResponse -Response $normalized -Questions $Request.Questions `
        -RequestedModel $Model -Provider $Provider -ElapsedMilliseconds $timer.Elapsed.TotalMilliseconds `
        -AllowMissingProbabilities:($Protocol -ne 'openrouter') -AllowRefusal:($Protocol -ne 'openrouter')
    $result.RawResponse = $response
    $result
}