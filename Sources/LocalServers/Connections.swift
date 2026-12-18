import Foundation

struct Connections {
    private struct Socket: Hashable {
        let local: String
        let peer: String
        var reverse: Socket { Socket(local: peer, peer: local) }
    }

    private var owners: [Socket: Set<Int32>] = [:]
    private var commands: [Int32: String] = [:]

    init(_ lines: [String]) {
        var pid: Int32?
        for line in lines {
            if line.first == "p" { pid = Int32(line.dropFirst()) }
            guard let pid else { continue }
            if line.first == "c" { commands[pid] = Self.label(String(line.dropFirst())) }
            guard line.first == "n" else { continue }
            let ends = String(line.dropFirst()).components(separatedBy: "->")
            guard ends.count == 2 else { continue }
            owners[Socket(local: ends[0], peer: ends[1]), default: []].insert(pid)
        }
    }

    private static func label(_ name: String) -> String {
        for (prefix, label) in [("Google Chrome","Chrome"), ("Codex","Codex"), ("Claude","Claude"),
                                ("Cursor","Cursor"), ("com.apple.WebKit.Networking","WebKit")] {
            if name == prefix || name.hasPrefix(prefix + " ") { return label }
        }
        return name.isEmpty ? "Unknown" : name
    }

    func clients(pid: Int32, ports: [Int]) -> [String:Int] {
        var counts: [String:Int] = [:]
        // Match both directions of the same socket, never just a shared port number.
        for (socket, processes) in owners where processes.contains(pid) {
            guard let suffix = socket.local.split(separator: ":").last,
                  let port = Int(suffix), ports.contains(port) else { continue }
            let names = Set((owners[socket.reverse] ?? []).compactMap { commands[$0] })
            let name = names.count == 1 ? names.first! : "Unknown"
            counts[name, default: 0] += 1
        }
        return counts
    }

    static func attach(to servers: inout [Server]) {
        let ports = Set(servers.flatMap(\.ports)).sorted().map(String.init).joined(separator: ",")
        guard !ports.isEmpty, let lines = try? Scan.lines("/usr/sbin/lsof",
            ["-nP", "-a", "-u", String(getuid()), "-iTCP:" + ports, "-sTCP:ESTABLISHED", "-Fpcn"],
            emptyAllowed: true) else { return }
        let connections = Connections(lines)
        for i in servers.indices {
            let server = servers[i]
            servers[i].clients = connections.clients(pid: server.pid, ports: server.ports)
        }
    }
}

extension Server {
    var connectionCount: Int { clients?.values.reduce(0,+) ?? -1 }

    var clientLabels: [String] {
        guard let clients else { return ["Unavailable"] }
        if clients.isEmpty { return ["None"] }
        return clients.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.map { "\($0.key) (\($0.value))" }
    }
}
