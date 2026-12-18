import Foundation

/// Local dev hygiene: what makes a dev server worth a look.
enum Level: Int, Comparable {
    case ok, warn, critical
    static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
}

enum Hygiene {
    static let ramWarn: UInt64 = 2 << 30
    static let ramCritical: UInt64 = 6 << 30
    static let uptimeWarn: Double = 24 * 3600
    /// More checkouts of one repo than this counts as forgotten duplicates.
    static let checkouts = 2

    /// Repo name to the servers of its checkouts, only for repos with more distinct checkouts than the limit.
    /// Several processes in one checkout (vite plus a worker) count once.
    static func duplicates(_ servers: [Server]) -> [String: [Server]] {
        Dictionary(grouping: servers.filter { $0.dev && $0.checkout && !$0.daemon }, by: \.repo)
            .filter { checkoutCount($0.value) > checkouts }
    }

    static func checkoutCount(_ servers: [Server]) -> Int { Set(servers.map(\.name)).count }

    /// Databases and model runners are meant to run for days and hold memory; hygiene rules skip them.
    static let daemons = ["postgres", "redis-server", "mysqld", "nginx", "httpd", "ollama"]

    static func flagged(_ servers: [Server]) -> Set<String> {
        let dup = duplicates(servers).values.flatMap { $0 }.map(\.id)
        return Set(servers.filter { $0.dev && $0.level > .ok }.map(\.id) + dup)
    }

    /// Needle position 0...1 for the menu bar dial, on the same scale as the rules: the largest server's RAM over 0-8 GiB
    /// puts the warning threshold at 0.25 and the critical one at 0.75. A warning that is not about RAM (uptime,
    /// duplicates) lifts the needle into the warning zone, so position and colour always agree.
    static func severity(_ servers: [Server]) -> Double {
        let largest = servers.filter { $0.dev && !$0.daemon }.compactMap(\.memory).max() ?? 0
        let ram = min(1, Double(largest) / Double(ramCritical + ramWarn))
        switch level(servers) {
        case .ok: return min(ram, 0.24)
        case .warn: return min(max(ram, 0.4), 0.74)
        case .critical: return max(ram, 0.8)
        }
    }

    static func level(_ servers: [Server]) -> Level {
        let own = servers.filter(\.dev).map(\.level).max() ?? .ok
        return duplicates(servers).isEmpty ? own : max(own, .warn)
    }
}

extension Server {
    var memory: UInt64? { usage?.memory }
    var uptime: Double? { started.map { max(0, Date().timeIntervalSince($0)) } }
    var daemon: Bool { Hygiene.daemons.contains(where: executable.lowercased().hasPrefix) }
    var repo: String { name.components(separatedBy: " / ")[0] }
    var subname: String? { name.components(separatedBy: " / ").dropFirst().first }

    var ramLevel: Level {
        guard let memory, !daemon else { return .ok }
        return memory > Hygiene.ramCritical ? .critical : memory > Hygiene.ramWarn ? .warn : .ok
    }
    var uptimeLevel: Level { !daemon && (uptime ?? 0) > Hygiene.uptimeWarn ? .warn : .ok }
    var level: Level { max(ramLevel, uptimeLevel) }
}
