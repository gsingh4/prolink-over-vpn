using System.Net;
using System.Net.Sockets;

namespace ProLink;

// One invitation per missing peer, once our local bridge is ready.
// The control stream never carries bridge arguments, library data or commands
// other than the fixed request and release of this particular session.
static class PeerRequest
{
    internal const int Port = 47801;
    internal const string Requesting = "Asking the other computer to connect…";
    internal const string Accepted = "The other computer accepted. Waiting for the bridge to respond.";
    internal const string Stopped = "The other computer stopped. Check its Activity, then reconnect.";
    internal const string Manual = "On the other computer, check Allow starts from in General or click Connect.";

    internal static async Task Run(IPAddress local, IPEndPoint remote, Action<string> status,
        CancellationToken stop, bool startLibrary = false)
    {
        using var client = new TcpClient(AddressFamily.InterNetwork);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
        timeout.CancelAfter(TimeSpan.FromSeconds(10));
        bool sent = false;
        try
        {
            client.Client.Bind(new IPEndPoint(local, 0));
            await client.ConnectAsync(remote, timeout.Token);
            var stream = client.GetStream();
            await stream.WriteAsync(startLibrary ? "PLB-SHARE-1\n"u8.ToArray() : "PLB-START-1\n"u8.ToArray(), timeout.Token);
            sent = true;
            byte[] reply = new byte[1];
            await stream.ReadExactlyAsync(reply, timeout.Token);
            if (reply[0] != 'A')
            {
                sent = false;
                status(reply[0] switch
                {
                    (byte)'B' => "The other computer is already busy. Its current session was left running.",
                    (byte)'N' => "Check remote start permissions and administrator access on the other computer.",
                    (byte)'R' => "Both computers have the same role. Change one in General.",
                    _ => Manual
                });
                return;
            }
            status(Accepted);
            // A healthy request stays open until either side finishes.
            int count = await stream.ReadAsync(reply, stop);
            if (count == 1 && reply[0] == 'E')
                status(Stopped);
            else status("The control connection closed. Check the other computer if the link drops.");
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
