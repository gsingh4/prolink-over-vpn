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
    public bool Notify { get; private set; }
    public AppearanceMode Mode { get; private set; }

    public void Load()
    {
        if (folder == null) return;
        Notify = File.Exists(Path.Combine(folder, "notify"));
        var path = Path.Combine(folder, "appearance");
        if (File.Exists(path) && Enum.TryParse<AppearanceMode>(File.ReadAllText(path), out var value)
            && Enum.IsDefined(value)) Mode = value;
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
    readonly Action toggle;
    readonly Queue<string> lines;
    readonly string title;
    string? address;
    Phase phase;

    internal Dashboard(Preferences preferences, Action toggle, Queue<string> lines, string prefix)
    {
        this.preferences = preferences;
        this.toggle = toggle;
        this.lines = lines;
        title = prefix + "ProLink Bridge";
        InitializeComponent();
        Height = Math.Min(Height, SystemParameters.WorkArea.Height - 20);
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
    internal event Action<Computer>? Chosen;
    HostList hosts = HostList.Loading;
    Update? lastSample;

    internal void ShowComputers(HostList list)
    {
        hosts = list;
        HostHint.Text = list.Message ?? (list.Computers.Any(c => c.IsMac)
            ? "Click Connect beside a Mac to start from Windows. Allow this PC in the Mac’s General settings first."
            : "No decks Mac online. Windows computers can share a library.");
        Computers.ItemsSource = list.Computers;
        Sample(lastSample);
    }

    void RefreshHosts(object sender, RoutedEventArgs e) => RefreshRequested?.Invoke();
    void ClickName(object sender, MouseButtonEventArgs e) => ChooseHost(sender, e);
    void ChooseHost(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: Computer { IsMac: true } computer }) Chosen?.Invoke(computer);
    }
    internal void StatusChanged(Status status)
    {
        phase = status.Phase;
        ComputerGroup.Visibility = phase is Phase.Idle or Phase.Failed ? Visibility.Visible : Visibility.Collapsed;
        if (phase == Phase.Starting) General.ScrollToTop();
        Heading.Text = status.Heading;
        Hint.Text = status.Hint;
        Primary.Content = phase == Phase.Idle ? "_Listen only" : status.Action.Replace('&', '_');
        Primary.IsEnabled = phase != Phase.Stopping;
        Primary.IsDefault = phase is Phase.Idle or Phase.Failed;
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
        address = update?.Address;
        CopyAddress.Visibility = address == null ? Visibility.Collapsed : Visibility.Visible;
        var rows = new List<Fact>();
        if (update?.Peer is string peer)
        {
            foreach (var d in update.Decks ?? []) rows.Add(new(d.Name, d.Address, "\uE958  "));
            foreach (var d in update.Local ?? []) rows.Add(new(d.Name, d.Address, "\uE7F8  "));
            var name = hosts.Computers.FirstOrDefault(c => c.Address == peer)?.Name;
            rows.Add(new(name == null ? "Decks Mac" : $"Decks Mac · {name}", peer));
            if (update.Speed is long speed) rows.Add(new("Speed", Bytes(speed) + "/s"));
            if (update.Sent is long sent && update.Received is long received)
                rows.Add(new("Transferred", $"{Bytes(sent)} sent  ·  {Bytes(received)} received"));
        }
        if (address != null) rows.Add(new("This PC on Tailscale", address));
        if (Facts.ItemsSource is not List<Fact> prior || !prior.SequenceEqual(rows)) Facts.ItemsSource = rows;
    }

    internal void SelectPage(bool activity)
    {
        Title = $"{title} — {(activity ? "Activity" : "General")}";
        GeneralTab.Tag = activity ? "" : "active";
        ActivityTab.Tag = activity ? "active" : "";
        General.Visibility = activity ? Visibility.Collapsed : Visibility.Visible;
        Activity.Visibility = activity ? Visibility.Visible : Visibility.Collapsed;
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
            SelectPage(Activity.Visibility != Visibility.Visible);
            e.Handled = true;
        }
    }

    void OpenGeneral(object sender, RoutedEventArgs e) => SelectPage(false);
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
