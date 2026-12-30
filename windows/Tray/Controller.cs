namespace ProLink;

enum Phase { Idle, Starting, Waiting, Connected, Linked, Reconnecting, Stopping, Failed }

record Device(string Name, string Address);
record Update(string? Log = null, string? Error = null, string? Address = null,
    string? Peer = null, Device[]? Decks = null, Device[]? Local = null, string? Problem = null,
    long? Sent = null, long? Received = null, long? Speed = null, string? Invitation = null);

record Status(Phase Phase, string Heading, string Hint, string Details = "")
{
    public string Action => Phase switch
    {
        Phase.Idle => "&Connect",
        Phase.Starting => "&Cancel",
        Phase.Failed => "&Retry",
        Phase.Stopping => "Disconnecting…",
        _ => "&Disconnect"
    };

    public static readonly Status Idle = new(Phase.Idle, "Disconnected", "Choose a Mac below or listen for a connection.");
}

interface IWorker
{
    Task Run(Action<Update> report, CancellationToken stop, Computer? target);
}

// Called on the UI thread, including reports from the worker.
sealed class Controller(IWorker worker)
{
    CancellationTokenSource? session;
    public Computer? Target { get; private set; }
    public Status State { get; private set; } = Status.Idle;
    public event Action? Changed;
    public Update? Snapshot { get; private set; }
    public event Action? Sampled;
    public event Action<string>? Logged;
    public Task Completion { get; private set; } = Task.CompletedTask;

    void Show(Status status, Update? snapshot = null)
    {
        Snapshot = snapshot;
        Sampled?.Invoke();
        if (State == status) return;
        State = status;
        Logged?.Invoke($"{status.Heading} · {status.Hint}");
        Changed?.Invoke();
    }

    public void Connect(Computer? target = null)
    {
        if (session != null || target is { IsMac: false }) return;
        Target = target;
        session = new();
        Show(new(Phase.Starting, "Starting…", "Approve the Windows administrator prompt."));
        Completion = Listen(session);
    }

    public Task Stop()
    {
        if (session is { IsCancellationRequested: false })
        {
            Show(new(Phase.Stopping, "Disconnecting…", "Waiting for the bridge to exit."));
            session.Cancel();
        }
        return Completion;
    }

    public async Task<string?> StopForQuit()
    {
        bool stopping = session != null;
        await Stop();
        return stopping && State.Phase == Phase.Failed ? State.Hint : null;
    }

    async Task Listen(CancellationTokenSource owner)
    {
        bool connected = false;
        string? failure = null;
        string? macStopped = null;
        string waiting = Target == null ? "Connect from the Mac to this Tailscale address." : MacRequest.Requesting;
        void Receive(Update u)
        {
            if (session != owner || owner.IsCancellationRequested) return;
            if (u.Log != null) Logged?.Invoke(u.Log);
            if (u.Error != null) failure = u.Error;
            if (u.Invitation != null)
            {
                waiting = u.Invitation;
                if (waiting == MacRequest.Stopped) macStopped = waiting;
                if (State.Phase is Phase.Waiting or Phase.Reconnecting)
                    Show(State with { Hint = waiting }, Snapshot);
                else Logged?.Invoke(waiting);
                return;
            }
            if (u.Address == null) return;
            if (u.Peer == null)
            {
                Show(connected
                    ? new(Phase.Reconnecting, "Reconnecting…", macStopped ?? "Check Tailscale and the decks Mac.", u.Address)
                    : new(Phase.Waiting, $"Waiting for {Target?.Name ?? "the decks Mac"}", waiting, u.Address), u);
                return;
            }
            connected = true;
            bool linked = u.Decks?.Length > 0 && u.Local?.Length > 0;
            string devices = string.Join(", ", (u.Decks ?? []).Concat(u.Local ?? []).Select(d => d.Name));
            string hint = u.Problem switch
            {
                string p when p.StartsWith("no decks found") => "Turn on the decks and check their Ethernet cables.",
                string p when p.StartsWith("rekordbox hasn't joined") => "Open rekordbox in EXPORT mode. If it’s open, restart it.",
                { Length: > 0 } p => char.ToUpperInvariant(p[0]) + p[1..],
                _ => linked ? "Check LINK in rekordbox and browse from the decks." : "Waiting for device announcements."
            };
            Show(new(linked ? Phase.Linked : Phase.Connected, linked ? "Linked" : "Connected", hint,
                $"Mac {u.Peer}" + (devices.Length > 0 ? $" · {devices}" : "")), u);
        }
        try
        {
            await worker.Run(Receive, owner.Token, Target);
            if (!owner.IsCancellationRequested) failure ??= "The bridge exited unexpectedly. Check Activity.";
        }
        catch (OperationCanceledException) { } // Includes a declined UAC prompt.
        catch (Exception ex) { failure ??= ex.Message; }
        finally
        {
            session = null;
            owner.Dispose();
            if (failure == null) Target = null;
            Show(failure == null ? Status.Idle : new(Phase.Failed, "Bridge stopped", failure, Target?.Name ?? ""));
        }
    }
}

sealed class Demo : IWorker
{
    public async Task Run(Action<Update> report, CancellationToken stop, Computer? target)
    {
        const string ip = "100.64.0.1", peer = "100.64.0.2";
        Update[] sequence = [new(Address: ip), new(Address: ip, Peer: peer, Problem: "Open rekordbox in EXPORT mode."),
            new(Address: ip, Peer: peer, Decks: [new("XDJ-XZ", "10.77.83.129")],
                Local: [new("rekordbox", "10.77.83.183")], Speed: 166912, Sent: 3428352, Received: 1048576),
            new(Address: ip)];
        foreach (var update in sequence)
        {
            await Task.Delay(3000, stop);
            report(update);
            if (target != null && update == sequence[0]) report(new(Invitation: MacRequest.Accepted));
        }
        await Task.Delay(3000, stop);
        throw new IOException("Simulated adapter failure.");
    }
}
