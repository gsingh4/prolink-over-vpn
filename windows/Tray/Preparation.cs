using System.Text;
using System.Text.Json;
using System.Threading.Channels;

namespace ProLink;

record PreparationStatus(int Id, int Ready, int[] Missing, string State);
record TrackEntry(string Path, string Title);
record Playlist(string Name, TrackEntry[] Tracks)
{
    public static Playlist Read(string path)
    {
        using var input = File.OpenRead(path);
        if (input.Length >= 10 << 20) throw new InvalidDataException("Split this playlist into smaller ones in rekordbox.");
        byte[] data = new byte[input.Length];
        input.ReadExactly(data);
        string text;
        try { text = new UTF8Encoding(false, true).GetString(data); }
        catch (DecoderFallbackException) { text = Encoding.Latin1.GetString(data); }
        return Parse(Path.GetFileNameWithoutExtension(path), text);
    }

    public static Playlist Parse(string name, string text)
    {
        var tracks = new List<TrackEntry>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        using var lines = new StringReader(text.TrimStart('\uFEFF'));
        string? title = null;
        while (lines.ReadLine() is string raw)
        {
            string path = raw.Trim();
            if (path.StartsWith("#EXTINF:", StringComparison.Ordinal))
            {
                int comma = path.IndexOf(',');
                title = comma >= 0 ? path[(comma + 1)..].Trim() : null;
            }
            if (path.Length == 0 || path.StartsWith('#')) continue;
            if (path.StartsWith("file://", StringComparison.OrdinalIgnoreCase) &&
                Uri.TryCreate(path, UriKind.Absolute, out var uri))
                path = Uri.UnescapeDataString(uri.AbsolutePath);
            // Preserve Unix paths exactly. File URLs may prefix drive letters with a slash.
            string drive = path.TrimStart('/');
            if (drive.Length > 2 && char.IsAsciiLetter(drive[0]) && drive[1] == ':' && drive[2] is '/' or '\\')
                path = "/" + char.ToUpperInvariant(drive[0]) + drive[1..].Replace('\\', '/');
            if (seen.Add(path))
                tracks.Add(new(path, string.IsNullOrEmpty(title) ? Path.GetFileNameWithoutExtension(path) : title));
            title = null;
        }
        if (tracks.Count == 0) throw new InvalidDataException("There are no tracks in this playlist.");
        if (!tracks.Any(t => t.Path.StartsWith('/')))
            throw new InvalidDataException("Export a playlist with absolute file paths from rekordbox.");
        if (tracks.Count > 10000) throw new InvalidDataException("Split this playlist into smaller ones in rekordbox.");
        return new(name, tracks.ToArray());
    }
}

// The selection lives for the lifetime of the tray. Removal is never replayed on reconnect.
sealed class Preparation
{
    Channel<byte[]>? commands;
    public Playlist? List { get; private set; }
    public int Id { get; private set; }
    static byte[] Message(Playlist? list, bool remove, int id) => Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new {
        Id = id, Paths = list?.Tracks.Select(t => t.Path).ToArray() ?? [], Remove = remove
    }) + "\n");

    public void Choose(Playlist? list, bool remove = false)
    {
        byte[] data = Message(list, remove, Id + 1);
        if (data.Length > 9 << 20) throw new InvalidDataException("Split this playlist into smaller ones in rekordbox.");
        if (commands != null && !commands.Writer.TryWrite(data))
            throw new IOException("Wait for the bridge to finish reading the previous playlist.");
        List = list;
        Id++;
    }

    public async Task Send(Stream pipe, CancellationToken stop)
    {
        var queue = commands = Channel.CreateBounded<byte[]>(2);
        try
        {
            if (List != null) await pipe.WriteAsync(Message(List, false, Id), stop);
            await foreach (var data in queue.Reader.ReadAllAsync(stop))
                await pipe.WriteAsync(data, stop);
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException or OperationCanceledException) { }
        finally { commands = null; }
    }
}
