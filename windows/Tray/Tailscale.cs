using System.Diagnostics;
using System.Net;
using System.Text.Json;

namespace ProLink;

record Computer(string Name, string Address, string OS)
{
    public bool IsMac => OS == "macOS";
    public string Description => $"{OS}  ·  {Address}";
}

record HostList(Computer[] Computers, string? Message = null)
{
    public static readonly HostList Loading = new([], "Checking Tailscale…");
    public static readonly HostList Demo = new([
        new("studio-mac", "100.64.0.2", "macOS"),
        new("library-pc", "100.64.0.3", "Windows")]);
}

static class Tailscale
{
    record Node(string? DNSName, string? HostName, string? OS, bool? Online, string[]? TailscaleIPs);
    record Status(string? BackendState, Dictionary<string, Node>? Peer);

    static bool TailnetAddress(string address)
    {
        if (!IPAddress.TryParse(address, out var ip)) return false;
        return ip.GetAddressBytes() is [100, >= 64 and <= 127, _, _];
    }

    internal static HostList Parse(string json)
    {
        var status = JsonSerializer.Deserialize<Status>(json);
        if (status?.BackendState != "Running")
            return new([], "Tailscale is off. Open it and sign in to see computers.");

        var computers = new List<Computer>();
        foreach (var node in (status.Peer ?? []).Values)
        {
            if (node.Online != true || node.OS is not ("macOS" or "windows")) continue;
            var ip = node.TailscaleIPs?.FirstOrDefault(TailnetAddress);
            if (ip == null) continue;
            var name = node.DNSName?.Split('.')[0];
            if (string.IsNullOrWhiteSpace(name)) name = node.HostName;
            computers.Add(new(string.IsNullOrWhiteSpace(name) ? ip : name, ip,
                node.OS == "macOS" ? "macOS" : "Windows"));
        }
        return new(computers.OrderByDescending(c => c.IsMac)
            .ThenBy(c => c.Name, StringComparer.OrdinalIgnoreCase).ThenBy(c => c.Address).ToArray(),
            computers.Count == 0 ? "No Mac or Windows computers online." : null);
    }

    public static async Task<HostList> Discover()
    {
        var exe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
            "Tailscale", "tailscale.exe");
        if (!File.Exists(exe)) return new([], "Tailscale CLI not found. Check the Windows installation.");
        try
        {
            using var child = Process.Start(new ProcessStartInfo(exe, "status --json")
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true,
                RedirectStandardError = true, StandardOutputEncoding = System.Text.Encoding.UTF8
            })!;
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            var output = child.StandardOutput.ReadToEndAsync();
            var errors = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync(timeout.Token).ConfigureAwait(false); }
            catch (OperationCanceledException)
            {
                child.Kill();
                return new([], "Tailscale took too long to respond. Try refreshing.");
            }
            await Task.WhenAll(output, errors).ConfigureAwait(false);
            if (child.ExitCode == 0) return Parse(await output);
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or JsonException
            or IOException or InvalidOperationException) { }
        return new([], "Couldn’t read Tailscale status. Check that Tailscale is running.");
    }
}
