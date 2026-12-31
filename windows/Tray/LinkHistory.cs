namespace ProLink;

enum Health { Good, Fair, Poor }

record LinkStep(DateTimeOffset Time, bool Dropped, long? Speed, long? Delay, double? Loss)
{
    public Health Quality => Dropped || Delay > 200 || Loss > .03 ? Health.Poor :
        Delay > 100 || Loss > .01 ? Health.Fair : Health.Good;

    public static string Rate(long speed) => speed < 20_000 ? "Idle" :
        speed < 1_000_000 ? $"{speed / 1000} KB/s" : $"{speed / 1_000_000d:F1} MB/s";
    public static string Lost(double loss) => loss == 0 ? "no loss" :
        loss < .001 ? "under 0.1% lost" : $"{loss * 100:F1}% lost";
    public string Details => Dropped ? "Connection dropped" : string.Join(", ", new[] {
        Speed is long speed ? Rate(speed) : null, Delay is long delay ? $"{delay} ms" : null,
        Loss is double loss ? Lost(loss) : null
    }.Where(s => s != null));

    public LinkStep Merge(LinkStep next) => Dropped || next.Dropped ? new(Time, true, null, null, null) :
        new(Time, false, Max(Speed, next.Speed), Max(Delay, next.Delay), Max(Loss, next.Loss));

    static T? Max<T>(T? a, T? b) where T : struct, IComparable<T> =>
        a.HasValue && (!b.HasValue || a.Value.CompareTo(b.Value) > 0) ? a : b;
}

// One tray owns the history even when its settings window is closed.
sealed class LinkHistory
{
    public const int Count = 100;
    static long Bucket(DateTimeOffset time) => time.ToUnixTimeSeconds() / 3;
    readonly Dictionary<string, Queue<LinkStep>> samples = new();
    readonly HashSet<string> connected = [];
    string? lastPeer;
    public string[] Computers { get; private set; } = [];
    public DateTimeOffset? LiveTime { get; private set; }
    public LinkStep Latest(string ip) => samples[ip].Last();

    public void Update(Update? report, DateTimeOffset now)
    {
        if (report?.Address == null)
        {
            connected.Clear();
            lastPeer = null;
            LiveTime = null;
            return;
        }
        LiveTime = now;
        lastPeer = report.Peer ?? lastPeer;
        LibraryLink[] links = report.Links ?? (lastPeer == null ? [] :
            [new(lastPeer, report.Peer != null, report.Delay, Speed: report.LinkSpeed ?? report.Speed, Loss: report.Loss)]);
        foreach (var link in links)
        {
            if (link.Up) connected.Add(link.Address);
            if (!connected.Contains(link.Address)) continue;
            if (!samples.TryGetValue(link.Address, out var queue)) samples[link.Address] = queue = new();
            var step = link.Up ? new LinkStep(now, false, link.Speed, link.Delay, link.Loss) :
                new LinkStep(now, true, null, null, null);
            queue.Enqueue(step);
            while (queue.Count > 1 && Bucket(queue.Peek().Time) <= Bucket(now) - Count) queue.Dequeue();
        }
        var shown = links.Select(l => l.Address).Where(samples.ContainsKey).ToArray();
        if (shown.Length > 0) Computers = shown;
        foreach (var ip in samples.Keys.Where(ip => !Computers.Contains(ip) &&
                     Bucket(Latest(ip).Time) <= Bucket(now) - Count).ToArray()) samples.Remove(ip);
    }

    public void SeedDemo(string peer, DateTimeOffset now)
    {
        for (int i = 99; i > 0; i--)
        {
            double peak = Math.Max(0, Math.Sin(i * .23)) * (0.62 + 0.15 * Math.Cos(i * .4));
            long speed = (long)(8000 + 540000 * peak + (i * 17 % 11) * 2800);
            long delay = 35 + i * 17 % 12 + (i is > 22 and < 32 ? 93 : i == 78 ? 153 : 0);
            Update(new(Address: "Demo", Peer: i is 54 or 55 ? null : peer, Speed: speed, Delay: delay,
                Loss: i is > 69 and < 74 ? .04 : .001), now.AddSeconds(-3 * i));
        }
    }

    public LinkStep?[] Steps(string ip)
    {
        long end = Bucket(LiveTime ?? Latest(ip).Time);
        var steps = new LinkStep?[Count];
        foreach (var step in samples[ip])
        {
            long index = Count - 1 + Bucket(step.Time) - end;
            if (index >= 0 && index < Count) steps[index] = steps[index]?.Merge(step) ?? step;
        }
        return steps;
    }
}
