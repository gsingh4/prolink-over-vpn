using System.Net;
using System.Net.Sockets;

namespace ProLink;

// One invitation per worker, after the UDP listener reports its address.
// The control stream never carries bridge arguments, library data or commands
// other than the fixed request and release of this particular session.
static class MacRequest
{
    internal const int Port = 47801;
    internal const string Requesting = "Asking the decks computer to connect…";
    internal const string Accepted = "The decks computer accepted. Waiting for the decks bridge to respond.";
    internal const string Stopped = "The decks computer stopped. Check its Activity, then reconnect.";
    internal const string Manual = "On the decks computer, allow this computer in General or click Connect.";

    internal static async Task Run(IPAddress local, IPEndPoint remote, Action<string> status,
        CancellationToken stop)
    {
        using var client = new TcpClient(AddressFamily.InterNetwork);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
        timeout.CancelAfter(TimeSpan.FromSeconds(6));
        bool sent = false;
        try
        {
            client.Client.Bind(new IPEndPoint(local, 0));
            await client.ConnectAsync(remote, timeout.Token);
            var stream = client.GetStream();
            await stream.WriteAsync("PLB-START-1\n"u8.ToArray(), timeout.Token);
            sent = true;
            byte[] reply = new byte[1];
            await stream.ReadExactlyAsync(reply, timeout.Token);
            if (reply[0] != 'A')
            {
                sent = false;
                status(reply[0] switch
                {
                    (byte)'B' => "The decks computer is already busy. Its current session was left running.",
                    (byte)'N' => "Enable Connect without a password on the decks computer and check its settings.",
                    _ => Manual
                });
                return;
            }
            status(Accepted);
            // A healthy request stays open until either side finishes.
            int count = await stream.ReadAsync(reply, stop);
            if (count == 1 && reply[0] == 'E')
                status(Stopped);
            else status("The control connection closed. Check the decks computer if the link drops.");
        }
        catch (Exception ex) when (ex is SocketException or IOException or OperationCanceledException)
        {
            if (!stop.IsCancellationRequested) status(Manual);
        }
        finally
        {
            // Also cover cancellation between sending START and receiving A.
            if (sent && client.Connected)
            {
                using var release = new CancellationTokenSource(TimeSpan.FromSeconds(1));
                try { await client.GetStream().WriteAsync("D"u8.ToArray(), release.Token); }
                catch (Exception ex) when (ex is IOException or SocketException or OperationCanceledException
                    or InvalidOperationException) { }
            }
        }
    }
}
