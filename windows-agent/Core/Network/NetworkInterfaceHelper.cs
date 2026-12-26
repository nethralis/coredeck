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
        return candidates
            .Where(IsEligibleAdapter)
            .OrderByDescending(c => c.HasIpv4Gateway)
            .ThenByDescending(c => c.InterfaceType == NetworkInterfaceType.Wireless80211 ||
                                   c.InterfaceType == NetworkInterfaceType.Ethernet)
            .SelectMany(c => c.Ipv4Addresses)
            .Where(IsUsableLanIpv4)
            .Select(ip => ip.ToString())
            .Distinct(StringComparer.Ordinal)
            .ToList();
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
