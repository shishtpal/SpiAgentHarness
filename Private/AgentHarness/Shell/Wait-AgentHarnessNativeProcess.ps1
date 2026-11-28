function Wait-AgentHarnessNativeProcess {
    param($Process, [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None, [int]$PollMs = 100)

    do {
        if ($CancellationToken.IsCancellationRequested) { throw [OperationCanceledException]::new('The owned process was cancelled.', $CancellationToken) }
    } until ($Process.Wait($PollMs))
    if ($CancellationToken.IsCancellationRequested) { throw [OperationCanceledException]::new('The owned process was cancelled.', $CancellationToken) }
}