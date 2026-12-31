using System.Diagnostics;
using System.Text.Json;

namespace ProLink;

record Connection(bool Decks = false, string? Library = null, Guid? Port = null,
                  string? Second = null, bool ReadAhead = false, string? DeckComputer = null, string? AllowedNode = null)
{
    // Missing or offline selections must never broaden access to the whole tailnet.
    public const string AnyComputer = "*";
    public Computer? Target(HostList hosts) =>
        hosts.Computers.FirstOrDefault(c => c.Address == (Decks ? Library : DeckComputer));

    public Computer? Approved(HostList hosts) => string.IsNullOrEmpty(AllowedNode) ? null :
        hosts.Computers.FirstOrDefault(c => c.NodeId == AllowedNode);

    public string? Problem(HostList hosts, PortList ports)
    {
        if (!Decks)
        {
            if (DeckComputer == AnyComputer) return null;
            if (hosts.Message != null) return hosts.Message;
            if (DeckComputer == null) return "Choose the computer wired to the decks.";
            return Target(hosts) == null ? $"Computer {DeckComputer} is offline. Choose another or refresh." : null;
        }
        if (hosts.Message != null) return hosts.Message;
        if (Target(hosts) == null)
            return Library == null ? "Choose the computer running rekordbox." :
                $"Saved computer {Library} is offline. Choose another or refresh.";
        if (Second != null && Second == Library) return "Choose two different computers.";
        if (Second != null && !hosts.Computers.Any(c => c.Address == Second))
            return $"Second computer {Second} is offline. Choose None to connect to one.";
        if (ports.Message != null) return ports.Message;
        if (Port is Guid id)
            return ports.Ports.Any(p => p.Id == id && p.Active) ? null :
                "The selected port is unavailable. Check the cable and refresh.";
        return ports.Ports.Count(p => p.Active) switch
        {
            0 => "Connect Ethernet to the deck switch and refresh.",
            1 => null,
            _ => "Several Ethernet ports are connected. Choose the one wired to the decks."
        };
    }
}

record EthernetPort(string Name, Guid Id, bool Active);

record PortList(EthernetPort[] Ports, string? Message = null)
{
    public static readonly PortList Loading = new([], "Checking Ethernet ports…");
    public static readonly PortList Demo = new([
        new("Ethernet", Guid.Parse("11111111-1111-1111-1111-111111111111"), true),
        new("USB Ethernet", Guid.Parse("22222222-2222-2222-2222-222222222222"), false)
    ]);

    // Use the worker's physical-interface filter without elevation or opening Npcap.
    public static async Task<PortList> Discover()
    {
        try
        {
            var launcher = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "py.exe");
            var script = Path.Combine(AppContext.BaseDirectory, "prolink_bridge.py");
            using var child = Process.Start(new ProcessStartInfo(launcher)
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true,
                RedirectStandardError = true,
                ArgumentList = { "-3", "-I", script, "decks", "--ports-json" }
            }) ?? throw new IOException("Could not start Python.");
            var output = child.StandardOutput.ReadToEndAsync();
            var error = child.StandardError.ReadToEndAsync();
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
            try { await child.WaitForExitAsync(timeout.Token); }
            catch (OperationCanceledException)
            {
                child.Kill(entireProcessTree: true);
                return new([], "Ethernet lookup timed out. Refresh to try again.");
            }
            if (child.ExitCode != 0) return new([], (await error).Trim());
            return new(JsonSerializer.Deserialize<EthernetPort[]>(await output) ?? []);
        }
        catch (Exception ex)
        {
            return new([], $"Could not list Ethernet ports. {ex.Message}");
        }
    }
}
