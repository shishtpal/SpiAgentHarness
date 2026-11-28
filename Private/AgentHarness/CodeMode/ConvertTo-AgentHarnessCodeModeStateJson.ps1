function ConvertTo-AgentHarnessCodeModeStateJson {
    # Shared by the worker serializer and host validation. Never serialize arbitrary .NET properties.
    param([object]$Value)

    $ErrorActionPreference = 'Stop'
    $options = [Text.Json.JsonWriterOptions]::new()
    $options.Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    $buffer = [IO.MemoryStream]::new()
    $writer = [Text.Json.Utf8JsonWriter]::new($buffer, $options)
    $ancestors = [Collections.Generic.List[object]]::new()
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $write = {
        param([object]$item, [int]$depth)
        if ($null -eq $item) { $writer.WriteNullValue() }
        elseif ($item -is [string]) {
            if ($utf8.GetByteCount($item) -gt 65536) { throw 'STATE_QUOTA_EXCEEDED: A state value cannot exceed 65536 UTF-8 JSON bytes.' }
            $writer.WriteStringValue($item)
        }
        elseif ($item -is [bool]) { $writer.WriteBooleanValue($item) }
        elseif ($item -is [byte] -or $item -is [sbyte] -or $item -is [short] -or $item -is [ushort] -or
            $item -is [int] -or $item -is [uint] -or $item -is [long] -or ($item -is [ulong] -and $item -le [long]::MaxValue)) {
            $writer.WriteNumberValue([long]$item)
        }
        elseif (($item -is [double] -or $item -is [single]) -and [double]::IsFinite($item)) { $writer.WriteNumberValue([double]$item) }
        elseif ($item -is [Collections.IDictionary] -or $item -is [Collections.IList] -or $item -is [pscustomobject]) {
            if ($depth -ge 32) { throw 'STATE_INVALID_VALUE: State containers cannot exceed JSON depth 32.' }
            foreach ($ancestor in $ancestors) {
                if ([object]::ReferenceEquals($ancestor, $item)) { throw 'STATE_INVALID_VALUE: Cyclic state values are not supported.' }
            }
            $ancestors.Add($item)
            try {
                if ($item -is [Collections.IList]) {
                    if ($item -is [array] -and $item.Rank -ne 1) { throw 'STATE_INVALID_VALUE: Use one-dimensional arrays or lists.' }
                    $writer.WriteStartArray()
                    foreach ($value in $item) { & $write $value ($depth + 1) }
                    $writer.WriteEndArray()
                }
                else {
                    $map = [hashtable]::new([StringComparer]::Ordinal)
                    if ($item -is [Collections.IDictionary]) {
                        foreach ($entry in $item.GetEnumerator()) {
                            if ($entry.Key -isnot [string]) { throw 'STATE_INVALID_VALUE: State object properties must have string names.' }
                            $map.Add($entry.Key, $entry.Value)
                        }
                    }
                    else {
                        foreach ($property in $item.PSObject.Properties) {
                            if ($property -isnot [Management.Automation.PSNoteProperty]) { throw 'STATE_INVALID_VALUE: Use plain objects with note properties only.' }
                            $map.Add($property.Name, $property.Value)
                        }
                    }
                    $names = [string[]]@($map.psbase.Keys)
                    [Array]::Sort($names, [StringComparer]::Ordinal)
                    $writer.WriteStartObject()
                    foreach ($name in $names) {
                        if ($utf8.GetByteCount($name) -gt 65536) { throw 'STATE_QUOTA_EXCEEDED: A state value cannot exceed 65536 UTF-8 JSON bytes.' }
                        $writer.WritePropertyName($name)
                        & $write $map[$name] ($depth + 1)
                    }
                    $writer.WriteEndObject()
                }
            }
            finally { $ancestors.RemoveAt($ancestors.Count - 1) }
        }
        else { throw 'STATE_INVALID_VALUE: Use plain JSON data with finite numbers and integers in signed 64-bit range.' }
        if ($writer.BytesCommitted + $writer.BytesPending -gt 65536) { throw 'STATE_QUOTA_EXCEEDED: A state value cannot exceed 65536 UTF-8 JSON bytes.' }
    }
    try {
        & $write $Value 0
        $writer.Flush()
        $utf8.GetString($buffer.ToArray())
    }
    catch {
        if ($_.Exception.Message -match '^STATE_(INVALID_VALUE|QUOTA_EXCEEDED): ') { throw }
        throw 'STATE_INVALID_VALUE: The value must be plain JSON data with valid Unicode.'
    }
    finally { $writer.Dispose(); $buffer.Dispose() }
}