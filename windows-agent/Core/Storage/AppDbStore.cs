using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace CoreDeck.Agent.Core.Storage;

public sealed record DeckShortcutRecord(
    string Id,
    string Label,
    string Icon,
    string ActionType,
    string Payload,
    int SortOrder);

public sealed record NaraMemoryRecord(
    string Id,
    string TriggerPhrase,
    string ActionType,
    string ActionPayload,
    string Description,
    int UseCount,
    string CreatedAtUtc,
    string UpdatedAtUtc);

public sealed record NaraSuggestionRecord(
    string Signature,
    string SampleText,
    string ActionType,
    string ActionPayload,
    int Count,
    string LastUsedUtc);

/// <summary>
/// Non-secret local state store using SQLite WAL mode.
/// Credentials/secrets MUST NEVER be stored here — use DpapiSecretStore instead.
/// </summary>
public sealed class AppDbStore
{
    public string DbPath { get; }
    private readonly string _connectionString;

    public AppDbStore(string? dbPath = null)
    {
        DbPath = dbPath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "CoreDeck",
            "coredeck.db");

        var dir = Path.GetDirectoryName(DbPath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = DbPath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Shared
        }.ToString();

        InitializeSchema();
        SeedDefaultShortcutsIfEmpty();
    }

    private void InitializeSchema()
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;

            CREATE TABLE IF NOT EXISTS app_prefs (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL,
                updated_at_utc TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS deck_shortcuts (
                id TEXT PRIMARY KEY,
                label TEXT NOT NULL,
                icon TEXT NOT NULL,
                action_type TEXT NOT NULL,
                payload TEXT NOT NULL,
                sort_order INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS nara_memory (
                id TEXT PRIMARY KEY,
                trigger_phrase TEXT NOT NULL,
                action_type TEXT NOT NULL,
                action_payload TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                use_count INTEGER NOT NULL DEFAULT 0,
                created_at_utc TEXT NOT NULL,
                updated_at_utc TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS nara_command_freq (
                signature TEXT PRIMARY KEY,
                sample_text TEXT NOT NULL,
                action_type TEXT NOT NULL,
                action_payload TEXT NOT NULL,
                count INTEGER NOT NULL DEFAULT 1,
                last_used_utc TEXT NOT NULL
            );
            """;
        cmd.ExecuteNonQuery();
    }

    private void SeedDefaultShortcutsIfEmpty()
    {
        using var conn = OpenConnection();
        using var check = conn.CreateCommand();
        check.CommandText = "SELECT COUNT(1) FROM deck_shortcuts;";
        var count = Convert.ToInt32(check.ExecuteScalar());
        if (count > 0) return;

        var defaults = new[]
        {
            new DeckShortcutRecord("media_play", "Play / Pause", "play_arrow", "hotkey", JsonSerializer.Serialize(new[] { "MEDIA_PLAY_PAUSE" }), 1),
            new DeckShortcutRecord("media_prev", "Prev Track", "skip_previous", "hotkey", JsonSerializer.Serialize(new[] { "MEDIA_PREV" }), 2),
            new DeckShortcutRecord("media_next", "Next Track", "skip_next", "hotkey", JsonSerializer.Serialize(new[] { "MEDIA_NEXT" }), 3),
            new DeckShortcutRecord("show_desktop", "Desktop", "desktop_windows", "hotkey", JsonSerializer.Serialize(new[] { "WIN", "D" }), 4),
            new DeckShortcutRecord("snip_screen", "Snip Tool", "screenshot", "hotkey", JsonSerializer.Serialize(new[] { "WIN", "SHIFT", "S" }), 5),
            new DeckShortcutRecord("task_mgr", "Task Mgr", "memory", "hotkey", JsonSerializer.Serialize(new[] { "CTRL", "SHIFT", "ESC" }), 6),
        };

        foreach (var item in defaults)
        {
            UpsertShortcut(item);
        }
    }

    public SqliteConnection OpenConnection()
    {
        var conn = new SqliteConnection(_connectionString);
        conn.Open();
        return conn;
    }

    public string? GetPref(string key)
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT value FROM app_prefs WHERE key = $key;";
        cmd.Parameters.AddWithValue("$key", key);
        return cmd.ExecuteScalar()?.ToString();
    }

    public void SetPref(string key, string value)
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            INSERT INTO app_prefs (key, value, updated_at_utc)
            VALUES ($key, $val, $now)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at_utc = excluded.updated_at_utc;
            """;
        cmd.Parameters.AddWithValue("$key", key);
        cmd.Parameters.AddWithValue("$val", value);
        cmd.Parameters.AddWithValue("$now", DateTimeOffset.UtcNow.ToString("O"));
        cmd.ExecuteNonQuery();
    }

    public IReadOnlyList<DeckShortcutRecord> ListShortcuts()
    {
        var list = new List<DeckShortcutRecord>();
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT id, label, icon, action_type, payload, sort_order
            FROM deck_shortcuts
            ORDER BY sort_order ASC, label ASC;
            """;
        using var reader = cmd.ExecuteReader();
        while (reader.Read())
        {
            list.Add(new DeckShortcutRecord(
                reader.GetString(0),
                reader.GetString(1),
                reader.GetString(2),
                reader.GetString(3),
                reader.GetString(4),
                reader.GetInt32(5)));
        }
        return list;
    }

    public DeckShortcutRecord? GetShortcut(string id)
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT id, label, icon, action_type, payload, sort_order
            FROM deck_shortcuts
            WHERE id = $id;
            """;
        cmd.Parameters.AddWithValue("$id", id);
        using var reader = cmd.ExecuteReader();
        if (!reader.Read()) return null;
        return new DeckShortcutRecord(
            reader.GetString(0),
            reader.GetString(1),
            reader.GetString(2),
            reader.GetString(3),
            reader.GetString(4),
            reader.GetInt32(5));
    }

    public void UpsertShortcut(DeckShortcutRecord item)
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            INSERT INTO deck_shortcuts (id, label, icon, action_type, payload, sort_order)
            VALUES ($id, $label, $icon, $type, $payload, $order)
            ON CONFLICT(id) DO UPDATE SET
                label = excluded.label,
                icon = excluded.icon,
                action_type = excluded.action_type,
                payload = excluded.payload,
                sort_order = excluded.sort_order;
            """;
        cmd.Parameters.AddWithValue("$id", item.Id);
        cmd.Parameters.AddWithValue("$label", item.Label);
        cmd.Parameters.AddWithValue("$icon", item.Icon);
        cmd.Parameters.AddWithValue("$type", item.ActionType);
        cmd.Parameters.AddWithValue("$payload", item.Payload);
        cmd.Parameters.AddWithValue("$order", item.SortOrder);
        cmd.ExecuteNonQuery();
    }

    public bool DeleteShortcut(string id)
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "DELETE FROM deck_shortcuts WHERE id = $id;";
        cmd.Parameters.AddWithValue("$id", id);
        return cmd.ExecuteNonQuery() > 0;
    }

    // --- Nara Permanent Memory (Skills / Trigger -> Action) ---
    public IReadOnlyList<NaraMemoryRecord> ListNaraMemories()
    {
        var list = new List<NaraMemoryRecord>();
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT id, trigger_phrase, action_type, action_payload, description, use_count, created_at_utc, updated_at_utc
            FROM nara_memory
            ORDER BY use_count DESC, updated_at_utc DESC;
            """;
        using var reader = cmd.ExecuteReader();
        while (reader.Read())
        {
            list.Add(new NaraMemoryRecord(
                reader.GetString(0),
                reader.GetString(1),
                reader.GetString(2),
                reader.GetString(3),
                reader.GetString(4),
                reader.GetInt32(5),
                reader.GetString(6),
                reader.GetString(7)));
        }
        return list;
    }

    public NaraMemoryRecord? GetNaraMemory(string id)
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT id, trigger_phrase, action_type, action_payload, description, use_count, created_at_utc, updated_at_utc
            FROM nara_memory
            WHERE id = $id;
            """;
        cmd.Parameters.AddWithValue("$id", id);
        using var reader = cmd.ExecuteReader();
        if (!reader.Read()) return null;
        return new NaraMemoryRecord(
            reader.GetString(0),
            reader.GetString(1),
            reader.GetString(2),
            reader.GetString(3),
            reader.GetString(4),
            reader.GetInt32(5),
            reader.GetString(6),
            reader.GetString(7));
    }

    public NaraMemoryRecord UpsertNaraMemory(
        string? id,
        string triggerPhrase,
        string actionType,
        string actionPayload,
        string? description = null)
    {
        var now = DateTimeOffset.UtcNow.ToString("O");
        var cleanId = string.IsNullOrWhiteSpace(id) ? $"mem_{Guid.NewGuid():N}"[..16] : id.Trim();
        var cleanTrigger = triggerPhrase.Trim();
        var cleanType = string.IsNullOrWhiteSpace(actionType) ? "instruction" : actionType.Trim().ToLowerInvariant();
        var cleanPayload = actionPayload.Trim();
        var cleanDesc = (description ?? string.Empty).Trim();

        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            INSERT INTO nara_memory (id, trigger_phrase, action_type, action_payload, description, use_count, created_at_utc, updated_at_utc)
            VALUES ($id, $trigger, $type, $payload, $desc, 0, $now, $now)
            ON CONFLICT(id) DO UPDATE SET
                trigger_phrase = excluded.trigger_phrase,
                action_type = excluded.action_type,
                action_payload = excluded.action_payload,
                description = excluded.description,
                updated_at_utc = excluded.updated_at_utc;
            """;
        cmd.Parameters.AddWithValue("$id", cleanId);
        cmd.Parameters.AddWithValue("$trigger", cleanTrigger);
        cmd.Parameters.AddWithValue("$type", cleanType);
        cmd.Parameters.AddWithValue("$payload", cleanPayload);
        cmd.Parameters.AddWithValue("$desc", cleanDesc);
        cmd.Parameters.AddWithValue("$now", now);
        cmd.ExecuteNonQuery();

        return GetNaraMemory(cleanId)
            ?? new NaraMemoryRecord(cleanId, cleanTrigger, cleanType, cleanPayload, cleanDesc, 0, now, now);
    }

    public bool DeleteNaraMemory(string id)
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "DELETE FROM nara_memory WHERE id = $id;";
        cmd.Parameters.AddWithValue("$id", id);
        return cmd.ExecuteNonQuery() > 0;
    }

    public void IncrementNaraMemoryUse(string id)
    {
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "UPDATE nara_memory SET use_count = use_count + 1, updated_at_utc = $now WHERE id = $id;";
        cmd.Parameters.AddWithValue("$id", id);
        cmd.Parameters.AddWithValue("$now", DateTimeOffset.UtcNow.ToString("O"));
        cmd.ExecuteNonQuery();
    }

    public int ImportNaraMemories(IEnumerable<NaraMemoryRecord> items)
    {
        var count = 0;
        foreach (var item in items)
        {
            if (string.IsNullOrWhiteSpace(item.TriggerPhrase) || string.IsNullOrWhiteSpace(item.ActionPayload))
                continue;
            UpsertNaraMemory(item.Id, item.TriggerPhrase, item.ActionType, item.ActionPayload, item.Description);
            count++;
        }
        return count;
    }

    public void RecordNaraCommandPattern(string signature, string sampleText, string actionType, string actionPayload)
    {
        if (string.IsNullOrWhiteSpace(signature) || string.IsNullOrWhiteSpace(actionPayload)) return;
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            INSERT INTO nara_command_freq (signature, sample_text, action_type, action_payload, count, last_used_utc)
            VALUES ($sig, $sample, $type, $payload, 1, $now)
            ON CONFLICT(signature) DO UPDATE SET
                sample_text = excluded.sample_text,
                count = nara_command_freq.count + 1,
                last_used_utc = excluded.last_used_utc;
            """;
        cmd.Parameters.AddWithValue("$sig", signature.Trim().ToLowerInvariant());
        cmd.Parameters.AddWithValue("$sample", sampleText.Trim());
        cmd.Parameters.AddWithValue("$type", actionType.Trim().ToLowerInvariant());
        cmd.Parameters.AddWithValue("$payload", actionPayload.Trim());
        cmd.Parameters.AddWithValue("$now", DateTimeOffset.UtcNow.ToString("O"));
        cmd.ExecuteNonQuery();
    }

    public IReadOnlyList<NaraSuggestionRecord> ListNaraSuggestions(int minCount = 3, int limit = 5)
    {
        var list = new List<NaraSuggestionRecord>();
        using var conn = OpenConnection();
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT f.signature, f.sample_text, f.action_type, f.action_payload, f.count, f.last_used_utc
            FROM nara_command_freq f
            WHERE f.count >= $minCount
              AND NOT EXISTS (
                  SELECT 1 FROM nara_memory m
                  WHERE LOWER(m.action_payload) = LOWER(f.action_payload)
              )
            ORDER BY f.count DESC, f.last_used_utc DESC
            LIMIT $limit;
            """;
        cmd.Parameters.AddWithValue("$minCount", minCount);
        cmd.Parameters.AddWithValue("$limit", limit);
        using var reader = cmd.ExecuteReader();
        while (reader.Read())
        {
            list.Add(new NaraSuggestionRecord(
                reader.GetString(0),
                reader.GetString(1),
                reader.GetString(2),
                reader.GetString(3),
                reader.GetInt32(4),
                reader.GetString(5)));
        }
        return list;
    }
}
