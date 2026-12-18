import Foundation
import Darwin

struct Usage {
    let start: UInt64
    let time: Double
    let cpu: Double
    let energy: UInt64?
    let memory: UInt64

    static func read(_ pid: Int32) -> Usage? {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) {
            proc_pid_rusage(pid, RUSAGE_INFO_V6,
                UnsafeMutableRawPointer($0).assumingMemoryBound(to: rusage_info_t?.self))
        }
        guard result == 0 else { return nil }
        return Usage(start: info.ri_proc_start_abstime, time: seconds(mach_absolute_time()),
                     cpu: seconds(info.ri_user_time + info.ri_system_time),
                     energy: info.ri_energy_nj, memory: info.ri_phys_footprint)
    }

    static func seconds(_ ticks: UInt64) -> Double {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        return Double(ticks) * Double(scale.numer) / Double(scale.denom) / 1e9
    }

    func rates(since old: Usage?) -> (Double?, Double?) {
        guard let old, start == old.start, time > old.time, cpu >= old.cpu else { return (nil,nil) }
        let interval = time - old.time
        let load = (cpu - old.cpu) * 100 / interval
        guard let energy, let previous = old.energy, energy >= previous, energy > 0 else { return (load,nil) }
        return (load, Double(energy - previous) / 1e6 / interval)
    }
}

struct Server: Identifiable {
    let pid: Int32
    let ports: [Int]
    let name: String
    let path: String?
    let executable: String
    let origin: String?
    let dev: Bool
    var usage: Usage?
    var clients: [String:Int]?
    var cpu: Double?
    var power: Double?
    /// Parent chain up to launchd, used to bring the originating app to front.
    var ancestors: [Int32] = []
    /// False for one package of a monorepo; true for a checkout (main repo or a worktree).
    var checkout = true
    /// Wall-clock start; unlike mach ticks this keeps counting while the Mac sleeps.
    var started: Date?
    var id: String { "\(pid)-\(usage?.start ?? 0)" }

    var canStop: Bool {
        dev && pid > 1 && pid != getpid() && (usage?.start ?? 0) > 0 && !ports.isEmpty
    }

    func matchesTarget(_ live: Server) -> Bool {
        canStop && live.canStop && id == live.id && executable == live.executable
            && path == live.path && ports == live.ports
    }

    func requestStop() throws {
        // Discover only this user's TCP listeners, then check PID reuse immediately before SIGTERM.
        guard canStop, try Scan.discover().contains(where: matchesTarget),
              Usage.read(pid)?.start == usage?.start else { throw StopFailure.changed }
        guard Darwin.kill(pid, SIGTERM) == 0 else { throw StopFailure.denied }
    }

    enum StopFailure: Error { case changed, denied }

    mutating func update(_ sample: Usage?, since old: Usage?) {
        usage = sample
        (cpu, power) = sample?.rates(since: old) ?? (nil,nil)
    }
}

struct Scan {
    typealias Tree = [Int32: (parent: Int32, name: String)]
    enum Failure: Error { case unavailable }

    static func lines(_ tool: String, _ arguments: [String], emptyAllowed: Bool = false) throws -> [String] {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 || (p.terminationStatus == 1 && (emptyAllowed || !data.isEmpty))
        else { throw Failure.unavailable }
        return String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
    }

    static func fields(_ lines: [String]) -> [Int32:[String]] {
        var pid: Int32?
        var values = [Int32:[String]]()
        for line in lines {
            if line.first == "p" { pid = Int32(line.dropFirst()) }
            if line.first == "n", let pid { values[pid, default: []].append(String(line.dropFirst())) }
        }
        return values
    }

    static func isDocker(_ name: String) -> Bool {
        let key = name.lowercased()
        return ["docker", "docker desktop", "docker-proxy", "dockerd"].contains(key) || key.hasPrefix("com.docker.")
    }

    static func origin(_ pid: Int32, _ tree: Tree) -> String? {
        var current = pid
        var seen = Set<Int32>()
        while let parent = tree[current]?.parent, parent > 1, seen.insert(parent).inserted,
              let name = tree[parent]?.name.lowercased() {
            if name == "claude" || name == "claude-code" { return "Claude" }
            if name == "codex" || name.hasPrefix("codex ") { return "Codex" }
            if name == "cursor" || name == "cursor-agent" { return "Cursor" }
            if isDocker(name) { return "Docker" }
            if name.hasPrefix("iterm") { return "iTerm" }
            if ["terminal","warp","ghostty","wezterm","alacritty","code"].contains(name) { return tree[parent]?.name }
            current = parent
        }
        return nil
    }

    static func project(_ path: String?) -> String? { projectInfo(path)?.name }

    static func projectInfo(_ path: String?) -> (name: String, package: Bool)? {
        guard let path, path.hasPrefix("/"), path != "/", path != NSHomeDirectory() else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        if let i = parts.lastIndex(of: "worktrees"), i > 1, parts.count > i+1 {
            if parts[i-1] == ".codex", parts.count > i+2 { return (parts[i+2] + " / " + parts[i+1], false) }
            if parts[i-1] == ".claude" { return (parts[i-2] + " / " + parts[i+1], false) }
        }
        if let i = parts.lastIndex(where: { ["packages","apps","services"].contains($0) }),
           i > 0, parts.count > i+1 { return (parts[i-1] + " / " + parts[i+1], true) }
        return parts.last.map { ($0, false) }
    }

    static func started(_ pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
    }

    static func ancestors(_ pid: Int32, _ tree: Tree) -> [Int32] {
        var chain = [Int32](), current = pid, seen = Set<Int32>()
        while let parent = tree[current]?.parent, parent > 1, seen.insert(parent).inserted {
            chain.append(parent)
            current = parent
        }
        return chain
    }

    static func isDev(_ name: String, _ path: String?) -> Bool {
        let lower = name.lowercased()
        if ["next-server","vite","uvicorn","gunicorn","postgres","redis-server","mysqld","nginx","httpd"].contains(where: lower.hasPrefix) { return true }
        if name == "ollama" { return true }
        guard let path, path != "/", !path.contains("/Library/"), !path.contains(".app/") else { return false }
        return ["node","bun","deno","ruby","php","java","go","workerd","cargo","dotnet","flask","rails"].contains(lower)
            || lower.hasPrefix("python") || lower.hasPrefix("php ")
    }

    static func discover() throws -> [Server] {
        let sockets = fields(try lines("/usr/sbin/lsof", ["-nP","-a","-u",String(getuid()),"-iTCP","-sTCP:LISTEN","-Fpn"], emptyAllowed: true))
        guard !sockets.isEmpty else { return [] }
        var starts = [Int32:UInt64]()
        for pid in sockets.keys { starts[pid] = Usage.read(pid)?.start }
        let paths = fields((try? lines("/usr/sbin/lsof", ["-nP","-a","-p",sockets.keys.map(String.init).joined(separator: ","),"-d","cwd","-Fpn"])) ?? [])
        var tree = Tree()
        for line in try lines("/bin/ps", ["-axo","pid=,ppid=,comm="]) {
            let fields = line.split(maxSplits: 2, whereSeparator: { $0.isWhitespace })
            guard fields.count == 3, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else { continue }
            tree[pid] = (parent, (String(fields[2]) as NSString).lastPathComponent)
        }
        return sockets.compactMap { pid, endpoints in
            let ports = Set(endpoints.compactMap { Int($0.split(separator: ":").last ?? "") }).sorted()
            guard let process = tree[pid], !ports.isEmpty else { return nil }
            let usage = Usage.read(pid)
            guard starts[pid] == usage?.start else { return nil }
            let path = paths[pid]?.first
            let dev = isDev(process.name, path)
            let info = dev ? projectInfo(path) : nil
            return Server(pid: pid, ports: ports, name: info?.name ?? process.name, path: path, executable: process.name,
                          origin: origin(pid, tree), dev: dev, usage: usage,
                          ancestors: ancestors(pid, tree), checkout: !(info?.package ?? false), started: started(pid))
        }
    }
}
