using System.Net;
using System.Net.Sockets;
using ProLink;

static void Check(bool condition, [System.Runtime.CompilerServices.CallerArgumentExpression("condition")] string? expression = null)
{
    if (!condition) throw new Exception($"Check failed: {expression}");
}

static async Task CheckPeerRequest(string response, string expected)
{
    using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    using var stop = new CancellationTokenSource();
    using var server = new TcpListener(IPAddress.Loopback, 0);
    server.Start();
    var observed = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    var client = PeerRequest.Run(IPAddress.Loopback, (IPEndPoint)server.LocalEndpoint,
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
static async Task ExerciseStarts(bool library)
{
    using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(6));
    using var stop = new CancellationTokenSource();
    using var listener = new TcpListener(IPAddress.Loopback, 0);
    listener.Start();
    var status = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    var client = PeerRequest.Run(IPAddress.Loopback, (IPEndPoint)listener.LocalEndpoint,
        message => status.TrySetResult(message), stop.Token, startLibrary: library);
    using var server = await listener.AcceptTcpClientAsync(deadline.Token);
    var fake = new Fake();
    var controller = new Controller(fake);
    RemoteSession? owned = null;
    var serve = RequestListener.Serve(server.GetStream(), wired =>
    {
        Check(wired == !library);
        var response = controller.Accept(HostList.Demo.Computers[0], wired ? new(null) : null);
        owned = response.Session;
        return Task.FromResult(response);
    });
    Check(await status.Task.WaitAsync(deadline.Token) == PeerRequest.Accepted);
    Check(fake.Incoming && fake.Starts == 1 && (fake.Options == null) == library);
    Check(controller.Accept(HostList.Demo.Computers[1], null).Reply == 'B');
    stop.Cancel();
    await Task.WhenAll(client, serve).WaitAsync(deadline.Token);
    Check(fake.Stop.IsCancellationRequested);
    fake.Exit.SetResult();
    await controller.Completion;
    controller.Connect(HostList.Demo.Computers[1]);
    owned!.Release();
    Check(!fake.Stop.IsCancellationRequested && !fake.Incoming);
    var done = controller.Stop();
    fake.Exit.SetResult();
    await done;
}
static async Task CheckControlLoss()
{
    using var limit = new CancellationTokenSource(TimeSpan.FromSeconds(4));
    using var server = new TcpListener(IPAddress.Loopback, 0);
    server.Start();
    using var client = new TcpClient();
    await client.ConnectAsync((IPEndPoint)server.LocalEndpoint, limit.Token);
    using var peer = await server.AcceptTcpClientAsync(limit.Token);
    bool released = false;
    var session = new RemoteSession(Task.Delay(Timeout.Infinite, limit.Token), () => released = true);
    var listen = RequestListener.Serve(peer.GetStream(), _ => Task.FromResult(new StartResult('A', session)));
    var stream = client.GetStream();
    await stream.WriteAsync("PLB-START-1\n"u8.ToArray(), limit.Token);
    byte[] reply = new byte[1];
    await stream.ReadExactlyAsync(reply, limit.Token);
    Check(reply[0] == 'A');
    client.Close();
    await listen.WaitAsync(limit.Token);
    Check(!released);
    limit.Cancel();
}

await CheckControlLoss();
await ExerciseStarts(false);
await ExerciseStarts(true);
await CheckPeerRequest("R", "same role");
await CheckPeerRequest("A", PeerRequest.Accepted);
await CheckPeerRequest("B", "busy");
await CheckPeerRequest("N", "permissions");
await CheckPeerRequest("", "");
Console.WriteLine("Peer invitation, refusal, cancellation and release passed on loopback.");
var discovery = Tailscale.Parse("""
    {"BackendState":"Running","TailscaleIPs":["fd7a::1","100.64.1.10"],"Peer":{
      "pc":{"ID":"pc-id","HostName":"pc","Online":true,"OS":"windows","TailscaleIPs":["100.64.1.2"]},
      "mac":{"DNSName":"deck.example.","Online":true,"OS":"macOS","TailscaleIPs":["::1","100.64.1.3"]},
      "off":{"OS":"macOS","Online":false,"TailscaleIPs":["100.64.1.4"]},
      "phone":{"OS":"iOS","Online":true,"TailscaleIPs":["100.64.1.5"]},
      "invalid":{"OS":"macOS","Online":true,"TailscaleIPs":["192.168.1.1"]}}}
    """);
Check(discovery.LocalAddress == "100.64.1.10");
var permit = new Connection(AllowedNode: "pc-id");
Check(permit.Approved(discovery) == discovery.Computers[1]);
Check(permit.Approved(new([discovery.Computers[1] with { NodeId = "new-id" }])) == null);
Check(new Connection().Approved(discovery) == null);
Check(discovery.Computers is [{Name: "deck", Address: "100.64.1.3", NodeId: null}, {Name: "pc", NodeId: "pc-id"}]);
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
var incoming = new Fake();
var receiver = new Controller(incoming);
receiver.Connect(discovery.Computers[1]);
Check(incoming.Target == discovery.Computers[1]);
incoming.Send(new(Address: "local"));
Check(receiver.State.Hint == PeerRequest.Requesting);
var done = receiver.Stop();
incoming.Exit.SetResult();
await done;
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
var selected = new Connection(DeckComputer: pc.Address);
Check(selected.Target(HostList.Demo) == pc && selected.Problem(HostList.Demo, PortList.Demo) == null);
Check(selected.Problem(new([]), PortList.Demo) != null);
Check(new Connection().Problem(HostList.Demo, PortList.Demo) != null);
Check(new Connection(DeckComputer: Connection.AnyComputer).Problem(new([]), PortList.Demo) == null);
foreach (var computer in HostList.Demo.Computers)
    Check(PythonWorker.Arguments("id", computer, null).SequenceEqual(
        ["rekordbox", "--from-computer", computer.Address, "--tray", "id"]));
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
var pair = connection with { Second = HostList.Demo.Computers[0].Address, ReadAhead = true };
Check(pair.Problem(HostList.Demo, PortList.Demo) == null);
Check(pair.Problem(new([pc]), PortList.Demo) != null);
Check((pair with { Second = pc.Address }).Problem(HostList.Demo, PortList.Demo) != null);
Check(PythonWorker.Arguments("id", pc, new(null, false, pair.Second, true)).SequenceEqual(
    ["decks", "--to", pc.Address, "--also", "100.64.0.2", "--read-ahead", "--tray", "id"]));
Console.WriteLine("Controller checks passed.");

static void CheckLinkHistory()
{
    var history = new LinkHistory();
    var start = DateTimeOffset.FromUnixTimeSeconds(3000);
    Update One(long delay = 100, double loss = .01) => new(Address: "local", Peer: "one", Delay: delay, Loss: loss, LinkSpeed: 1000);
    var down = new Update(Address: "local");
    history.Update(down, start);
    Check(history.Computers.Length == 0);
    history.Update(One(), start);
    Check(history.Latest("one").Quality == Health.Good);
    history.Update(One(200, .03), start.AddSeconds(1));
    Check(history.Latest("one").Quality == Health.Fair);
    history.Update(One(201), start.AddSeconds(2));
    Check(history.Steps("one")[^1] is { Delay: 201, Loss: .03, Quality: Health.Poor });
    history.Update(One(30, .031), start.AddSeconds(3));
    Check(history.Latest("one").Quality == Health.Poor);
    history.Update(down, start.AddSeconds(4));
    history.Update(One(), start.AddSeconds(5));
    Check(history.Steps("one")[^1] is { Dropped: true, Delay: null, Loss: null, Speed: null });
    history.Update(One(), start.AddSeconds(6));
    Check(history.Steps("one")[^2]!.Details == "Connection dropped");
    history.Update(null, start.AddSeconds(20));
    Check(history.Steps("one")[^1]!.Quality == Health.Good);
    history.Update(down, start.AddSeconds(30));
    Check(history.Steps("one")[^1] == null && history.Steps("one")[^9]!.Quality == Health.Good);
    for (int i = 31; i <= 400; i++) history.Update(One(), start.AddSeconds(i));
    var steps = history.Steps("one");
    Check(steps.Length == 100 && steps.All(s => s?.Quality == Health.Good));
    history.Update(new(Address: "local", Links: [new("one", false), new("two", true, 40, Speed: 1200000, Loss: 0)]), start.AddSeconds(401));
    Check(history.Computers.SequenceEqual(["one", "two"]));
    Check(history.Latest("one").Dropped && history.Latest("two").Quality == Health.Good);
    Check(history.Latest("two").Details.Contains("40 ms, no loss"));
    Console.WriteLine("Link history thresholds, gaps, freeze, expiry and independent libraries passed.");
}

CheckLinkHistory();

var savedPath = Path.Combine(Path.GetTempPath(), $"prolink-history-{Guid.NewGuid():N}.json");
try
{
    var history = new SetHistory(savedPath);
    var start = DateTimeOffset.UtcNow;
    var track = new Player(1, 50, 17, true, true, true);
    void Hear(int seconds, params Player[] players) =>
        history.Update(new(Peer: pc.Address, Players: players), true, start.AddSeconds(seconds));
    for (int i = 0; i < 30; ++i) Hear(i, track);
    Check(history.Sets().Count == 0);
    Hear(30, track);
    Check(history.Sets().Single().Tracklist == "00:00 Unknown track\n");
    var muted = track with { Number = 2, Source = 18, OnAir = false, Title = "Cued" };
    for (int i = 31; i <= 65; ++i) Hear(i, track with { Artist = "Artist", Title = "Title" }, muted);
    Check(history.Sets().Single().Tracklist == "00:00 Artist – Title\n");
    history.Update(new(Address: "waiting"), true, start.AddSeconds(66));
    for (int i = 90; i <= 120; ++i) Hear(i, muted with { OnAir = true, Title = "Other" });
    history.Save();
    Check(new SetHistory(savedPath).Sets().Single().Tracklist == "00:00 Artist – Title\n01:30 Other\n");
    for (int i = 4000; i <= 4030; ++i) Hear(i, muted);
    Check(history.Sets().Count == 2);
    history.Remove(history.Sets()[0]);
    Hear(4031, muted);
    Check(new SetHistory(savedPath).Sets().Count == 1);
    Console.WriteLine("Set history timing, mixer, metadata, save, reload and removal passed.");
}
finally { File.Delete(savedPath); }

using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
string marker = "";
bool waiting = false;
System.Diagnostics.Process LaunchOffline(string id) => LaunchChild(id, false);
System.Diagnostics.Process LaunchChild(string id, bool failCleanup, bool wired = false, bool dual = false)
{
    marker = Path.Combine(AppContext.BaseDirectory, id + ".closed");
    var info = new System.Diagnostics.ProcessStartInfo(Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.Windows), "pyw.exe"))
    {
        WorkingDirectory = AppContext.BaseDirectory,
        UseShellExecute = true,
        ArgumentList = { "-3", "-I", Path.Combine(AppContext.BaseDirectory, "offline.py") }
    };
    foreach (var argument in PythonWorker.Arguments(id, wired ? pc : null, dual ? options with { Second = pair.Second, ReadAhead = true } : wired ? options : null))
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

var playlist = Playlist.Parse("Night", "\uFEFF#EXTM3U\r\n#EXTINF:100,Title\r\nc:\\Music\\A.wav\r\nfile:///C:/Music/A.wav\n/Volumes/Music/B.mp3\nrelative.mp3");
Check(playlist.Tracks is [{ Path: "/C:/Music/A.wav", Title: "Title" }, { Path: "/Volumes/Music/B.mp3", Title: "B" }, { Title: "relative" }]);
var preparation = new Preparation();
preparation.Choose(playlist);
using (var dualStop = new CancellationTokenSource(TimeSpan.FromSeconds(10)))
{
    bool received = false;
    await PythonWorker.RunSession(id => LaunchChild(id, false, true, true), update =>
    {
        if (update.Peer == null) return;
        Check(update.Links is [{ Up: true, Delay: 27 }, { Up: true }] && update.Links[1].Address == pair.Second);
        Check(update.Players is [{ Playing: true, Track: 33, Source: 17 }] && update.Reads == 0);
        if (update.Preparation?.Id != preparation.Id) return;
        Check(update.Preparation.State == "waiting");
        if (preparation.Id == 1)
        {
            preparation.Choose(new("Large", Enumerable.Range(0, 4000).Select(i =>
                new TrackEntry($"/Music/Track number {i}.wav", $"Track {i}")).ToArray()));
            return;
        }
        if (preparation.Id == 2)
        {
            preparation.Choose(null);
            return;
        }
        received = true;
        dualStop.Cancel();
    }, dualStop.Token, wired: true, plan: preparation);
    Check(received && File.Exists(marker));
    File.Delete(marker);
    Console.WriteLine("Two-library snapshot, read-ahead, live playlist replacement and close passed.");
}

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
                Check(panel.Computers.Items.Count == 3);
                Check(!panel.Primary.IsEnabled && (string)panel.Primary.Content == "_Connect");
                panel.Computers.SelectedIndex = 2;
                Check(panel.Primary.IsEnabled && panel.Hint.Text.StartsWith("Any computer"));
                panel.Computers.SelectedIndex = 1;
                Check(panel.Primary.IsEnabled && panel.Hint.Text.Contains("Studio"));
                panel.ShowComputers(new([HostList.Demo.Computers[0]]));
                Check(!panel.Primary.IsEnabled && panel.Computers.SelectedIndex == -1);
                panel.ShowComputers(HostList.Demo);
                Check(panel.Computers.SelectedIndex == 1);
                panel.Computers.SelectedIndex = 0;
                Check(panel.Primary.IsEnabled && panel.Hint.Text.Contains("Booth"));
                Check(panel.ComputerGroup.IsVisible);
                if (args.Contains("--render")) Render(panel, "hosts");
                var submenu = (ToolStripMenuItem)items[5];
                Check(submenu.DropDownItems[0].Enabled && submenu.DropDownItems[1].Enabled);
                Check(panel.AllowStart.Items.Count == 3 && panel.AllowStart.SelectedIndex == 0);
                panel.AllowStart.SelectedIndex = 2;
                Check(panel.StartHint.Text.Contains("Simulation"));
                Check(panel.RolePicker.SelectedIndex == 1);
                panel.RolePicker.IsDropDownOpen = true;
                panel.UpdateLayout();
                Check(panel.RolePicker.IsDropDownOpen);
                panel.RolePicker.SelectedIndex = 0;
                panel.RolePicker.IsDropDownOpen = false;
                Check(panel.AllowStart.SelectedIndex == 0);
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
                Check(panel.SecondPicker.Items.Count == 2 && panel.SecondPicker.SelectedIndex == 0);
                panel.SecondPicker.SelectedIndex = 1;
                Click(panel.ReadAhead);
                Check(panel.ReadAhead.IsChecked == true && panel.Primary.IsEnabled);
                Check(submenu.DropDownItems[0].Text!.Contains(" + "));
                if (args.Contains("--render")) Render(panel, "decks");
                panel.RolePicker.SelectedIndex = 1;
                Check(panel.ComputerGroup.IsVisible && submenu.DropDownItems[1].Enabled);
                panel.UpdateLayout();
                Check(panel.Computers.SelectedIndex == 0);
                Click(panel.Primary);
                Check(!panel.ComputerGroup.IsVisible);
            }
            if (testingDecks && heading.EndsWith("Linked"))
            {
                var panel = tray.Window!;
                Check(panel.SecondPicker.SelectedIndex == 1 && panel.ReadAhead.IsChecked == true);
                Check(panel.Facts.Items.Count == 8);
                Check(panel.LinkPicker.IsVisible && panel.LinkPicker.Items.Count == 2);
                panel.LinkPicker.SelectedIndex = 1;
                Check(panel.LinkPicker.SelectedIndex == 1);
                panel.LinkPicker.SelectedIndex = 0;
                Check(panel.AutomaticDhcp.IsChecked == true);
                if (args.Contains("--render")) Render(panel, "wired-link");
                Click(panel.SetTab);
                Check(panel.SetPage.IsVisible && panel.Players.Items.Count == 1);
                Check(((Player)panel.Players.Items[0]).Fetched == .74);
                if (args.Contains("--render")) Render(panel, "set");
                Console.WriteLine("Decks demo reached Linked with two libraries and a player.");
                Check(panel.Tracklist.Text.Contains("04:47 Demo – Northbound"));
                Check(panel.SetPicker.Items.Count == 1 && panel.SetActions.IsVisible);
                Click(panel.PrepareTab);
                panel.UpdateLayout();
                Check(panel.PreparePage.IsVisible);
                Check(panel.PlaylistActions.IsVisible);
                Check(!panel.SetPage.IsVisible);
                if (args.Contains("--render")) Render(panel, "prepare");
                var listFile = Path.GetTempFileName();
                try
                {
                    File.WriteAllText(listFile, "/Music/One.wav\n/Music/Two.wav\n/Music/Missing.wav");
                    panel.ChangeList(listFile);
                    panel.Sample(new Update(Address: "100.64.0.1", Peer: "100.64.0.2",
                        Preparation: new(1, 1, [2], "fetching")));
                    Check(panel.PrepareProgress.Value == 2 && panel.PrepareProgress.Maximum == 3);
                    Check(panel.MissingTracks.Items.Count == 1 && (string)panel.MissingTracks.Items[0] == "Missing");
                    Check(panel.RemoveTracks.IsEnabled);
                    Click(panel.ClosePlaylist);
                    Check(!panel.MissingGroup.IsVisible && !panel.PrepareProgress.IsVisible);
                }
                finally { File.Delete(listFile); }
                Click(panel.GeneralTab);
                Check(!panel.PreparePage.IsVisible);
                items[11].PerformClick();
                timer.Stop();
            }
            if (heading.EndsWith("Linked") && !rendered)
            {
                var panel = tray.Window!;
                Check(panel.Facts.Items.Count == 8);
                panel.UpdateLayout();
                Check(panel.Chart.IsVisible && !panel.LinkPicker.IsVisible);
                Click(panel.ToggleNetworking);
                Check(!panel.Chart.IsVisible);
                panel.Close();
                items[6].PerformClick();
                panel = tray.Window!;
                panel.UpdateLayout();
                Check(panel.Networking.IsVisible && !panel.Chart.IsVisible);
                Click(panel.ToggleNetworking);
                Check(panel.Chart.IsVisible);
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
        if (Environment.ExitCode == 0) Console.WriteLine("Tray demo and quit passed.");
    });
    thread.SetApartmentState(ApartmentState.STA);
    thread.Start();
    Check(thread.Join(50000));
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
    public bool Incoming;
    public int Starts;
    public TaskCompletionSource Exit = null!;
    public CancellationToken Stop;
    public Action<Update> Send = null!;
    public Task Run(Action<Update> report, CancellationToken stop, Computer? target, DeckOptions? decks, bool incoming = false)
    {
        Incoming = incoming;
        Target = target;
        Options = decks;
        Starts++;
        Stop = stop;
        Send = report;
        Exit = new();
        return Exit.Task;
    }
}
