using Microsoft.Win32;

namespace CoreDeck.Agent.Modules.ClipDrop;

/// <summary>
/// Registers/unregisters the Windows Explorer right-click context menu "Send to CoreDeck"
/// strictly under HKCU (zero UAC elevation required, clean uninstall).
/// </summary>
public static class WindowsContextMenuService
{
    private const string ShellKeyPath = @"Software\Classes\*\shell\SendToCoreDeck";
    private const string CommandKeyPath = @"Software\Classes\*\shell\SendToCoreDeck\command";

    public static bool IsRegistered()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(CommandKeyPath);
            return key?.GetValue(null) is string val && !string.IsNullOrWhiteSpace(val);
        }
        catch
        {
            return false;
        }
    }

    public static (bool Ok, string Message) SetRegistered(bool enable, string? exePath = null)
    {
        try
        {
            if (!enable)
            {
                Registry.CurrentUser.DeleteSubKeyTree(ShellKeyPath, throwOnMissingSubKey: false);
                return (true, "Menu klik kanan 'Send to CoreDeck' dihapus.");
            }

            var targetExe = exePath ?? Environment.ProcessPath;
            if (string.IsNullOrWhiteSpace(targetExe) || !File.Exists(targetExe))
            {
                return (false, "Path executable CoreDeck.Agent tidak ditemukan.");
            }

            using var shellKey = Registry.CurrentUser.CreateSubKey(ShellKeyPath);
            shellKey.SetValue(null, "Send to CoreDeck");
            shellKey.SetValue("Icon", $"\"{targetExe}\",0");

            using var cmdKey = Registry.CurrentUser.CreateSubKey(CommandKeyPath);
            cmdKey.SetValue(null, $"\"{targetExe}\" --send-file \"%1\"");

            return (true, "Menu klik kanan 'Send to CoreDeck' aktif di Windows Explorer.");
        }
        catch (Exception ex)
        {
            return (false, $"Gagal mengatur context menu: {ex.Message}");
        }
    }
}
