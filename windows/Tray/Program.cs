using System.Drawing.Drawing2D;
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
    readonly string prefix;
    internal Dashboard? Window { get; private set; }
    readonly Preferences preferences;
    readonly ToolStripMenuItem computers = new("Tailscale &computers");
    readonly System.Windows.Forms.Timer refresh = new() { Interval = 15000 };
    readonly bool demo;
    HostList hosts = HostList.Loading;
    bool discovering;
    bool quitting;

    public Tray(bool demo)
    {
        this.demo = demo;
        prefix = demo ? "Demo · " : "";
        controller = new(demo ? new Demo() : new PythonWorker());
        preferences = new(demo);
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
            if (Window != null || Menu.Visible) RefreshComputers();
        };
        refresh.Start();
        action.Click += (_, _) => Toggle();
        Menu.Items.Add("&Settings…", null, (_, _) => Open(false));
        Menu.Items.Add("&Activity…", null, (_, _) => Open(true));
        Menu.Items.Add(new ToolStripSeparator());
        Menu.Items.Add("&Quit", null, async (_, _) =>
        {
            if (quitting) return;
            quitting = true;
            if (await controller.StopForQuit() is string error)
                MessageBox.Show(error, "ProLink Bridge shutdown failed",
                    MessageBoxButtons.OK, MessageBoxIcon.Warning);
            ExitThread();
        });
        icon.ContextMenuStrip = Menu;
        icon.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) Open(false); };
        controller.Sampled += () => Window?.Sample(controller.Snapshot);
        controller.Logged += Log;
        controller.Changed += RefreshStatus;
        Log(demo ? "Simulation only. No network access." : "Ready to connect.");
        RefreshStatus();
        UpdateComputers();
        if (demo) RefreshComputers();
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
            if (hosts.Message != next.Message || !hosts.Computers.SequenceEqual(next.Computers))
            {
                hosts = next;
                UpdateComputers();
                Window?.ShowComputers(hosts);
            }
        }
        finally { discovering = false; }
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
        foreach (var computer in hosts.Computers)
        {
            var row = new ToolStripMenuItem(Caption(computer.IsMac
                ? $"Connect to {computer.Name}  ·  {computer.Address}"
                : $"{computer.Name}  ·  Windows  ·  {computer.Address}"));
            row.Enabled = computer.IsMac;
            row.Click += (_, _) => Choose(computer);
            rows.Add(row);
        }
        rows.Add(new ToolStripSeparator());
        rows.Add("&Refresh", null, (_, _) => RefreshComputers());
    }

    void Choose(Computer computer)
    {
        if (quitting || !hosts.Computers.Contains(computer)) return;
        controller.Connect(computer);
    }

    void Toggle()
    {
        if (quitting) return;
        if (controller.State.Phase is Phase.Idle or Phase.Failed) controller.Connect(controller.Target);
        else _ = controller.Stop();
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

    void RefreshStatus()
    {
        var s = controller.State;
        heading.Text = Caption(prefix + s.Heading);
        hint.Text = Caption(s.Hint);
        details.Text = Caption(s.Details);
        details.Visible = s.Details.Length > 0;
        action.Text = s.Phase == Phase.Idle ? "&Listen only" : s.Action;
        action.Enabled = s.Phase != Phase.Stopping;
        computers.Visible = s.Phase is Phase.Idle or Phase.Failed;
        var tooltip = $"ProLink Bridge · {prefix}{s.Heading}";
        icon.Text = tooltip.Length > 120 ? tooltip[..120] : tooltip;
        var previous = icon.Icon;
        icon.Icon = Glyph(s.Phase);
        previous?.Dispose();
        Window?.StatusChanged(s);
        if (!quitting && preferences.Notify && s.Phase is Phase.Reconnecting or Phase.Failed)
            icon.ShowBalloonTip(5000, prefix + s.Heading, s.Hint, ToolTipIcon.Warning);
    }

    void Open(bool activity)
    {
        if (quitting) return;
        if (Window == null)
        {
            Window = new Dashboard(preferences, Toggle, lines, prefix);
            Window.RefreshRequested += RefreshComputers;
            Window.Chosen += Choose;
            Window.ShowComputers(hosts);
            Window.Closed += (_, _) => Window = null;
            Window.StatusChanged(controller.State);
            Window.Sample(controller.Snapshot);
            System.Windows.Forms.Integration.ElementHost.EnableModelessKeyboardInterop(Window);
        }
        Window.SelectPage(activity);
        if (!activity) RefreshComputers();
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
