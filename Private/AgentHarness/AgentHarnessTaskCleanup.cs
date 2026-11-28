using System.IO;
using System.Net.Http;
using System.Threading.Tasks;

namespace SpiAgentHarness
{
    // Observe and dispose late asynchronous IO results without a PowerShell runspace.
    public static class AgentHarnessTaskCleanup
    {
        public static void ReleaseLater(Task task) { _ = ReleaseAsync(task); }

        private static async Task ReleaseAsync(Task task)
        {
            try
            {
                if (task is Task<HttpResponseMessage> response)
                    (await response.ConfigureAwait(false)).Dispose();
                else if (task is Task<Stream> stream)
                    (await stream.ConfigureAwait(false)).Dispose();
                else
                    await task.ConfigureAwait(false);
            }
            catch (System.Exception) { } // The owner already handled cancellation or failure.
        }
    }
}