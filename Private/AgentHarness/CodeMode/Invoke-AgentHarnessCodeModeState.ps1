function New-AgentHarnessCodeModeStateStore {
    # One store per harness context; never made available to the worker runspace.
    [hashtable]::Synchronized(@{ Revision = 0L; Values = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal) })
}

function New-AgentHarnessCodeModeStateTransaction {
    param([hashtable]$Store)

    [Threading.Monitor]::Enter($Store.SyncRoot)
    try {
        $copy = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
        foreach ($entry in $Store.Values.GetEnumerator()) { $copy.Add($entry.Key, $entry.Value) }
        @{ BaseRevision = $Store.Revision; Values = $copy; Dirty = $false }
    }
    finally { [Threading.Monitor]::Exit($Store.SyncRoot) }
}

function Test-AgentHarnessCodeModeStateKey {
    param([object]$Key)
    $Key -is [string] -and $Key -cmatch '\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\z'
}

function Get-AgentHarnessCodeModeStateBytes {
    param([Collections.IDictionary]$Values)

    $utf8 = [Text.Encoding]::UTF8
    $total = 0
    foreach ($entry in $Values.GetEnumerator()) { $total += $utf8.GetByteCount($entry.Key) + $utf8.GetByteCount($entry.Value) }
    $total
}

function ConvertTo-AgentHarnessCodeModeValidatedStateJson {
    param([object]$Json)

    if ($Json -isnot [string]) { throw 'STATE_INVALID_VALUE: The value must be JSON-compatible.' }
    if ([Text.Encoding]::UTF8.GetByteCount($Json) -gt 65536) { throw 'STATE_QUOTA_EXCEEDED: A state value cannot exceed 65536 UTF-8 JSON bytes.' }
    try { $value = ConvertFrom-AgentHarnessContextJson -Json $Json }
    catch { throw 'STATE_INVALID_VALUE: Use valid JSON within depth 32 without duplicate property names.' }
    ConvertTo-AgentHarnessCodeModeStateJson -Value $value
}

function Invoke-AgentHarnessCodeModeStateRequest {
    # A state request changes this execution's private copy, never the committed store.
    param([Collections.IDictionary]$Envelope, [string]$ArgumentsJson, [hashtable]$Transaction, [hashtable]$Options)

    if (-not $Options) { $Options = Get-AgentHarnessCodeModeOptions }
    $fail = {
        param($code, $message)
        $Envelope.error = [ordered]@{ code = $code; message = $message; retryable = $false }
        $Envelope
    }
    if ($null -eq $Transaction) { return & $fail 'STATE_UNAVAILABLE' 'CodeMode state is not enabled in this invocation.' }
    try { $request = ConvertFrom-Json -InputObject $ArgumentsJson -AsHashtable -NoEnumerate -ErrorAction Stop } catch { $request = $null }
    if ($request -isnot [hashtable] -or $request.action -isnot [string] -or $request.action -cnotin @('get', 'save', 'remove')) {
        return & $fail 'INVALID_ARGUMENT' 'Invalid state operation.'
    }
    if (-not (Test-AgentHarnessCodeModeStateKey $request.key)) {
        return & $fail 'STATE_INVALID_KEY' 'State keys must be 1-128 characters: letters, digits, _ . : - (starting with a letter or digit).'
    }
    $values = $Transaction.Values
    $key = [string]$request.key
    $exists = $values.Contains($key)
    switch ($request.action) {
        'get' { $Envelope.data = @{ exists = $exists; value_json = $values[$key] } }
        'remove' {
            if ($exists) { $values.Remove($key); $Transaction.Dirty = $true }
            $Envelope.data = @{ removed = $exists }
        }
        'save' {
            try { $json = ConvertTo-AgentHarnessCodeModeValidatedStateJson -Json $request.value_json }
            catch {
                if ($_.Exception.Message -match '^(STATE_QUOTA_EXCEEDED|STATE_INVALID_VALUE): (.*)$') { return & $fail $Matches[1] $Matches[2] }
                return & $fail 'STATE_INVALID_VALUE' 'The value could not be validated.'
            }
            if ([Text.Encoding]::UTF8.GetByteCount($json) -gt $Options.MaxStateValueBytes) { return & $fail 'STATE_QUOTA_EXCEEDED' 'The value exceeds the configured state byte quota.' }
            if (-not $exists -and $values.psbase.Count -ge $Options.MaxStateKeys) { return & $fail 'STATE_QUOTA_EXCEEDED' "State cannot exceed $($Options.MaxStateKeys) keys." }
            $prior = $values[$key]
            $values[$key] = $json
            if ((Get-AgentHarnessCodeModeStateBytes -Values $values) -gt $Options.MaxStateBytes) {
                if ($exists) { $values[$key] = $prior } else { $values.Remove($key) }
                return & $fail 'STATE_QUOTA_EXCEEDED' 'Total state exceeds the configured UTF-8 byte quota (keys plus values).'
            }
            $Transaction.Dirty = $true
        }
    }
    $Envelope.ok = $true
    $Envelope
}

function Complete-AgentHarnessCodeModeStateCommit {
    # Revision check and swap form one operation even if a store is shared by concurrent callers.
    param([hashtable]$Store, [hashtable]$Transaction)

    if (-not $Transaction.Dirty) { return }
    [Threading.Monitor]::Enter($Store.SyncRoot)
    try {
        if ($Store.Revision -ne $Transaction.BaseRevision) {
            return [ordered]@{ code = 'STATE_CONFLICT'; message = 'Session state changed during execution. Staged changes were discarded; reread state before retrying.'; retryable = $true }
        }
        $Store.Values = $Transaction.Values
        $Store.Revision++
    }
    finally { [Threading.Monitor]::Exit($Store.SyncRoot) }
}

function ConvertTo-AgentHarnessCodeModeStateSnapshot {
    param([hashtable]$Store)

    # The committed dictionary is never mutated; a later commit replaces it.
    $values = $Store.Values
    $names = [string[]]@($values.psbase.Keys)
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $saved = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    foreach ($name in $names) { $saved.Add($name, $values[$name]) }
    [ordered]@{ version = 1; values = $saved }
}

function ConvertFrom-AgentHarnessCodeModeStateSnapshot {
    param([object]$Snapshot)

    $message = 'Context codeModeState is invalid or unsupported. No state was loaded. Repair the snapshot or remove codeModeState from a copy to discard the state explicitly.'
    if ($Snapshot -isnot [Collections.IDictionary] -or $Snapshot.psbase.Count -ne 2 -or
        $Snapshot.version -isnot [long] -or $Snapshot.version -ne 1 -or $Snapshot.values -isnot [Collections.IDictionary] -or
        $Snapshot.values.psbase.Count -gt 256) { throw $message }
    $store = New-AgentHarnessCodeModeStateStore
    foreach ($entry in $Snapshot.values.GetEnumerator()) {
        if (-not (Test-AgentHarnessCodeModeStateKey $entry.Key)) { throw $message }
        try { $store.Values.Add($entry.Key, (ConvertTo-AgentHarnessCodeModeValidatedStateJson -Json $entry.Value)) }
        catch { throw $message }
    }
    if ((Get-AgentHarnessCodeModeStateBytes -Values $store.Values) -gt 1MB) { throw $message }
    $store
}