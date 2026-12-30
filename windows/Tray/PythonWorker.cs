using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Net;
using System.Text.Json;

namespace ProLink;

sealed class PythonWorker : IWorker
{
    const int NoReader = 125; // TrayChannel.NO_READER, before adapter setup

    static Process Start(string session, Computer? target)
    {
        string launcher = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "pyw.exe");
        string script = Path.Combine(AppContext.BaseDirectory, "prolink_bridge.py");
        if (!File.Exists(launcher)) throw new FileNotFoundException("Install the Python launcher for Windows (pyw.exe).");
        if (!File.Exists(script)) throw new FileNotFoundException("Missing prolink_bridge.py. Rebuild the tray app.");
        var info = new ProcessStartInfo(launcher)
        {
            WorkingDirectory = AppContext.BaseDirectory,
            UseShellExecute = true, Verb = "runas",
            ArgumentList = { "-3", "-I", script, "rekordbox", "--tray", session }
        };
        if (target != null)
        {
            info.ArgumentList.Add("--from-mac");
            info.ArgumentList.Add(target.Address);
        }
        return Process.Start(info) ?? throw new IOException("Could not start Python.");
    }

    public Task Run(Action<Update> report, CancellationToken stop, Computer? target) =>
        RunWithRequest(id => Start(id, target), report, stop, target);

    internal static async Task RunWithRequest(Func<string, Process> launch, Action<Update> report,
        CancellationToken stop, Computer? target)
    {
        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(stop);
        Task? request = null;
        try
        {
            await RunSession(launch, update =>
            {
                report(update);
                if (target == null || update.Address == null || request != null || lifetime.IsCancellationRequested) return;
                // A Mac already talking to us owns its session independently.
                request = update.Peer != null ? Task.CompletedTask :
                    MacRequest.Run(IPAddress.Parse(update.Address),
                        new IPEndPoint(IPAddress.Parse(target.Address), MacRequest.Port),
                        message => report(new(Invitation: message)), lifetime.Token);
            }, stop);
        }
        finally
        {
            lifetime.Cancel();
            if (request != null) await request;
        }
    }

    internal static async Task RunSession(Func<string, Process> launch, Action<Update> report, CancellationToken stop)
    {
        string session = Guid.NewGuid().ToString("N");
        using var pipe = new NamedPipeServerStream("ProLink-" + session, PipeDirection.In, 1,
            PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        // Cancel can race ShellExecute. Close the endpoint immediately but always
        // collect the launcher, even if the user accepts after clicking Cancel.
        using var registration = stop.Register(pipe.Dispose);
        Process process;
        try { process = await Task.Run(() => launch(session), stop); }
        catch (Win32Exception ex) when (ex.NativeErrorCode == 1223) { throw new OperationCanceledException(); }
        using (process)
        {
            Task exited = process.WaitForExitAsync();
            try
            {
                stop.ThrowIfCancellationRequested();
                var opened = pipe.WaitForConnectionAsync(stop);
                if (await Task.WhenAny(opened, exited) == exited && !opened.IsCompleted)
                    throw new IOException("Python exited before startup. Check py -3 and the Python launcher.");
                await opened;
                using var reader = new StreamReader(pipe);
                while (await reader.ReadLineAsync(stop) is { } line)
                {
                    var update = JsonSerializer.Deserialize<Update>(line) ?? throw new InvalidDataException("Empty bridge report.");
                    report(update);
                }
            }
            catch (Exception ex) when (stop.IsCancellationRequested &&
                ex is IOException or OperationCanceledException or ObjectDisposedException) { }
            finally
            {
                pipe.Dispose();
                await exited;
            }
            if (stop.IsCancellationRequested && process.ExitCode is not (0 or NoReader))
                throw new IOException("The bridge failed during shutdown. Check the ProLink Bridge firewall rule.");
            if (!stop.IsCancellationRequested && process.ExitCode != 0)
                throw new IOException($"Python exited with code {process.ExitCode}. Check Activity.");
        }
    }
}
