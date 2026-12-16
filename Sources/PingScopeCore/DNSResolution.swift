import Foundation

/// Какой набор IP использовать после параллельных системного и публичного DNS.
public enum DNSResolutionPolicy {
    public static func chooseAddresses(
        system: [String],
        publicDNS: [String],
        forbidPublicDNS: Bool
    ) -> [String] {
        let fromSystem = uniqueIPv4First(system)
        if !fromSystem.isEmpty { return fromSystem }
        if forbidPublicDNS { return [] }
        return uniqueIPv4First(publicDNS)
    }

    private static func uniqueIPv4First(_ addresses: [String]) -> [String] {
        let ordered = addresses.sorted { rank($0) < rank($1) }
        var seen = Set<String>()
        var unique: [String] = []
        for address in ordered {
            if seen.insert(address).inserted {
                unique.append(address)
            }
        }
        return unique
    }

    private static func rank(_ address: String) -> Int {
        address.contains(":") ? 1 : 0
    }
}