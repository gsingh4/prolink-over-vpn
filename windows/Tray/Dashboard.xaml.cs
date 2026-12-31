using System.Text.Json;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using Brush = System.Windows.Media.Brush;
using Brushes = System.Windows.Media.Brushes;
using Clipboard = System.Windows.Clipboard;
using MessageBox = System.Windows.MessageBox;

namespace ProLink;

enum AppearanceMode { System, Light, Dark }

sealed class Preferences(bool demo)
{
    readonly string? folder = demo ? null : Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ProLinkTray");
    public bool IsDemo => demo;
    public bool ChartHidden { get; private set; }
    public void SetChartHidden(bool hidden)
    {
        if (folder != null)
        {
            Directory.CreateDirectory(folder);
            string path = Path.Combine(folder, "hide-networking");
            if (hidden) File.WriteAllText(path, "");
            else File.Delete(path);
        }
        ChartHidden = hidden;
    }

    public bool Notify { get; private set; }
    public AppearanceMode Mode { get; private set; }

    public Connection Connection { get; private set; } = new();
    public bool AutoDhcp { get; set; }

    public void SetConnection(Connection next)
    {
        if (Connection == next) return;
        if (Connection.Decks != next.Decks || Connection.Port != next.Port) AutoDhcp = false;
        Connection = next;
        if (folder == null) return;
        Directory.CreateDirectory(folder);
        File.WriteAllText(Path.Combine(folder, "connection.json"), JsonSerializer.Serialize(next));
    }

    public void Load()
    {
        if (folder == null) return;
        ChartHidden = File.Exists(Path.Combine(folder, "hide-networking"));
        Notify = File.Exists(Path.Combine(folder, "notify"));
        var path = Path.Combine(folder, "appearance");
        if (File.Exists(path) && Enum.TryParse<AppearanceMode>(File.ReadAllText(path), out var value)
            && Enum.IsDefined(value)) Mode = value;
        var file = Path.Combine(folder, "connection.json");
        if (File.Exists(file)) Connection = JsonSerializer.Deserialize<Connection>(File.ReadAllText(file)) ?? new();
    }

    public void SetAlerts(bool enabled)
    {
        if (folder != null)
        {
            Directory.CreateDirectory(folder);
            string file = Path.Combine(folder, "notify");
            if (enabled) File.WriteAllText(file, "");
            else File.Delete(file);
        }
        Notify = enabled;
    }

    public void SetMode(AppearanceMode mode)
    {
        if (folder != null)
        {
            Directory.CreateDirectory(folder);
            File.WriteAllText(Path.Combine(folder, "appearance"), mode.ToString());
        }
        Mode = mode;
    }
}

partial class Dashboard : Window
{
    readonly Preferences preferences;
    readonly SetHistory history;
    readonly Preparation preparation;
    readonly LinkHistory links;
    string? chosenLink;
    bool choosingLink;
    int revision = -1;
    readonly Action toggle;
    readonly Queue<string> lines;
    readonly string title;
    string? address;
    Phase phase;

    internal Dashboard(Preferences preferences, Action toggle, Queue<string> lines, string prefix, SetHistory history, Preparation preparation, LinkHistory links)
    {
        this.preferences = preferences;
        this.history = history;
        this.preparation = preparation;
        this.links = links;
        this.toggle = toggle;
        this.lines = lines;
        title = prefix + "ProLink Bridge";
        InitializeComponent();
        Height = Math.Min(Height, SystemParameters.WorkArea.Height - 20);
        RolePicker.SelectedIndex = preferences.Connection.Decks ? 0 : 1;
        RolePicker.SelectionChanged += (_, _) => {
            if (!syncing) Configured?.Invoke(preferences.Connection with { Decks = RolePicker.SelectedIndex == 0, AllowedNode = null });
        };
        AllowStart.SelectionChanged += (_, _) => {
            if (!syncing && AllowStart.SelectedItem is Choice<string?> peer)
                Configured?.Invoke(preferences.Connection with { AllowedNode = peer.Value });
        };
        Computers.SelectionChanged += (_, _) => {
            if (!syncing && !preferences.Connection.Decks)
                Configured?.Invoke(preferences.Connection with { DeckComputer = (Computers.SelectedItem as ComputerOption)?.Address });
        };
        LibraryPicker.SelectionChanged += (_, _) => {
            if (!syncing && LibraryPicker.SelectedItem is Choice<string?> library)
                Configured?.Invoke(preferences.Connection with {
                    Library = library.Value, Second = library.Value == preferences.Connection.Second ? null : preferences.Connection.Second
                });
        };
        SecondPicker.SelectionChanged += (_, _) => {
            if (!syncing && SecondPicker.SelectedItem is Choice<string?> library)
                Configured?.Invoke(preferences.Connection with { Second = library.Value });
        };
        void SaveReadAhead(object sender, RoutedEventArgs e)
        {
            if (!syncing) Configured?.Invoke(preferences.Connection with { ReadAhead = ReadAhead.IsChecked == true });
        }
        ReadAhead.Checked += SaveReadAhead;
        ReadAhead.Unchecked += SaveReadAhead;
        PortPicker.SelectionChanged += (_, _) => {
            if (!syncing && PortPicker.SelectedItem is Choice<Guid?> port)
                Configured?.Invoke(preferences.Connection with { Port = port.Value });
        };
        AutomaticDhcp.Checked += (_, _) => preferences.AutoDhcp = true;
        AutomaticDhcp.Unchecked += (_, _) => preferences.AutoDhcp = false;
        Alerts.IsChecked = preferences.Notify;
        Alerts.Checked += SaveAlerts;
        Alerts.Unchecked += SaveAlerts;
        SourceInitialized += (_, _) => ApplyTheme();
        SystemEvents.UserPreferenceChanged += OnPreferencesChanged;
        Closed += (_, _) => SystemEvents.UserPreferenceChanged -= OnPreferencesChanged;
        PreviewKeyDown += KeysPressed;
        ApplyTheme();
        SelectPage(false);
    }

    void OnPreferencesChanged(object sender, UserPreferenceChangedEventArgs e)
    {
        if (preferences.Mode == AppearanceMode.System) Dispatcher.InvokeAsync(ApplyTheme);
    }

    [DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);

    internal void ApplyTheme()
    {
        bool dark = preferences.Mode == AppearanceMode.Dark ||
            (preferences.Mode == AppearanceMode.System && Registry.GetValue(
                @"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
                "AppsUseLightTheme", 1) is 0);
        var handle = new WindowInteropHelper(this).Handle;
        int flag = dark ? 1 : 0;
        if (handle != IntPtr.Zero) DwmSetWindowAttribute(handle, 20, ref flag, sizeof(int));
        void Paint(string name, string day, string night)
        {
            var brush = (Brush)new System.Windows.Media.BrushConverter().ConvertFromString(dark ? night : day)!;
            brush.Freeze();
            Resources[name] = brush;
        }
        Paint("Page", "#F7F7F8", "#262626");
        Paint("Toolbar", "#EFEFF0", "#292929");
        Paint("Card", "#F1F1F2", "#2C2C2C");
        Paint("Edge", "#DDDDDF", "#444444");
        Paint("Ink", "#202124", "#F3F3F3");
        Paint("Muted", "#626267", "#BABABD");
        Paint("Selected", "#DFDFE1", "#434345");
        Paint("Hover", "#E5E5E7", "#505054");
        Paint("ButtonFill", "#FFFFFF", "#404042");
        Paint("TrackFill", "#96969B", "#67676C");
        Paint("Blue", "#0075E8", "#1688FC");
        Paint("Green", "#29BD54", "#33D25F");
        Paint("ChartGood", "#37816A", "#5FA088");
        Paint("ChartFair", "#B98B3A", "#D3B16C");
        Paint("ChartPoor", "#C64F4B", "#F47D77");
        Paint("ChartDelay", "#377EB7", "#8FC1E3");
        Chart.InvalidateVisual();
        Paint("Orange", "#E87B00", "#FF9F0A");
        Appearance.Content = preferences.Mode.ToString();
        DrawSymbol();
    }

    void DrawSymbol()
    {
        bool ready = phase == Phase.Linked;
        bool warning = phase is Phase.Failed or Phase.Reconnecting;
        Brush ink = (Brush)Resources[warning ? "Orange" : ready ? "Green" : phase == Phase.Idle ? "Muted" : "Blue"];
        LeftRing.Stroke = RightRing.Stroke = ink;
        LeftRing.Fill = !warning && phase != Phase.Idle ? ink : Brushes.Transparent;
        RightRing.Fill = Join.Fill = ready ? ink : Brushes.Transparent;
        Warning.Stroke = warning ? ink : Brushes.Transparent;
    }

    internal event Action? RefreshRequested;
    HostList hosts = HostList.Loading;
    Update? lastSample;
    internal event Action<Connection>? Configured;
    PortList ports = PortList.Loading;
    bool syncing;
    Connection? activeSelection;

    internal void ShowPorts(PortList list)
    {
        ports = list;
        SyncChoices();
    }

    record Choice<T>(string Label, T Value)
    {
        public override string ToString() => Label;
    }

    record ComputerOption(string Name, string Detail, string Address);

    void SyncChoices()
    {
        var selection = activeSelection ?? preferences.Connection;
        bool editable = phase is Phase.Idle or Phase.Failed;
        RoleGroup.IsEnabled = editable;
        ComputerGroup.Visibility = editable && !selection.Decks ? Visibility.Visible : Visibility.Collapsed;
        DeckSettings.Visibility = selection.Decks ? Visibility.Visible : Visibility.Collapsed;
        string? problem = selection.Problem(hosts, ports);
        Primary.IsEnabled = phase != Phase.Stopping && (!editable || problem == null);
        syncing = true;
        try
        {
            AllowStart.IsEnabled = editable;
            var approved = hosts.Computers.Where(c => c.NodeId != null)
                .Select(c => new Choice<string?>($"{c.Name}  ·  {c.Address}", c.NodeId)).ToList();
            approved.Insert(0, new("Off", null));
            if (selection.AllowedNode != null && selection.Approved(hosts) == null)
                approved.Add(new("Computer unavailable", selection.AllowedNode));
            AllowStart.ItemsSource = approved;
            AllowStart.SelectedItem = approved.First(c => c.Value == selection.AllowedNode);
            if (!selection.Decks)
            {
                var choices = hosts.Computers.Select(c => new ComputerOption(c.Name, c.Address, c.Address)).ToList();
                choices.Add(new("Any computer", "Accept an incoming connection over Tailscale", Connection.AnyComputer));
                if (Computers.ItemsSource is not List<ComputerOption> previous || !choices.SequenceEqual(previous))
                    Computers.ItemsSource = choices;
                Computers.SelectedIndex = choices.FindIndex(c => c.Address == selection.DeckComputer);
                HostHint.Text = hosts.Message ?? "Online on Tailscale";
                return;
            }
            var libraries = hosts.Computers.Select(c => new Choice<string?>(
                $"{c.Name}  ·  {c.Address}", c.Address)).ToList();
            libraries.Insert(0, new("Choose a computer…", null));
            if (selection.Library != null && selection.Target(hosts) == null)
                libraries.Add(new(selection.Library, selection.Library));
            LibraryPicker.ItemsSource = libraries;
            LibraryPicker.SelectedItem = libraries.First(c => c.Value == selection.Library);

            var others = libraries.Where(c => c.Value != null && c.Value != selection.Library).ToList();
            others.Insert(0, new("None", null));
            if (selection.Second != null && !others.Any(c => c.Value == selection.Second))
                others.Add(new(selection.Second, selection.Second));
            SecondPicker.ItemsSource = others;
            SecondPicker.SelectedItem = others.First(c => c.Value == selection.Second);
            SecondPicker.IsEnabled = selection.Library != null || selection.Second != null;
            ReadAhead.IsChecked = selection.ReadAhead;

            var adapters = ports.Ports.Select(p => new Choice<Guid?>(
                p.Active ? p.Name : $"{p.Name} (unplugged)", p.Id)).ToList();
            adapters.Insert(0, new("Automatic", null));
            var selected = ports.Ports.FirstOrDefault(p => p.Id == selection.Port);
            if (selection.Port != null && selected == null) adapters.Add(new("Unavailable", selection.Port));
            PortPicker.ItemsSource = adapters;
            PortPicker.SelectedItem = adapters.First(c => c.Value == selection.Port);
            AutomaticDhcp.IsEnabled = selected?.Active == true;
            AutomaticDhcp.IsChecked = preferences.AutoDhcp;
            NetworkHint.Text = editable && problem != null ? problem :
                selected?.Active == true ? "Use DHCP only on a dedicated deck switch without a router." :
                "Select a specific Ethernet port to enable DHCP on a dedicated deck switch.";
        }
        finally { syncing = false; }
    }

    internal void ShowComputers(HostList list)
    {
        hosts = list;
        SyncChoices();
        Sample(lastSample);
    }

    void RefreshHosts(object sender, RoutedEventArgs e) => RefreshRequested?.Invoke();
    internal void StatusChanged(Status status, Connection? active = null)
    {
        activeSelection = active;
        phase = status.Phase;
        SyncChoices();
        if (phase == Phase.Starting) General.ScrollToTop();
        Heading.Text = status.Heading;
        Hint.Text = status.Hint;
        Primary.Content = status.Action.Replace('&', '_');
        Primary.IsDefault = General.IsVisible && phase is Phase.Idle or Phase.Failed;
        DrawSymbol();
    }

    record Fact(string Label, string Value, string Icon = "");
    static string Bytes(long n) => n switch
    {
        >= 1073741824 => $"{n / 1073741824d:0.##} GB",
        >= 1048576 => $"{n / 1048576d:0.##} MB",
        >= 1024 => $"{n / 1024d:0.#} KB",
        _ => $"{n} B"
    };

    internal void Sample(Update? update)
    {
        lastSample = update;
        RefreshChart();
        if (PreparePage.Visibility == Visibility.Visible) RefreshPreparation();
        if (SetPage.Visibility == Visibility.Visible) RefreshSet();
        address = update?.Address;
        CopyAddress.Visibility = address == null ? Visibility.Collapsed : Visibility.Visible;
        var rows = new List<Fact>();
        if (update?.Links != null)
        {
            foreach (var link in update.Links)
            {
                var library = hosts.Computers.FirstOrDefault(c => c.Address == link.Address)?.Name ?? link.Address;
                string detail = link.Delay == null ? "Connected" : $"{link.Delay} ms";
                if (link.Loss is double share) detail += $" · {LinkStep.Lost(share)}";
                rows.Add(new(library, !link.Up ? "Waiting…" : detail));
            }
        }
        if (update?.Peer is string peer)
        {
            foreach (var d in update.Decks ?? []) rows.Add(new(d.Name, d.Address, "\uE958  "));
            foreach (var d in update.Local ?? []) rows.Add(new(d.Name, d.Address, "\uE7F8  "));
            var name = hosts.Computers.FirstOrDefault(c => c.Address == peer)?.Name;
            string role = preferences.Connection.Decks ? "rekordbox" : "Decks";
            if (update.Links == null) rows.Add(new(name == null ? role : $"{role} · {name}", peer));
            if (update.Links == null)
            {
                if (update.Delay is long delay) rows.Add(new("Delay", $"{delay} ms"));
                rows.Add(new("Loss", update.Loss is double loss ? LinkStep.Lost(loss) : "Measuring…"));
            }
            if (update.LinkSpeed is long rate) rows.Add(new("Speed", LinkStep.Rate(rate)));
            else if (update.Speed is long speed) rows.Add(new("Speed", Bytes(speed) + "/s"));
            if (update.Sent is long sent && update.Received is long received)
                rows.Add(new("Transferred", $"{Bytes(sent)} sent  ·  {Bytes(received)} received"));
        }
        if (update?.Reads is long reads) rows.Add(new("Read-ahead", $"{update.Hits} of {reads} reads answered"));
        if (update?.Ethernet is string port)
            rows.Add(new("Ethernet", update.Serving == true ? $"{port} · DHCP running" : port));
        if (address != null) rows.Add(new("This computer on Tailscale", address));
        if (Facts.ItemsSource is not List<Fact> prior || !prior.SequenceEqual(rows)) Facts.ItemsSource = rows;
    }

    void ToggleChart(object sender, RoutedEventArgs e)
    {
        try { preferences.SetChartHidden(!preferences.ChartHidden); }
        catch (Exception ex) { MessageBox.Show(this, ex.Message, "Could not save chart preference"); }
        RefreshChart();
    }

    void PickLink(object sender, System.Windows.Controls.SelectionChangedEventArgs e)
    {
        if (choosingLink || LinkPicker.SelectedItem is not Choice<string> item) return;
        chosenLink = item.Value;
        RefreshChart();
    }

    void RefreshChart()
    {
        var computers = links.Computers;
        Networking.Visibility = computers.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (computers.Length == 0) return;
        bool open = !preferences.ChartHidden;
        Chevron.Text = open ? "\uE70D" : "\uE76C";
        Chart.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        LinkPicker.Visibility = open && computers.Length > 1 ? Visibility.Visible : Visibility.Collapsed;
        if (!open) return;
        var ip = chosenLink != null && computers.Contains(chosenLink) ? chosenLink : computers[0];
        if (computers.Length > 1)
        {
            var choices = computers.Select(address => new Choice<string>(
                hosts.Computers.FirstOrDefault(c => c.Address == address)?.Name ?? address, address)).ToArray();
            choosingLink = true;
            if (LinkPicker.ItemsSource is not Choice<string>[] prior || !prior.SequenceEqual(choices))
                LinkPicker.ItemsSource = choices;
            LinkPicker.SelectedIndex = Array.IndexOf(computers, ip);
            choosingLink = false;
        }
        Chart.Show(links.Steps(ip), links.LiveTime == null ? null : links.Latest(ip));
    }

    internal void SelectSet()
    {
        Primary.IsDefault = false;
        Title = $"{title} — Set";
        GeneralTab.Tag = ActivityTab.Tag = PrepareTab.Tag = "";
        PreparePage.Visibility = Visibility.Collapsed;
        SetTab.Tag = "active";
        General.Visibility = Activity.Visibility = Visibility.Collapsed;
        SetPage.Visibility = Visibility.Visible;
        RefreshSet();
    }

    void RefreshSet()
    {
        var players = lastSample?.Players ?? [];
        if (Players.ItemsSource is not Player[] prior || !prior.SequenceEqual(players)) Players.ItemsSource = players;
        HistoryNotice.Text = history.Problem ?? "";
        if (revision == history.Revision) return;
        revision = history.Revision;
        var selected = (SetPicker.SelectedItem as DjSet)?.First.Id;
        var sets = history.Sets();
        SetPicker.ItemsSource = sets;
        SetPicker.SelectedItem = sets.FirstOrDefault(s => s.First.Id == selected) ?? sets.FirstOrDefault();
        SetPicker.Visibility = SetActions.Visibility = sets.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        EmptyHistory.Visibility = sets.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    void ChooseSet(object sender, System.Windows.Controls.SelectionChangedEventArgs e) =>
        Tracklist.Text = (SetPicker.SelectedItem as DjSet)?.Tracklist ?? "";

    void DeleteSet(object sender, RoutedEventArgs e)
    {
        if (SetPicker.SelectedItem is DjSet set && MessageBox.Show(this,
            $"Delete the tracklist for {set}? This cannot be undone.", "Delete tracklist",
            MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) == MessageBoxResult.Yes)
        {
            history.Remove(set);
            RefreshSet();
        }
    }

    void CopySet(object sender, RoutedEventArgs e) => Copy(Tracklist.Text);

    void ExportSet(object sender, RoutedEventArgs e)
    {
        if (SetPicker.SelectedItem is not DjSet set) return;
        var dialog = new Microsoft.Win32.SaveFileDialog {
            FileName = $"Set {set.First.Started.ToLocalTime():yyyy-MM-dd}.txt", Filter = "Text file|*.txt"
        };
        if (dialog.ShowDialog(this) != true) return;
        try { File.WriteAllText(dialog.FileName, set.Tracklist); }
        catch (Exception ex) { MessageBox.Show(this, ex.Message, "Could not export tracklist"); }
    }

    internal void SelectPage(bool activity)
    {
        PrepareTab.Tag = SetTab.Tag = "";
        PreparePage.Visibility = SetPage.Visibility = Visibility.Collapsed;
        Title = $"{title} — {(activity ? "Activity" : "General")}";
        GeneralTab.Tag = activity ? "" : "active";
        ActivityTab.Tag = activity ? "active" : "";
        General.Visibility = activity ? Visibility.Collapsed : Visibility.Visible;
        Activity.Visibility = activity ? Visibility.Visible : Visibility.Collapsed;
        Primary.IsDefault = !activity && phase is Phase.Idle or Phase.Failed;
        if (activity) RefreshLog();
    }

    internal void RefreshLog()
    {
        if (Activity.Visibility != Visibility.Visible) return;
        var matches = lines.Where(l => l.Contains(Search.Text, StringComparison.OrdinalIgnoreCase)).ToArray();
        Count.Text = $"{matches.Length} of {lines.Count} entries";
        bool follow = Output.VerticalOffset >= Output.ExtentHeight - Output.ViewportHeight - 1;
        int start = Output.SelectionStart, length = Output.SelectionLength;
        double offset = Output.VerticalOffset;
        Output.Text = string.Join(Environment.NewLine, matches);
        Output.Select(Math.Min(start, Output.Text.Length), length);
        if (follow && length == 0) Output.ScrollToEnd();
        else Output.ScrollToVerticalOffset(offset);
    }

    void KeysPressed(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (e.Key == Key.Escape) Close();
        if (Keyboard.Modifiers != ModifierKeys.Control) return;
        if (e.Key == Key.F)
        {
            SelectPage(true);
            Search.Focus();
            Search.SelectAll();
            e.Handled = true;
        }
        if (e.Key == Key.Tab)
        {
            if (General.Visibility == Visibility.Visible) SelectSet();
            else if (SetPage.Visibility == Visibility.Visible) SelectPrepare();
            else SelectPage(PreparePage.Visibility == Visibility.Visible);
            e.Handled = true;
        }
    }

    void SelectPrepare()
    {
        Primary.IsDefault = false;
        Title = $"{title} — Prepare";
        GeneralTab.Tag = ActivityTab.Tag = SetTab.Tag = "";
        PrepareTab.Tag = "active";
        General.Visibility = Activity.Visibility = SetPage.Visibility = Visibility.Collapsed;
        PreparePage.Visibility = Visibility.Visible;
        RefreshPreparation();
    }

    void RefreshPreparation()
    {
        var choice = preferences.Connection;
        var list = preparation.List;
        var status = lastSample?.Preparation;
        var current = status?.Id == preparation.Id ? status : null;
        var count = list?.Tracks.Length ?? 0;
        var missing = current?.Missing ?? [];
        var ready = current?.Ready ?? 0;
        bool selected = choice.Decks && list != null;
        PlaylistActions.Visibility = Storage.Visibility = choice.Decks ? Visibility.Visible : Visibility.Collapsed;
        PlaylistName.Visibility = ClosePlaylist.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
        PlaylistName.Text = list?.Name ?? "";
        PrepareHeading.Text = !selected ? "Prepare a playlist" : $"{ready} of {count} {(count == 1 ? "track" : "tracks")} ready";
        PrepareHint.Text = !choice.Decks ? "Choose a playlist on the computer wired to the decks." :
            !selected ? "Copy tracks here before a set so they load faster and can keep playing if the link drops. Export an M3U8 playlist from rekordbox and bring it to this computer." :
            preferences.IsDemo && current == null ? "Demo only. Connect to a library outside Demo to copy tracks." :
            !choice.ReadAhead ? "Turn on Load tracks ahead in General, then connect." :
            lastSample?.Address == null ? "Connect to start." :
            current?.State switch
            {
                "full" => "There isn’t enough space. Free up space and choose the playlist again.",
                "error" => "Couldn’t save the tracks. Check storage and choose the playlist again.",
                "done" => missing.Length > 0 ? "rekordbox couldn’t open the tracks listed below." : "All tracks are ready to load from this computer.",
                "saving" => "Saving a track on this computer…",
                "offline" => "Waiting for the library to reconnect.",
                _ when lastSample.Peer == null => "Waiting for the other computer.",
                "waiting" => lastSample.Links?.Length > 1 ? "Load a track from each library on a deck to search both." : "Load any track from rekordbox on a deck to start.",
                "fetching" => "Stay connected. Tracks on the decks go first.",
                _ => "Sending playlist…"
            };
        PrepareProgress.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
        PrepareProgress.Maximum = Math.Max(count, 1);
        PrepareProgress.Value = ready + missing.Length;
        MissingGroup.Visibility = selected && missing.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (selected && missing.Length > 0)
        {
            var titles = missing.Where(i => i >= 0 && i < count).Select(i => list!.Tracks[i].Title).ToArray();
            if (MissingTracks.ItemsSource is not string[] old || !old.SequenceEqual(titles)) MissingTracks.ItemsSource = titles;
        }
        RemoveTracks.IsEnabled = status != null && current?.State != "removing";
        RemovalHint.Text = current?.State switch
        {
            "removing" => "Removing tracks…",
            "removed" => "Prepared tracks removed.",
            "error" when !selected => "Couldn’t remove all tracks. Try again.",
            _ => status == null ? "Connect with Load tracks ahead on to remove tracks." : ""
        };
        RemovalHint.Visibility = RemovalHint.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    void ChooseList(object sender, RoutedEventArgs e)
    {
        var picker = new Microsoft.Win32.OpenFileDialog { Filter = "rekordbox playlist|*.m3u8;*.m3u" };
        if (picker.ShowDialog(this) == true) ChangeList(picker.FileName);
    }

    void CloseList(object sender, RoutedEventArgs e) => ChangeList(null);

    void ClearCache(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(this, "Remove all prepared tracks from this computer? Originals stay on the rekordbox computer.",
            "Remove prepared tracks", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) == MessageBoxResult.Yes)
            ChangeList(null, true);
    }

    internal void ChangeList(string? path, bool remove = false)
    {
        try
        {
            preparation.Choose(path == null ? null : Playlist.Read(path), remove);
            RefreshPreparation();
        }
        catch (Exception ex) { MessageBox.Show(this, ex.Message, "Prepare playlist"); }
    }

    void OpenPrepare(object sender, RoutedEventArgs e) => SelectPrepare();
    void OpenGeneral(object sender, RoutedEventArgs e) => SelectPage(false);
    void OpenSet(object sender, RoutedEventArgs e) => SelectSet();
    void OpenActivity(object sender, RoutedEventArgs e) => SelectPage(true);
    void PerformAction(object sender, RoutedEventArgs e) => toggle();
    void Filter(object sender, RoutedEventArgs e) => RefreshLog();
    void CopyIP(object sender, RoutedEventArgs e) => Copy(address);
    void CopyLog(object sender, RoutedEventArgs e) => Copy(string.Join(Environment.NewLine, lines));

    void Copy(string? text)
    {
        if (string.IsNullOrEmpty(text)) return;
        try { Clipboard.SetText(text); }
        catch (ExternalException ex) { MessageBox.Show(this, ex.Message, "Clipboard busy"); }
    }

    void SaveAlerts(object sender, RoutedEventArgs e)
    {
        if (Alerts.IsChecked == preferences.Notify) return;
        try { preferences.SetAlerts(Alerts.IsChecked == true); }
        catch (Exception ex)
        {
            Alerts.IsChecked = preferences.Notify;
            MessageBox.Show(this, ex.Message, "Could not save notifications");
        }
    }

    void NextTheme(object sender, RoutedEventArgs e)
    {
        try
        {
            preferences.SetMode(preferences.Mode switch
            {
                AppearanceMode.System => AppearanceMode.Light,
                AppearanceMode.Light => AppearanceMode.Dark,
                _ => AppearanceMode.System
            });
            ApplyTheme();
        }
        catch (Exception ex) { MessageBox.Show(this, ex.Message, "Could not change appearance"); }
    }
}
