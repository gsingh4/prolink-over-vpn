namespace ProLink;

enum Phase { Idle, Starting, Waiting, Connected, Linked, Reconnecting, Stopping, Failed }

record DeckOptions(Guid? Port, bool AutoDhcp = false, string? Second = null, bool ReadAhead = false);
record LibraryLink(string Address, bool Up, long? Delay = null, long Sent = 0, long Received = 0, long? Speed = null, double? Loss = null);
record Device(string Name, string Address);
record Update(string? Log = null, string? Error = null, string? Address = null,
    string? Peer = null, Device[]? Decks = null, Device[]? Local = null, string? Problem = null,
    long? Sent = null, long? Received = null, long? Speed = null, string? Invitation = null,
    string? Stage = null, string? Ethernet = null, bool? Serving = null, long? Delay = null,
    LibraryLink[]? Links = null, Player[]? Players = null, long? Reads = null, long? Hits = null, PreparationStatus? Preparation = null, long? LinkSpeed = null, double? Loss = null);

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

    public static readonly Status Idle = new(Phase.Idle, "Disconnected", "Choose the computer wired to the decks, then connect.");
}

interface IWorker
{
    Task Run(Action<Update> report, CancellationToken stop, Computer? target, DeckOptions? decks, bool incoming = false);
}

// Called on the UI thread, including reports from the worker.
sealed class Controller(IWorker worker)
{
    CancellationTokenSource? session;
    public DeckOptions? ActiveDecks { get; private set; }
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

    public void ResetSelection()
    {
        if (session != null) return;
        Target = null;
        Show(Status.Idle);
    }

    public void Connect(Computer? target = null, DeckOptions? decks = null, bool incoming = false)
    {
        if (session != null) return;
        if (decks != null && (target == null || target.Address == decks.Second || decks is { Port: null, AutoDhcp: true })) return;
        ActiveDecks = decks;
        Target = target;
        session = new();
        Show(new(Phase.Starting, "Starting…", incoming ? $"Requested by {target?.Name}." : "Starting the bridge. Approve any administrator prompt."));
        Completion = Listen(session, decks, incoming);
    }

    public StartResult Accept(Computer computer, DeckOptions? decks)
    {
        if (session != null) return new('B');
        Connect(computer, decks, incoming: true);
        var owned = session;
        if (owned == null) return new('N');
        return new('A', new(Completion, () => { if (session == owned) _ = Stop(); }));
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

    async Task Listen(CancellationTokenSource owner, DeckOptions? decks, bool incoming)
    {
        bool connected = false;
        string? failure = null;
        string? remoteStopped = null;
        string waiting = incoming ? $"Waiting for {Target?.Name} to respond." :
            Target == null ? "Connect from the computer wired to the decks." :
            decks?.Second != null ? "Asking both libraries to connect…" :
            decks != null ? $"Asking {Target.Name} to share its rekordbox library…" : PeerRequest.Requesting;
        void Receive(Update u)
        {
            if (session != owner || owner.IsCancellationRequested) return;
            if (u.Log != null) Logged?.Invoke(u.Log);
            if (u.Error != null) failure = u.Error;
            if (u.Invitation != null)
            {
                waiting = u.Invitation;
                if (waiting == PeerRequest.Stopped) remoteStopped = waiting;
                if (State.Phase is Phase.Waiting or Phase.Reconnecting)
                    Show(State with { Hint = waiting }, Snapshot);
                else Logged?.Invoke(waiting);
                return;
            }
            if (u.Stage != null) Show(new(Phase.Starting, "Starting…", u.Stage));
            if (u.Address == null) return;
            if (u.Peer == null)
            {
                Show(connected
                    ? new(Phase.Reconnecting, "Reconnecting…", remoteStopped ?? $"Check Tailscale and {Target?.Name ?? "the decks computer"}.", u.Address)
                    : new(Phase.Waiting, decks?.Second != null ? "Waiting for the libraries" :
                        $"Waiting for {Target?.Name ?? "the decks computer"}", waiting, u.Address), u);
                return;
            }
            connected = true;
            bool linked = u.Decks?.Length > 0 && u.Local?.Length > 0;
            string devices = string.Join(", ", (u.Decks ?? []).Concat(u.Local ?? []).Select(d => d.Name));
            string hint = u.Problem switch
            {
                string p when p.StartsWith("no decks found") => "Turn on the decks and check their Ethernet cables.",
                string p when p.StartsWith("rekordbox hasn't joined") => decks == null
                    ? "Open rekordbox in EXPORT mode. If it’s open, restart it."
                    : $"Open or restart rekordbox in EXPORT mode on {Target!.Name}.",
                { Length: > 0 } p => char.ToUpperInvariant(p[0]) + p[1..],
                _ => linked ? "Check LINK in rekordbox and browse from the decks." : "Waiting for device announcements."
            };
            if (u.Links?.FirstOrDefault(l => !l.Up) is { } missing)
                hint = $"Still waiting for {missing.Address}. The other library is connected.";
            Show(new(linked ? Phase.Linked : Phase.Connected, linked ? "Linked" : "Connected", hint,
                $"{(decks == null ? "Decks" : "rekordbox")} {u.Peer}" + (devices.Length > 0 ? $" · {devices}" : "")), u);
        }
        try
        {
            await worker.Run(Receive, owner.Token, Target, decks, incoming);
            if (!owner.IsCancellationRequested) failure ??= "The bridge exited unexpectedly. Check Activity.";
        }
        catch (OperationCanceledException) { } // Includes a declined UAC prompt.
        catch (Exception ex) { failure ??= ex.Message; }
        finally
        {
            ActiveDecks = null;
            session = null;
            owner.Dispose();
            if (failure == null) Target = null;
            Show(failure == null ? Status.Idle : new(Phase.Failed, "Bridge stopped", failure, Target?.Name ?? ""));
        }
    }
}

sealed class Demo : IWorker
{
    public async Task Run(Action<Update> report, CancellationToken stop, Computer? target, DeckOptions? decks, bool incoming = false)
    {
        const string ip = "100.64.0.1";
        string peer = target?.Address ?? "100.64.0.2";
        Update[] sequence = [new(Address: ip), new(Address: ip, Peer: peer, Problem: "Open rekordbox in EXPORT mode."),
            new(Address: ip, Peer: peer, Decks: [new("XDJ-XZ", "10.77.83.129")],
                Local: [new("rekordbox", "10.77.83.183")], Speed: 166912, Loss: .002, Delay: 38, Sent: 3428352, Received: 1048576),
            new(Address: ip)];
        foreach (var update in sequence)
        {
            await Task.Delay(3000, stop);
            var sample = update.Decks == null ? update : update with {
                Players = [new(1, 17, 17, true, true, true, "After Hours", "Demo", 128, decks?.ReadAhead == true ? .74 : null)]
            };
            report(decks == null ? sample : sample with {
                Links = decks.Second == null ? null : [new(peer, sample.Peer != null, 23, Speed: 145000, Loss: 0), new(decks.Second, sample.Peer != null, 37, Speed: 21912, Loss: .02)],
                Ethernet = "Ethernet", Serving = decks.AutoDhcp, Delay = update.Peer == null ? null : 23
            });
            if (!incoming && target != null && update == sequence[0]) report(new(Invitation: PeerRequest.Accepted));
        }
        await Task.Delay(3000, stop);
        throw new IOException("Simulated adapter failure.");
    }
}
