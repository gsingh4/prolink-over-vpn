using System.Net;
using System.Net.Sockets;

namespace ProLink;

// A release belongs to the exact session this control stream started.
// Neither a TCP drop nor a later request owns a manually started session.
record RemoteSession(Task Completion, Action Release);
record StartResult(char Reply, RemoteSession? Session = null);

sealed class RequestListener(Func<IPAddress, bool, Task<StartResult>> accept, Action<string> error) : IDisposable
{
    TcpListener? server;
    IPAddress? approved;
    int pending;

    public void Bind(IPAddress? local, IPAddress? remote)
    {
        if (server != null && ((IPEndPoint)server.LocalEndpoint).Address.Equals(local) && Equals(remote, approved)) return;
        Dispose();
        if (local == null || remote == null) return;
        try
        {
            approved = remote;
            server = new TcpListener(local, PeerRequest.Port) { ExclusiveAddressUse = true };
            server.Start(4);
            _ = Listen(server);
        }
        catch (SocketException ex)
        {
            Dispose();
            error($"Cannot accept starts on TCP {PeerRequest.Port}. {ex.Message}");
        }
    }

    async Task Listen(TcpListener listener)
    {
        try
        {
            while (listener == server)
            {
                var client = await listener.AcceptTcpClientAsync();
                if (listener != server || pending >= 4 || client.Client.RemoteEndPoint is not IPEndPoint peer ||
                    !peer.Address.Equals(approved))
                {
                    client.Dispose();
                    continue;
                }
                _ = Handle(client, listener, peer.Address);
            }
        }
        catch (Exception ex) when (ex is SocketException or ObjectDisposedException)
        {
            if (listener == server)
            {
                Dispose();
                error(ex.Message);
            }
        }
    }

    async Task Handle(TcpClient client, TcpListener listener, IPAddress address)
    {
        pending++;
        try
        {
            using (client)
            using (var stream = client.GetStream())
            {
                await Serve(stream, wired => listener == server && address.Equals(approved)
                    ? accept(address, wired) : Task.FromResult(new StartResult('N')));
            }
        }
        catch (Exception ex) when (ex is IOException or SocketException or OperationCanceledException or ObjectDisposedException) { }
        finally { pending--; }
    }

    internal static async Task Serve(NetworkStream stream, Func<bool, Task<StartResult>> start)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var header = new byte[12];
        await stream.ReadExactlyAsync(header, deadline.Token);
        bool wired = header.AsSpan().SequenceEqual("PLB-START-1\n"u8);
        if (!wired && !header.AsSpan().SequenceEqual("PLB-SHARE-1\n"u8)) return;
        var release = new byte[1];
        using var stop = new CancellationTokenSource();
        var read = stream.ReadAsync(release.AsMemory(), stop.Token).AsTask();
        try
        {
            var result = await start(wired);
            if (read.IsCompleted)
            {
                if (await read == 1 && release[0] == 'D') result.Session?.Release();
                return;
            }
            await stream.WriteAsync(new byte[] { (byte)result.Reply });
            if (result.Session is not { } owned) return;
            if (await Task.WhenAny(read, owned.Completion) == read)
            {
                if (await read == 1 && release[0] == 'D') owned.Release();
            }
            else await stream.WriteAsync("E"u8.ToArray());
        }
        finally
        {
            stop.Cancel();
            try { await read; }
            catch (Exception ex) when (ex is OperationCanceledException or IOException) { }
        }
    }

    public void Dispose()
    {
        var old = server;
        server = null;
        old?.Stop();
    }
}
