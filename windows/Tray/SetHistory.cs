using System.Text.Json;

namespace ProLink;

record Player(int Number, uint Track, int Source, bool Rekordbox, bool Playing, bool OnAir,
              string? Title = null, string? Artist = null, double? Bpm = null, double? Fetched = null)
{
    public string Name => string.IsNullOrEmpty(Title) ? (Rekordbox ? "Unknown track" : "Track not from rekordbox")
        : string.IsNullOrEmpty(Artist) ? Title : $"{Artist} – {Title}";
    public string Display => $"{(Playing ? "▶" : "Ⅱ")}  {Number}    {Name}";
    public string Detail => string.Join("   ", new[] {
        OnAir ? "On air" : null, Fetched is double fraction ? $"{fraction:P0}" : null,
        Bpm is double tempo ? $"{tempo:F1} BPM" : null
    }.Where(part => part != null));
}

record Entry(Guid Id, DateTimeOffset Started, DateTimeOffset Ended, string Name);

record DjSet(List<Entry> Entries)
{
    public Entry First => Entries[0];
    public override string ToString() =>
        $"{First.Started.ToLocalTime():g}  ·  {Entries.Count} {(Entries.Count == 1 ? "track" : "tracks")}";
    public string Tracklist => string.Concat(Entries.Select(e =>
    {
        var t = e.Started - First.Started;
        string hours = t.TotalHours >= 1 ? $"{(int)t.TotalHours}:" : "";
        return $"{hours}{t.Minutes:00}:{t.Seconds:00} {e.Name}\n";
    }));
}

// Lives with the tray, including when the settings window is closed.
sealed class SetHistory
{
    sealed class Playing(Player player)
    {
        public readonly (uint, int, bool) Key = (player.Track, player.Source, player.Rekordbox);
        public DateTimeOffset? Start, Last;
        public double Heard, Missing;
        public Guid? Entry;
    }

    readonly string? path;
    readonly List<Entry> entries = [];
    readonly Dictionary<int, Playing> playing = [];
    string? computers, notice;
    DateTimeOffset? previous, onAir;
    DateTimeOffset saved;
    bool dirty;
    public string? Problem { get; private set; }
    public int Revision { get; private set; }

    public static SetHistory Demo()
    {
        var demo = new SetHistory(null);
        var start = DateTimeOffset.Now.AddMinutes(-18);
        foreach (var (seconds, title) in new[] {
            (0, "First Light"), (287, "Northbound"), (545, "Night Train"), (841, "After Hours")
        })
            demo.entries.Add(new(Guid.NewGuid(), start.AddSeconds(seconds), start.AddSeconds(seconds + 240), $"Demo – {title}"));
        return demo;
    }

    public SetHistory(string? file)
    {
        path = file;
        if (path == null || !File.Exists(path)) return;
        try
        {
            var data = JsonSerializer.Deserialize<Entry[]>(File.ReadAllText(path));
            if (data == null || data.Any(e => e == null || e.Name == null || e.Ended < e.Started))
                throw new JsonException();
            entries.AddRange(data.TakeLast(5000));
        }
        catch (JsonException)
        {
            try
            {
                var spare = path + "." + Guid.NewGuid().ToString("N") + ".unreadable";
                File.Move(path, spare);
                Problem = notice = $"Starting a new history. The original is in {spare}.";
            }
            catch (Exception ex) { path = null; Problem = $"History unavailable. {ex.Message}"; }
        }
        catch (Exception ex) { path = null; Problem = $"History unavailable. {ex.Message}"; }
    }

    public List<DjSet> Sets()
    {
        List<DjSet> sets = [];
        var end = DateTimeOffset.MinValue;
        foreach (var entry in entries.OrderBy(e => e.Started))
        {
            if (sets.Count == 0 || (entry.Started - end).TotalHours > 1) sets.Add(new([]));
            sets[^1].Entries.Add(entry);
            if (entry.Ended > end) end = entry.Ended;
        }
        sets.Reverse();
        return sets;
    }

    public void Update(Update? report, bool decks, DateTimeOffset now)
    {
        if (report?.Peer == null)
        {
            previous = null;
            if (report == null) { onAir = null; Save(); }
            return;
        }
        string peers = report.Links == null ? report.Peer :
            string.Join(",", report.Links.Select(link => link.Address).Order());
        string session = $"{decks}/{peers}";
        if (session != computers)
        {
            playing.Clear();
            previous = onAir = null;
            computers = session;
        }
        var elapsed = Math.Clamp((now - (previous ?? now)).TotalSeconds, 0, 2);
        previous = now;
        var players = report.Players ?? [];
        if (players.Any(p => p.OnAir)) onAir = now;
        bool mixer = onAir is { } seen && (now - seen).TotalHours <= 1;
        foreach (var number in playing.Keys.ToArray())
            if (!players.Any(p => p.Number == number) && (playing[number].Missing += elapsed) > 10)
                playing.Remove(number);

        bool added = false;
        foreach (var player in players)
        {
            if (!playing.TryGetValue(player.Number, out var state) ||
                state.Key != (player.Track, player.Source, player.Rekordbox) ||
                (state.Last is { } last && (now - last).TotalHours > 1))
                playing[player.Number] = state = new(player);
            state.Missing = 0;
            if (!player.Playing || mixer && !player.OnAir) continue;
            if (state.Start == null) state.Start = now;
            else state.Heard += elapsed;
            state.Last = now;
            if (state.Entry is Guid id)
            {
                int index = entries.FindLastIndex(e => e.Id == id);
                if (index < 0) continue; // Deleted while still playing.
                var item = entries[index];
                string name = player.Title == null ? item.Name : player.Name;
                if (name != item.Name) Revision++;
                entries[index] = item with { Ended = now > item.Ended ? now : item.Ended, Name = name };
                dirty = true;
            }
            else if (state.Heard >= 30)
            {
                var entry = new Entry(Guid.NewGuid(), state.Start.Value, now, player.Name);
                state.Entry = entry.Id;
                entries.Add(entry);
                if (entries.Count > 5000) entries.RemoveAt(0);
                Revision++;
                dirty = added = true;
            }
        }
        if (added || (now - saved).TotalSeconds >= 30) Save(now);
    }

    public void Remove(DjSet set)
    {
        var ids = set.Entries.Select(e => e.Id).ToHashSet();
        entries.RemoveAll(e => ids.Contains(e.Id));
        Revision++;
        dirty = true;
        Save();
    }

    public void Save(DateTimeOffset? now = null)
    {
        if (!dirty || path == null) return;
        saved = now ?? DateTimeOffset.UtcNow;
        string temp = path + ".tmp";
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllText(temp, JsonSerializer.Serialize(entries));
            File.Move(temp, path, true);
            dirty = false;
            Problem = notice;
        }
        catch (Exception ex) { Problem = $"Could not save history. {ex.Message}"; }
    }
}
