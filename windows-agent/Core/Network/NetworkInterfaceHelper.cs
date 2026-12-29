using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace CoreDeck.Agent.Core.Network;

public sealed record NetworkAdapterCandidate(
    string Name,
    string Description,
    NetworkInterfaceType InterfaceType,
    OperationalStatus Status,
    bool HasIpv4Gateway,
    IReadOnlyList<IPAddress> Ipv4Addresses);

public static class NetworkInterfaceHelper
{
    private static readonly string[] VirtualAdapterKeywords =
    {
        "wsl",
        "hyper-v",
        "vethernet",
        "docker",
        "vmware",
        "virtualbox",
        "vbox",
        "bluetooth",
        "loopback",
        "npcap",
        "pseudo",
        "teredo",
        "isatap",
        "tap-windows",
        "wintun",
        "zerotier",
        "radmin"
    };

    public static IReadOnlyList<string> GetActiveIpv4Addresses()
    {
        var candidates = new List<NetworkAdapterCandidate>();

        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            var ipProps = nic.GetIPProperties();
            var ipv4s = ipProps.UnicastAddresses
                .Where(u => u.Address.AddressFamily == AddressFamily.InterNetwork)
                .Select(u => u.Address)
                .ToList();

            var hasGateway = ipProps.GatewayAddresses.Any(g =>
                g.Address.AddressFamily == AddressFamily.InterNetwork &&
                !IPAddress.Any.Equals(g.Address));

            candidates.Add(new NetworkAdapterCandidate(
                nic.Name,
                nic.Description,
                nic.NetworkInterfaceType,
                nic.OperationalStatus,
                hasGateway,
                ipv4s));
        }

        return FilterActiveIpv4Addresses(candidates);
    }

    public static IReadOnlyList<string> FilterActiveIpv4Addresses(IEnumerable<NetworkAdapterCandidate> candidates)
    {
        var candidateList = candidates as IList<NetworkAdapterCandidate> ?? candidates.ToList();

        // 1. Primary LAN adapters always stay prioritized first
        var lanIps = candidateList
            .Where(IsEligibleAdapter)
            .OrderByDescending(c => c.HasIpv4Gateway)
            .ThenByDescending(c => c.InterfaceType == NetworkInterfaceType.Wireless80211 ||
                                   c.InterfaceType == NetworkInterfaceType.Ethernet)
            .SelectMany(c => c.Ipv4Addresses)
            .Where(IsUsableLanIpv4)
            .Select(ip => ip.ToString());

        // 2. Tailscale CGNAT (100.64.0.0/10) overlay IP appended after LAN for seamless remote gaming
        var tailscaleIps = candidateList
            .Where(IsTailscaleAdapter)
            .OrderByDescending(c => $"{c.Name} {c.Description}".Contains("tailscale", StringComparison.OrdinalIgnoreCase))
            .SelectMany(c => c.Ipv4Addresses)
            .Where(IsTailscaleIpv4)
            .Select(ip => ip.ToString());

        return lanIps
            .Concat(tailscaleIps)
            .Distinct(StringComparer.Ordinal)
            .ToList();
    }

    /// <summary>
    /// Returns true if the IPv4 address belongs to the Tailscale CGNAT range (100.64.0.0/10).
    /// </summary>
    public static bool IsTailscaleIpv4(IPAddress? ip)
    {
        if (ip is null || ip.AddressFamily != AddressFamily.InterNetwork) return false;
        var bytes = ip.GetAddressBytes();
        return bytes[0] == 100 && (bytes[1] & 0xC0) == 64;
    }

    public static string? GetTailscaleIpv4Address()
    {
        var candidates = new List<NetworkAdapterCandidate>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            var ipProps = nic.GetIPProperties();
            var ipv4s = ipProps.UnicastAddresses
                .Where(u => u.Address.AddressFamily == AddressFamily.InterNetwork)
                .Select(u => u.Address)
                .ToList();

            var hasGateway = ipProps.GatewayAddresses.Any(g =>
                g.Address.AddressFamily == AddressFamily.InterNetwork &&
                !IPAddress.Any.Equals(g.Address));

            candidates.Add(new NetworkAdapterCandidate(
                nic.Name,
                nic.Description,
                nic.NetworkInterfaceType,
                nic.OperationalStatus,
                hasGateway,
                ipv4s));
        }

        return GetTailscaleIpv4Address(candidates);
    }

    public static string? GetTailscaleIpv4Address(IEnumerable<NetworkAdapterCandidate> candidates)
    {
        return candidates
            .Where(IsTailscaleAdapter)
            .OrderByDescending(c => $"{c.Name} {c.Description}".Contains("tailscale", StringComparison.OrdinalIgnoreCase))
            .SelectMany(c => c.Ipv4Addresses)
            .FirstOrDefault(IsTailscaleIpv4)
            ?.ToString();
    }

    private static bool IsTailscaleAdapter(NetworkAdapterCandidate adapter)
    {
        if (adapter.Status != OperationalStatus.Up) return false;
        if (adapter.InterfaceType == NetworkInterfaceType.Loopback) return false;
        if (!adapter.Ipv4Addresses.Any(IsTailscaleIpv4)) return false;

        var combined = $"{adapter.Name} {adapter.Description}";
        return combined.Contains("tailscale", StringComparison.OrdinalIgnoreCase) ||
               combined.Contains("wintun", StringComparison.OrdinalIgnoreCase);
    }

    private static bool IsEligibleAdapter(NetworkAdapterCandidate adapter)
    {
        if (adapter.Status != OperationalStatus.Up) return false;
        if (adapter.InterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel) return false;

        var combined = $"{adapter.Name} {adapter.Description}";
        foreach (var keyword in VirtualAdapterKeywords)
        {
            if (combined.Contains(keyword, StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }
        }

        return adapter.Ipv4Addresses.Count > 0;
    }

    private static bool IsUsableLanIpv4(IPAddress ip)
    {
        if (ip.AddressFamily != AddressFamily.InterNetwork) return false;
        if (IPAddress.IsLoopback(ip)) return false;

        var bytes = ip.GetAddressBytes();
        // Exclude APIPA link-local (169.254.x.x) and 0.x.x.x
        if (bytes[0] == 0) return false;
        if (bytes[0] == 169 && bytes[1] == 254) return false;

        return true;
    }
}
