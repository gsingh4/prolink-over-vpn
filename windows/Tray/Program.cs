using System.Drawing.Drawing2D;
using System.Net;
using System.Security.Principal;
using System.Runtime.InteropServices;

namespace ProLink;

static class Program
{
    [STAThread]
    static void Main(string[] args)
    {
        bool demo = args.Contains("--demo");
        using var mutex = new Mutex(true, @"Local\ProLinkTray" + (demo ? ".Demo" : ""), out bool first);
        if (!first) return;
        ApplicationConfiguration.Initialize();
        using var tray = new Tray(demo);
        Application.Run(tray);
    }
}

sealed class Tray : ApplicationContext
{
    readonly NotifyIcon icon = new();
    internal readonly ContextMenuStrip Menu = new();
    readonly ToolStripMenuItem heading = new(), hint = new(), details = new(), action = new();
    readonly Queue<string> lines = new();
    readonly Controller controller;
    readonly Preparation preparation = new();
    readonly RequestListener requests;
    readonly bool elevated;
    string? remoteNotice;
    readonly string prefix;
    internal Dashboard? Window { get; private set; }
    readonly Preferences preferences;
    readonly SetHistory history;
    readonly LinkHistory links = new();
    readonly ToolStripMenuItem playing = new("Now playing");
    readonly ToolStripMenuItem computers = new("&Computers");
    readonly System.Windows.Forms.Timer refresh = new() { Interval = 15000 };
    readonly bool demo;
    HostList hosts = HostList.Loading;
    PortList ports = PortList.Loading;
    bool loadingPorts;
    string[] lastPlayers = [];
    bool discovering;
    bool quitting;

    public Tray(bool demo)
    {
        this.demo = demo;
        using var identity = WindowsIdentity.GetCurrent();
        elevated = new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        requests = new RequestListener(AcceptStart, message => { Log(message); ShowRemoteStatus(message); });
        prefix = demo ? "Demo · " : "";
        controller = new(demo ? new Demo() : new PythonWorker(elevated, preparation));
        preferences = new(demo);
        history = demo ? SetHistory.Demo() : new(Path.Combine(Environment.GetFolderPath(
            Environment.SpecialFolder.LocalApplicationData), "ProLinkTray", "history.json"));
        try { preferences.Load(); }
        catch (Exception ex) { Log($"Could not load settings. {ex.Message}"); }
        heading.Font = new Font(Menu.Font, FontStyle.Bold);
        foreach (var item in new[] { heading, hint, details })
        {
            item.Enabled = false;
            Menu.Items.Add(item);
        }
        Menu.Items.Add(new ToolStripSeparator());
        Menu.Items.Add(action);
        Menu.Items.Add(computers);
        Menu.Opening += (_, _) => RefreshComputers();
        refresh.Tick += (_, _) =>
        {
            if (Window != null || Menu.Visible || preferences.Connection.AllowedNode != null) RefreshComputers();
        };
        refresh.Start();
        action.Click += (_, _) => Toggle();
        Menu.Items.Add("&Settings…", null, (_, _) => Open(false));
        Menu.Items.Add("&Activity…", null, (_, _) => Open(true));
        Menu.Items.Add(playing);
        playing.Visible = false;
        Menu.Items.Add("View se&t…", null, (_, _) => { Open(false); Window?.SelectSet(); });
        Menu.Items.Add(new ToolStripSeparator());
        Menu.Items.Add("&Quit", null, async (_, _) =>
        {
            if (quitting) return;
            quitting = true;
            requests.Dispose();
            if (await controller.StopForQuit() is string error)
                MessageBox.Show(error, "ProLink Bridge shutdown failed",
                    MessageBoxButtons.OK, MessageBoxIcon.Warning);
            ExitThread();
        });
        icon.ContextMenuStrip = Menu;
        icon.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) Open(false); };
        controller.Sampled += () =>
        {
            var sample = controller.Snapshot;
            var now = DateTimeOffset.UtcNow;
            if (demo && sample?.Peer != null && !links.Computers.Contains(sample.Peer)) links.SeedDemo(sample.Peer, now);
            links.Update(sample, now);
            history.Update(sample, preferences.Connection.Decks, now);
            var players = sample?.Players?.Select(p => p.Display).ToArray() ?? [];
            playing.Visible = players.Length > 0;
            if (!players.SequenceEqual(lastPlayers))
            {
                lastPlayers = players;
                while (playing.DropDownItems.Count > 0)
                {
                    var old = playing.DropDownItems[0];
                    playing.DropDownItems.RemoveAt(0);
                    old.Dispose();
                }
                foreach (var player in players)
                    playing.DropDownItems.Add(Caption(player), null, (_, _) => { Open(false); Window?.SelectSet(); });
            }
            Window?.Sample(sample);
        };
        controller.Logged += Log;
        controller.Changed += () =>
        {
            if (controller.State.Phase is Phase.Idle or Phase.Failed) preferences.AutoDhcp = false;
            RefreshStatus();
        };
        Log(demo ? "Simulation only. No network access." : "Ready to connect.");
        RefreshStatus();
        UpdateComputers();
        RefreshComputers();
        if (preferences.Connection.Decks) RefreshPorts();
        icon.Visible = true;
    }

    async void RefreshComputers()
    {
        if (discovering || quitting) return;
        discovering = true;
        try
        {
            var next = demo ? HostList.Demo : await Task.Run(Tailscale.Discover);
            if (quitting || Menu.IsDisposed) return;
            UpdateListener(next);
            if (hosts.LocalAddress != next.LocalAddress || hosts.Message != next.Message || !hosts.Computers.SequenceEqual(next.Computers))
            {
                hosts = next;
                UpdateComputers();
                Window?.ShowComputers(hosts);
                if (controller.State.Phase == Phase.Idle) RefreshStatus();
            }
        }
        finally { discovering = false; }
    }

    void ShowRemoteStatus(string message)
    {
        remoteNotice = message;
        if (Window != null) Window.StartHint.Text = message;
    }

    void UpdateListener(HostList inventory)
    {
        var chosen = preferences.Connection;
        var peer = chosen.Approved(inventory);
        bool enabled = !demo && elevated && inventory.LocalAddress != null && peer != null;
        ShowRemoteStatus(chosen.AllowedNode == null ? "Only this computer can start the bridge." :
            demo ? "Simulation only. Remote start is off." :
            !elevated ? "Quit and reopen the tray with Run as administrator to accept starts without a prompt." :
            !enabled ? "Waiting for the approved computer on Tailscale." :
            $"{peer!.Name} can start this role while the tray is open.");
        requests.Bind(enabled ? IPAddress.Parse(inventory.LocalAddress!) : null,
            enabled ? IPAddress.Parse(peer!.Address) : null);
    }

    async Task<StartResult> AcceptStart(IPAddress address, bool wired)
    {
        if (!elevated || quitting || demo) return new('N');
        if (controller.State.Phase is not (Phase.Idle or Phase.Failed)) return new('B');
        var chosen = preferences.Connection;
        if (chosen.Decks != wired) return new('R');
        var current = await Task.Run(Tailscale.Discover);
        var peer = chosen.Approved(current);
        if (quitting || chosen != preferences.Connection || current.LocalAddress != hosts.LocalAddress ||
            peer == null || peer.Address != address.ToString()) return new('N');
        // Never fan out a remote request to a second library or accept adapter
        // settings from the network. The worker revalidates the wired port.
        return controller.Accept(peer, wired ? new(chosen.Port, preferences.AutoDhcp, null, chosen.ReadAhead) : null);
    }

    async void RefreshPorts()
    {
        if (loadingPorts || quitting || !preferences.Connection.Decks) return;
        loadingPorts = true;
        try
        {
            ports = PortList.Loading;
            Window?.ShowPorts(ports);
            ports = demo ? PortList.Demo : await Task.Run(PortList.Discover);
            if (!quitting) Window?.ShowPorts(ports);
        }
        finally { loadingPorts = false; }
    }

    void Configure(Connection connection)
    {
        if (controller.State.Phase is not (Phase.Idle or Phase.Failed)) return;
        bool switched = preferences.Connection.Decks != connection.Decks;
        try { preferences.SetConnection(connection); }
        catch (Exception ex) { Log($"Could not save connection settings. {ex.Message}"); }
        controller.ResetSelection();
        UpdateListener(hosts);
        if (connection.Decks || switched) UpdateComputers();
        if (switched) RefreshPorts();
        RefreshStatus();
    }

    void UpdateComputers()
    {
        var rows = computers.DropDownItems;
        while (rows.Count > 0)
        {
            var old = rows[0];
            rows.RemoveAt(0);
            old.Dispose();
        }
        if (hosts.Message != null) rows.Add(hosts.Message).Enabled = false;
        if (preferences.Connection is { Decks: true, Second: not null } pair &&
            pair.Target(hosts) is { } first && hosts.Computers.FirstOrDefault(c => c.Address == pair.Second) is { } second)
            rows.Add(Caption($"Connect to {first.Name} + {second.Name}"), null, (_, _) => Toggle());
        foreach (var computer in hosts.Computers)
        {
            var row = new ToolStripMenuItem(Caption($"Connect to {computer.Name}  ·  {computer.Address}"));
            row.Click += (_, _) => Choose(computer);
            rows.Add(row);
        }
        rows.Add(new ToolStripSeparator());
        rows.Add("&Refresh", null, (_, _) => { RefreshComputers(); RefreshPorts(); });
    }

    void Choose(Computer computer)
    {
        if (quitting || controller.State.Phase is not (Phase.Idle or Phase.Failed) || !hosts.Computers.Contains(computer)) return;
        if (preferences.Connection.Decks)
        {
            // A menu shortcut starts just this library without replacing the saved pair.
            var single = preferences.Connection with { Library = computer.Address, Second = null };
            if (single.Problem(hosts, ports) != null) Open(false);
            else controller.Connect(computer, new(single.Port, preferences.AutoDhcp, null, single.ReadAhead));
        }
        else
        {
            Configure(preferences.Connection with { DeckComputer = computer.Address });
            Toggle();
        }
    }

    void Toggle()
    {
        if (quitting) return;
        if (controller.State.Phase is not (Phase.Idle or Phase.Failed))
        {
            _ = controller.Stop();
            return;
        }
        var connection = preferences.Connection;
        if (connection.Problem(hosts, ports) != null) Open(false);
        else if (!connection.Decks) controller.Connect(connection.Target(hosts));
        else controller.Connect(connection.Target(hosts), new(connection.Port, preferences.AutoDhcp, connection.Second, connection.ReadAhead));
    }

    void Log(string message)
    {
        if (lines.Count == 300) lines.Dequeue();
        lines.Enqueue($"{DateTime.Now:HH:mm:ss}  {message}");
        Window?.RefreshLog();
    }

    static string Caption(string text)
    {
        text = text.ReplaceLineEndings(" ");
        return (text.Length > 82 ? text[..79] + "…" : text).Replace("&", "&&");
    }

    Connection? ActiveSelection => controller.Target is { } target &&
        controller.State.Phase is not (Phase.Idle or Phase.Failed)
        ? preferences.Connection.Decks
            ? preferences.Connection with { Library = target.Address, Second = controller.ActiveDecks?.Second }
            : preferences.Connection with { DeckComputer = target.Address }
        : null;

    Status CurrentStatus
    {
        get
        {
            if (controller.State.Phase != Phase.Idle) return controller.State;
            var connection = preferences.Connection;
            string hint = connection.Decks ? "Connect to the computer running rekordbox over Tailscale." :
                connection.DeckComputer == Connection.AnyComputer ? "Any computer that can reach this bridge over Tailscale can connect." :
                connection.Target(hosts) is { } chosen ? $"Only {chosen.Name} can connect to this library." :
                connection.Problem(hosts, ports) ?? Status.Idle.Hint;
            return Status.Idle with { Hint = hint };
        }
    }

    void RefreshStatus()
    {
        var s = CurrentStatus;
        heading.Text = Caption(prefix + s.Heading);
        hint.Text = Caption(s.Hint);
        details.Text = Caption(s.Details);
        details.Visible = s.Details.Length > 0;
        action.Text = s.Action;
        action.Enabled = s.Phase != Phase.Stopping;
        computers.Visible = s.Phase is Phase.Idle or Phase.Failed;
        var tooltip = $"ProLink Bridge · {prefix}{s.Heading}";
        icon.Text = tooltip.Length > 120 ? tooltip[..120] : tooltip;
        var previous = icon.Icon;
        icon.Icon = Glyph(s.Phase);
        previous?.Dispose();
        Window?.StatusChanged(s, ActiveSelection);
        if (!quitting && preferences.Notify && s.Phase is Phase.Reconnecting or Phase.Failed)
            icon.ShowBalloonTip(5000, prefix + s.Heading, s.Hint, ToolTipIcon.Warning);
    }

    void Open(bool activity)
    {
        if (quitting) return;
        if (Window == null)
        {
            Window = new Dashboard(preferences, Toggle, lines, prefix, history, preparation, links);
            Window.RefreshRequested += RefreshComputers;
            Window.RefreshRequested += RefreshPorts;
            Window.Configured += Configure;
            Window.StartHint.Text = remoteNotice ?? "Checking Tailscale…";
            Window.ShowPorts(ports);
            Window.ShowComputers(hosts);
            Window.Closed += (_, _) => Window = null;
            Window.StatusChanged(CurrentStatus, ActiveSelection);
            Window.Sample(controller.Snapshot);
            System.Windows.Forms.Integration.ElementHost.EnableModelessKeyboardInterop(Window);
        }
        Window.SelectPage(activity);
        if (!activity)
        {
            RefreshComputers();
            if (controller.State.Phase is Phase.Idle or Phase.Failed) RefreshPorts();
        }
        if (!Window.IsVisible) Window.Show();
        if (Window.WindowState == System.Windows.WindowState.Minimized)
            Window.WindowState = System.Windows.WindowState.Normal;
        Window.Activate();
    }

    [DllImport("user32.dll")]
    static extern bool DestroyIcon(IntPtr handle);

    static Icon Glyph(Phase phase)
    {
        int size = Math.Max(32, SystemInformation.SmallIconSize.Width * 2);
        using var bitmap = new Bitmap(size, size);
        using var g = Graphics.FromImage(bitmap);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.ScaleTransform(size / 32f, size / 32f);
        bool linked = phase == Phase.Linked;
        bool warning = phase is Phase.Failed or Phase.Reconnecting;
        using var brush = new SolidBrush(warning ? Color.DarkOrange : linked ? Color.MediumSeaGreen :
            phase == Phase.Idle ? Color.Silver : Color.DodgerBlue);
        using var pen = new Pen(brush, 3);
        if (linked) g.FillRectangle(brush, 8, 14, 16, 4);
        foreach (int x in new[] { 8, 24 })
        {
            g.DrawEllipse(pen, x - 5, 11, 10, 10);
            if (linked || (!warning && phase != Phase.Idle && x == 8))
                g.FillEllipse(brush, x - 4, 12, 8, 8);
        }
        if (warning)
        {
            g.FillRectangle(brush, 14, 4, 4, 14);
            g.FillEllipse(brush, 14, 21, 4, 4);
        }
        var handle = bitmap.GetHicon();
        try { return (Icon)Icon.FromHandle(handle).Clone(); }
        finally { DestroyIcon(handle); }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            history.Save();
            requests.Dispose();
            refresh.Dispose();
            icon.Visible = false;
            icon.Icon?.Dispose();
            icon.Dispose();
            Menu.Dispose();
            Window?.Close();

        }
        base.Dispose(disposing);
    }
}
