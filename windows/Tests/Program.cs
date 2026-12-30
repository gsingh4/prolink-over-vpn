using System.Net;
using System.Net.Sockets;
using ProLink;

static void Check(bool condition, [System.Runtime.CompilerServices.CallerArgumentExpression("condition")] string? expression = null)
{
    if (!condition) throw new Exception($"Check failed: {expression}");
}

static async Task CheckMacRequest(string response, string expected)
{
    using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    using var stop = new CancellationTokenSource();
    using var server = new TcpListener(IPAddress.Loopback, 0);
    server.Start();
    var observed = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    var client = MacRequest.Run(IPAddress.Loopback, (IPEndPoint)server.LocalEndpoint,
        message => observed.TrySetResult(message), stop.Token);
    using var peer = await server.AcceptTcpClientAsync(deadline.Token);
    var stream = peer.GetStream();
    byte[] request = new byte[12];
    await stream.ReadExactlyAsync(request, deadline.Token);
    Check(System.Text.Encoding.ASCII.GetString(request) == "PLB-START-1\n");
    if (response != "")
    {
        await stream.WriteAsync(System.Text.Encoding.ASCII.GetBytes(response), deadline.Token);
        Check((await observed.Task.WaitAsync(deadline.Token)).Contains(expected));
    }
    stop.Cancel();
    await client.WaitAsync(deadline.Token);
    byte[] release = new byte[1];
    int count = await stream.ReadAsync(release, deadline.Token);
    if (response == "A" || response == "") Check(count == 1 && release[0] == 'D');
    else Check(count == 0);
}
await CheckMacRequest("A", MacRequest.Accepted);
await CheckMacRequest("B", "busy");
await CheckMacRequest("N", "password");
await CheckMacRequest("", "");
Console.WriteLine("Mac invitation, refusal, cancellation and release passed on loopback.");
var discovery = Tailscale.Parse("""
    {"BackendState":"Running","Peer":{
      "pc":{"HostName":"pc","Online":true,"OS":"windows","TailscaleIPs":["100.64.1.2"]},
      "mac":{"DNSName":"deck.example.","Online":true,"OS":"macOS","TailscaleIPs":["::1","100.64.1.3"]},
      "off":{"OS":"macOS","Online":false,"TailscaleIPs":["100.64.1.4"]},
      "phone":{"OS":"iOS","Online":true,"TailscaleIPs":["100.64.1.5"]},
      "invalid":{"OS":"macOS","Online":true,"TailscaleIPs":["192.168.1.1"]}}}
    """);
Check(discovery.Computers is [{Name: "deck", Address: "100.64.1.3", IsMac: true}, {Name: "pc", IsMac: false}]);
Check(Tailscale.Parse("""{"BackendState":"Stopped"}""").Computers.Length == 0);
Check(Tailscale.Parse("""{"BackendState":"Running"}""").Message != null);
if (args.Contains("--tailscale"))
{
    var actual = await Tailscale.Discover();
    Console.WriteLine($"Live Tailscale discovery: {actual.Computers.Length} online computers. {actual.Message}");
}
var fake = new Fake();
var app = new Controller(fake);
void Expect(Phase phase, string action)
{
    Console.WriteLine($"{app.State.Heading} / {app.State.Action}");
    Check(app.State.Phase == phase && app.State.Action == action);
}

Expect(Phase.Idle, "&Connect");
app.Connect(discovery.Computers[1]);
Check(fake.Starts == 0);
app.Connect(discovery.Computers[0]);
Check(fake.Target == discovery.Computers[0]);
app.Connect();
Expect(Phase.Starting, "&Cancel");
Check(fake.Starts == 1);
var stopped = app.Stop();
fake.Send(new(Address: "late"));
app.Connect();
Expect(Phase.Stopping, "Disconnecting…");
Check(fake.Starts == 1 && fake.Stop.IsCancellationRequested && !stopped.IsCompleted);
fake.Exit.SetResult();
await stopped;
Expect(Phase.Idle, "&Connect");
app.Connect();
fake.Exit.SetCanceled();
await app.Completion;
Expect(Phase.Idle, "&Connect");

app.Connect();
fake.Send(new(Address: "local"));
Expect(Phase.Waiting, "&Disconnect");
var connected = new Update(Address: "local", Peer: "peer");
fake.Send(connected);
Expect(Phase.Connected, "&Disconnect");
fake.Send(connected with { Decks = [new("deck", "deck-ip")], Local = [new("rb", "rb-ip")] });
Expect(Phase.Linked, "&Disconnect");
fake.Send(connected);
Check(!app.State.Details.Contains("deck"));
fake.Send(new(Address: "local"));
Expect(Phase.Reconnecting, "&Disconnect");
fake.Send(connected);
Expect(Phase.Connected, "&Disconnect");
fake.Exit.SetResult();
await app.Completion;
Expect(Phase.Failed, "&Retry");
app.Connect();
fake.Send(new(Error: "busy adapter"));
fake.Exit.SetResult();
await app.Completion;
Check(app.State.Hint == "busy adapter");
app.Connect();
fake.Send(connected);
stopped = app.Stop();
fake.Exit.SetResult();
await stopped;
Check(app.State == Status.Idle);
app.Connect();
var quitting = app.StopForQuit();
Check(!quitting.IsCompleted);
fake.Exit.SetException(new IOException("Cleanup failed"));
Check(await quitting == "Cleanup failed");
Check(await app.StopForQuit() == null); // No new shutdown failure.
app.Connect();
stopped = app.Stop();
quitting = app.StopForQuit();
fake.Exit.SetException(new IOException("Disconnect failed"));
await stopped;
Check(await quitting == "Disconnect failed");
var pc = HostList.Demo.Computers[1];
var ethernet = PortList.Demo.Ports[0];
var options = new DeckOptions(ethernet.Id, true);
var connection = new Connection(true, pc.Address);
Check(connection.Problem(HostList.Demo, PortList.Demo) == null);
Check(connection.Problem(new([]), PortList.Demo) != null);
Check(connection.Problem(HostList.Demo, new([ethernet, ethernet with { Id = Guid.NewGuid() }])) != null);
Check((connection with { Port = Guid.NewGuid() }).Problem(HostList.Demo, PortList.Demo) != null);
Check(PythonWorker.Arguments("id", pc, options).SequenceEqual([
    "decks", "--to", pc.Address, "--interface", ethernet.Id.ToString("B"), "--dhcp", "auto", "--tray", "id"]));
Check(PythonWorker.Arguments("id", HostList.Demo.Computers[0], new(null)).SequenceEqual([
    "decks", "--to", "100.64.0.2", "--tray", "id"]));
Check(PythonWorker.Arguments("id", null, null).SequenceEqual(["rekordbox", "--tray", "id"]));
app.ResetSelection();
app.Connect(null, options);
app.Connect(pc, new(null, true));
Check(app.State.Phase == Phase.Idle);
app.Connect(pc, options);
Check(fake.Target == pc && fake.Options == options);
fake.Send(new(Stage: "Opening Ethernet"));
Check(app.State.Hint == "Opening Ethernet");
fake.Send(new(Address: "local"));
Check(app.State.Hint.Contains(pc.Name) && app.State.Hint.Contains("rekordbox"));
fake.Send(connected);
Check(app.State.Details == "rekordbox peer");
stopped = app.Stop();
fake.Exit.SetResult();
await stopped;
Console.WriteLine("Controller checks passed.");

using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
string marker = "";
bool waiting = false;
System.Diagnostics.Process LaunchOffline(string id) => LaunchChild(id, false);
System.Diagnostics.Process LaunchChild(string id, bool failCleanup, bool wired = false)
{
    marker = Path.Combine(AppContext.BaseDirectory, id + ".closed");
    var info = new System.Diagnostics.ProcessStartInfo(Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.Windows), "pyw.exe"))
    {
        WorkingDirectory = AppContext.BaseDirectory,
        UseShellExecute = true,
        ArgumentList = { "-3", "-I", Path.Combine(AppContext.BaseDirectory, "offline.py") }
    };
    foreach (var argument in PythonWorker.Arguments(id, wired ? pc : null, wired ? options : null))
        info.ArgumentList.Add(argument);
    if (failCleanup) info.ArgumentList.Insert(3, "--fail-cleanup");
    return System.Diagnostics.Process.Start(info)!;
}
await PythonWorker.RunSession(LaunchOffline, update =>
{
    Console.WriteLine(update);
    if (update.Address != null)
    {
        waiting = true;
        timeout.Cancel();
    }
}, timeout.Token);
Check(waiting && File.Exists(marker));
File.Delete(marker);
Console.WriteLine("Python pipe and cleanup passed.");

foreach (bool duringSetup in new[] { true, false })
{
    using var stopDecks = new CancellationTokenSource(TimeSpan.FromSeconds(12));
    bool observed = false;
    await PythonWorker.RunSession(id => LaunchChild(id, false, true), u =>
    {
        if (duringSetup ? u.Stage?.StartsWith("Checking") == true : u.Peer == pc.Address)
        {
            if (!duringSetup) Check(u.Ethernet == "Ethernet" && u.Serving == false && u.Delay == 27);
            observed = true;
            stopDecks.Cancel();
        }
    }, stopDecks.Token, wired: true);
    Check(observed && File.Exists(marker));
    File.Delete(marker);
}
Console.WriteLine("Decks setup cancellation, status and cleanup passed.");

using var delayed = new CancellationTokenSource();
await PythonWorker.RunSession(id =>
{
    delayed.Cancel();
    return LaunchOffline(id);
}, _ => throw new Exception("Late report"), delayed.Token);
Check(!File.Exists(marker));
Console.WriteLine("Late launcher after cancellation passed.");

using var startup = new CancellationTokenSource(TimeSpan.FromSeconds(10));
bool configuring = false;
try
{
    await PythonWorker.RunSession(id => LaunchChild(id, true), update =>
    {
        Check(update.Address == null);
        if (update.Log == "Configuring fake adapter")
        {
            configuring = true;
            startup.Cancel();
        }
    }, startup.Token);
    throw new Exception("Cleanup failure was ignored.");
}
catch (IOException ex) when (ex.Message.Contains("firewall rule"))
{
    Check(configuring && File.Exists(marker));
    File.Delete(marker);
    Console.WriteLine("Cleanup failure during startup cancellation passed.");
}

try
{
    await PythonWorker.RunSession(_ => throw new System.ComponentModel.Win32Exception(1223),
        _ => throw new Exception(), CancellationToken.None);
    throw new Exception("UAC refusal was ignored.");
}
catch (OperationCanceledException) { Console.WriteLine("Simulated UAC refusal passed."); }

if (args.Contains("--ports"))
{
    var physical = await PortList.Discover();
    if (physical.Message != null) throw new IOException(physical.Message);
    foreach (var port in physical.Ports)
    {
        Check(port.Id != Guid.Empty);
        Console.WriteLine($"Physical Ethernet port {port.Name}, active={port.Active}");
    }
}

if (args.Contains("--ui"))
{
    var thread = new Thread(() =>
    {
        Application.ThreadException += (_, e) =>
        {
            Console.Error.WriteLine(e.Exception);
            Environment.ExitCode = 1;
            Application.ExitThread();
        };
        Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
        Application.EnableVisualStyles();
        using var tray = new Tray(true);
        using var timer = new System.Windows.Forms.Timer { Interval = 100 };
        var seen = new HashSet<string>();
        bool rendered = false;
        bool testingDecks = false;
        int ticks = 0;
        timer.Tick += (_, _) =>
        {
            Check(++ticks < 400);
            var items = tray.Menu.Items;
            string heading = items[0].Text!;
            if (seen.Add(heading)) Console.WriteLine(heading);
            if (ticks == 1)
            {
                var path = Path.Combine(Environment.GetFolderPath(
                    Environment.SpecialFolder.LocalApplicationData), "ProLinkTray", "notify");
                var original = File.GetLastWriteTimeUtc(path);
                items[6].PerformClick();
                var panel = tray.Window!;
                Check(panel.Alerts.IsChecked == false);
                Click(panel.Alerts);
                Check(File.GetLastWriteTimeUtc(path) == original);
                panel.Close();
                items[6].PerformClick();
                panel = tray.Window!;
                Check(panel.Alerts.IsChecked == true);
                Click(panel.Alerts);
                Check(File.GetLastWriteTimeUtc(path) == original);
                Console.WriteLine("Demo preference isolation passed.");
                items[7].PerformClick();
                Check(tray.Window == panel && panel.Activity.IsVisible);
                panel.Search.Text = "simulation";
                Check(panel.Output.Text.Contains("Simulation"));
                panel.Search.Clear();
                Click(panel.GeneralTab);
                Check(panel.General.IsVisible);
                Check(panel.Computers.Items.Count == 2);
                Check(panel.ComputerGroup.IsVisible);
                if (args.Contains("--render")) Render(panel, "hosts");
                var submenu = (ToolStripMenuItem)items[5];
                Check(submenu.DropDownItems[0].Enabled && !submenu.DropDownItems[1].Enabled);
                Check(panel.RolePicker.SelectedIndex == 1);
                panel.RolePicker.IsDropDownOpen = true;
                panel.UpdateLayout();
                Check(panel.RolePicker.IsDropDownOpen);
                panel.RolePicker.SelectedIndex = 0;
                panel.RolePicker.IsDropDownOpen = false;
                Check(panel.DeckSettings.IsVisible && !panel.Primary.IsEnabled && !panel.ComputerGroup.IsVisible);
                Check(submenu.DropDownItems[1].Enabled && panel.LibraryPicker.Items.Count == 3);
                panel.LibraryPicker.SelectedIndex = 2;
                Check(panel.Primary.IsEnabled && !panel.AutomaticDhcp.IsEnabled);
                panel.PortPicker.SelectedIndex = 2;
                Check(!panel.Primary.IsEnabled);
                panel.PortPicker.SelectedIndex = 1;
                Check(panel.Primary.IsEnabled && panel.AutomaticDhcp.IsEnabled);
                Click(panel.AutomaticDhcp);
                panel.PortPicker.SelectedIndex = 0;
                Check(panel.AutomaticDhcp.IsChecked == false);
                panel.PortPicker.SelectedIndex = 1;
                if (args.Contains("--render")) Render(panel, "decks");
                panel.RolePicker.SelectedIndex = 1;
                Check(panel.ComputerGroup.IsVisible && !submenu.DropDownItems[1].Enabled);
                panel.UpdateLayout();
                var host = panel.Computers.ItemContainerGenerator.ContainerFromIndex(0);
                var button = FindConnectButton(host);
                Check(button != null);
                Click(button!);
                Check(!panel.ComputerGroup.IsVisible);
            }
            if (testingDecks && heading.EndsWith("Linked"))
            {
                var panel = tray.Window!;
                Check(panel.Facts.Items.Count == 8);
                Check(panel.AutomaticDhcp.IsChecked == true);
                if (args.Contains("--render")) Render(panel, "wired-link");
                Console.WriteLine("Decks demo reached Linked with Windows library.");
                items[9].PerformClick();
                timer.Stop();
            }
            if (heading.EndsWith("Linked") && !rendered)
            {
                var panel = tray.Window!;
                Check(panel.Facts.Items.Count == 6);
                Check(panel.Heading.Text == "Linked");
                rendered = true;
                if (args.Contains("--render"))
                {
                    Click(panel.Appearance);
                    Render(panel, "light");
                    Click(panel.Appearance);
                    Render(panel, "dark");
                    Click(panel.ActivityTab);
                    Render(panel, "activity");
                    Click(panel.GeneralTab);
                }
            }
            if (heading.EndsWith("Reconnecting…")) Check(tray.Window!.Facts.Items.Count == 1);
            if (heading.EndsWith("Bridge stopped"))
            {
                Check(seen.Count == 7);
                var panel = tray.Window!;
                panel.RolePicker.SelectedIndex = 0;
                Check(panel.Primary.IsEnabled && panel.LibraryPicker.SelectedIndex == 2);
                Click(panel.AutomaticDhcp);
                testingDecks = true;
                Click(panel.Primary);
                Check(!panel.RolePicker.IsEnabled && panel.Primary.IsEnabled);
            }
        };
        timer.Start();
        Application.Run(tray);
        Console.WriteLine("Tray demo and quit passed.");
    });
    thread.SetApartmentState(ApartmentState.STA);
    thread.Start();
    Check(thread.Join(30000));
}

static System.Windows.Controls.Button? FindConnectButton(System.Windows.DependencyObject parent)
{
    if (parent is System.Windows.Controls.Button button && button.IsVisible) return button;
    for (int i = 0; i < System.Windows.Media.VisualTreeHelper.GetChildrenCount(parent); i++)
    {
        var result = FindConnectButton(System.Windows.Media.VisualTreeHelper.GetChild(parent, i));
        if (result != null) return result;
    }
    return null;
}
static void Click(System.Windows.Controls.Primitives.ButtonBase control)
{
    var peer = System.Windows.Automation.Peers.UIElementAutomationPeer.CreatePeerForElement(control)!;
    if (peer is System.Windows.Automation.Provider.IToggleProvider toggle) toggle.Toggle();
    else control.RaiseEvent(new System.Windows.RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent));
}

static void Render(Dashboard panel, string name)
{
    panel.UpdateLayout();
    var root = (System.Windows.FrameworkElement)panel.Content;
    var bitmap = new System.Windows.Media.Imaging.RenderTargetBitmap(
        (int)root.ActualWidth, (int)root.ActualHeight, 96, 96, System.Windows.Media.PixelFormats.Pbgra32);
    bitmap.Render(root);
    var encoder = new System.Windows.Media.Imaging.PngBitmapEncoder();
    encoder.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(bitmap));
    using var file = File.Create(Path.Combine(AppContext.BaseDirectory, name + ".png"));
    encoder.Save(file);
}

sealed class Fake : IWorker
{
    public Computer? Target;
    public DeckOptions? Options;
    public int Starts;
    public TaskCompletionSource Exit = null!;
    public CancellationToken Stop;
    public Action<Update> Send = null!;
    public Task Run(Action<Update> report, CancellationToken stop, Computer? target, DeckOptions? decks)
    {
        Target = target;
        Options = decks;
        Starts++;
        Stop = stop;
        Send = report;
        Exit = new();
        return Exit.Task;
    }
}
