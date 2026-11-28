using System;
using System.Management.Automation;
using System.Threading;

namespace SpiAgentHarness
{
    // DataAdded runs on engine threads: never invoke a PowerShell callback here.
    public sealed class CodeModeRetention<T> : IDisposable
    {
        private readonly PSDataCollection<T> stream;
        private readonly int limit;
        private long omitted;
        public long Omitted { get { return Interlocked.Read(ref omitted); } }
        public CodeModeRetention(PSDataCollection<T> stream, int limit)
        {
            this.stream = stream;
            this.limit = limit;
            stream.DataAdded += OnAdded;
        }
        private void OnAdded(object sender, DataAddedEventArgs args)
        {
            lock (stream)
            {
                while (stream.Count > limit)
                {
                    stream.RemoveAt(stream.Count - 1);
                    Interlocked.Increment(ref omitted);
                }
            }
        }
        public void Dispose() { stream.DataAdded -= OnAdded; }
    }
}