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
}
