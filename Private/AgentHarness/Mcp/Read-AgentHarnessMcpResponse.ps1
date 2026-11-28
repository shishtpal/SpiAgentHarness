function Read-AgentHarnessMcpResponse {
    param(
        $Reader, [hashtable]$Connection, [object]$Id,
        [Diagnostics.Stopwatch]$Timer, [switch]$Sse, [hashtable]$Execution, [hashtable]$Dispatch,
        [Threading.CancellationToken]$ReadToken = [Threading.CancellationToken]::None
    )

    $size = 0
    $eventData = [Collections.Generic.List[string]]::new()
    while ($true) {
        Assert-AgentHarnessMcpExecution $Execution
        $line = Wait-AgentHarnessMcpTask -Task ($Reader.ReadLineAsync($ReadToken)) -Timer $Timer -TimeoutSec $Connection.TimeoutSec -Execution $Execution
        if ($null -eq $line) { throw 'MCP connection ended before a matching response arrived.' }
        $size += $line.Length
        if ($size -gt $Connection.MaxResponseChars) { throw 'MCP response exceeded MaxResponseChars.' }
        if ($Sse) {
            if ($line.StartsWith('data:')) {
                $eventData.Add($line.Substring(5).TrimStart(' '))
                continue
            }
            if ($line.Length -or -not $eventData.Count) { continue }
            $line = $eventData -join "`n"
            $eventData.Clear()
        }
        elseif ([string]::IsNullOrWhiteSpace($line)) { continue }

        $message = ConvertFrom-Json -InputObject $line -AsHashtable -NoEnumerate -ErrorAction Stop
        if ($message -isnot [hashtable] -or $message.jsonrpc -cne '2.0') { throw 'Invalid MCP JSON-RPC response.' }
        if ($message.ContainsKey('method')) {
            if ($message.ContainsKey('id')) {
                # No sampling, roots, or elicitation capability is advertised. Reject unsolicited requests.
                $reply = @{ jsonrpc = '2.0'; id = $message.id; error = @{ code = -32601; message = 'Client method not supported.' } }
                if ($Connection.Transport -eq 'stdio') {
                    Write-AgentHarnessMcpLine -Connection $Connection -Json ($reply | ConvertTo-Json -Depth 20 -Compress) -Timer $Timer -Execution $Execution -Dispatch $Dispatch
                }
                else {
                    Invoke-AgentHarnessMcpHttp -Connection $Connection -Message $reply -Timer $Timer -Notification -Execution $Execution -Dispatch $Dispatch | Out-Null
                }
            }
            continue
        }
        if (-not ($message.ContainsKey('error') -and $null -eq $message.id) -and
            (-not $message.ContainsKey('id') -or [string]$message.id -cne [string]$Id -or ($message.id -is [string]) -ne ($Id -is [string]))) { continue }
        return $message
    }
}