using System;
using System.Management.Automation;
using System.Threading;
using System.Threading.Tasks;

namespace SpiAgentHarness
{
    // PowerShell callbacks cannot safely run on arbitrary threads. Only observe and dispose
    // engine-owned resources here, after a non-cooperative pipeline eventually exits.
    public static class CodeModeCleanup
    {
        private static Task WhenComplete(IAsyncResult operation)
        {
            if (operation == null || operation.IsCompleted) return Task.CompletedTask;
            var ready = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            ThreadPool.RegisterWaitForSingleObject(operation.AsyncWaitHandle,
                (state, timedOut) => ready.TrySetResult(true), null, Timeout.Infinite, true);
            return ready.Task;
        }

        private static void Dispose(IDisposable value)
        {
            try { if (value != null) value.Dispose(); } catch { }
        }

        public static void ReleaseLater(PowerShell[] pipelines, IAsyncResult[] invocations,
            IAsyncResult[] stops, IDisposable[] resources)
        {
            _ = ReleaseAsync(pipelines, invocations, stops, resources);
        }

        private static async Task ReleaseAsync(PowerShell[] pipelines, IAsyncResult[] invocations,
            IAsyncResult[] stops, IDisposable[] resources)
        {
            try
            {
                for (int i = 0; i < pipelines.Length; i++)
                {
                    await Task.WhenAll(WhenComplete(invocations[i]), WhenComplete(stops[i])).ConfigureAwait(false);
                    try { if (stops[i] != null) pipelines[i].EndStop(stops[i]); } catch { }
                    try { if (invocations[i] != null) Dispose(pipelines[i].EndInvoke(invocations[i])); } catch { }
                    Dispose(pipelines[i]);
                }
                foreach (var resource in resources) Dispose(resource);
            }
            catch { /* Do not dispose resources still in use or fault an unobserved background task. */ }
        }
    }
}