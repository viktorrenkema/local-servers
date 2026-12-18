import Foundation
import Darwin

struct ClaudeSession: Identifiable {
    let pid: Int32
    let started: Date
    let project: String
    let source: String
    let status: String
    let bytes: UInt64?
    var chat: ClaudeChat?
    var title: String?
    var saved = false
    var id: String { "\(pid)-\(started.timeIntervalSince1970)-\(chat?.id.uuidString ?? "")" }

    func matchesIdle(_ other: ClaudeSession) -> Bool {
        saved && other.saved && status == "Idle" && other.status == "Idle"
            && pid == other.pid && started == other.started
            && chat != nil && chat == other.chat && source == other.source
    }

    // Decode only session metadata. No transcripts, arguments or peer keys.
    struct Metadata: Decodable {
        let pid: Int32
        let procStart: String
        let kind: String
        let entrypoint: String
        let cwd: String?
        let status: String?
        let version: String?
        var sessionId: String? = nil
        var name: String? = nil
    }

    static func validated(_ data: Metadata, pid: Int32, command: String, started: Date,
                          bytes: UInt64?) -> ClaudeSession? {
        guard pid > 1, data.pid == pid, data.kind == "interactive",
              !command.isEmpty, command == "claude" || command == data.version else { return nil }
        // Claude records the UTC process start in the C locale, with space-padded days.
        var seconds = time_t(started.timeIntervalSince1970)
        var utc = tm()
        gmtime_r(&seconds, &utc)
        var buffer = [CChar](repeating: 0, count: 40)
        strftime(&buffer, 40, "%a %b %e %T %Y", &utc)
        guard String(cString: buffer) == data.procStart else { return nil }
        let source: String
        switch data.entrypoint {
        case "cli": source = "Terminal"
        case "claude-desktop": source = "Desktop"
        default: source = data.entrypoint
        }
        let status: String
        switch data.status {
        case "idle": status = "Idle"
        case "busy": status = "Working"
        default: status = data.status?.capitalized ?? "Unknown"
        }
        let project = Scan.projectInfo(data.cwd)?.name ?? (data.cwd == NSHomeDirectory() ? "~" : "Unknown")
        var session = ClaudeSession(pid: pid, started: started, project: project, source: source,
                             status: status, bytes: bytes)
        if let raw = data.sessionId, let uuid = UUID(uuidString: raw), let cwd = data.cwd,
           ["cli", "claude-desktop"].contains(data.entrypoint) {
            session.chat = ClaudeChat(id: uuid, cwd: cwd, source: source)
        }
        session.saved = session.chat?.hasHistory() == true
        session.title = data.name?.split(whereSeparator: { $0.isNewline }).first.map(String.init)
        return session
    }

    static func discover() -> [ClaudeSession] {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return [] }
        return files.compactMap { read($0) }.sorted {
            if ($0.status == "Working") != ($1.status == "Working") { return $0.status == "Working" }
            return $0.started < $1.started
        }
    }

    static func read(_ file: URL) -> ClaudeSession? {
        let decoder = JSONDecoder()
        guard file.pathExtension == "json", let pid = Int32(file.deletingPathExtension().lastPathComponent),
              file.lastPathComponent == "\(pid).json", pid > 1,
              let attrs = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attrs.isRegularFile == true, attrs.isSymbolicLink == false, (attrs.fileSize ?? 0) <= 65536,
              let raw = try? Data(contentsOf: file), let data = try? decoder.decode(Metadata.self, from: raw)
        else { return nil }
        var name = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &name, 256) > 0 else { return nil }
        let bytes = Usage.read(pid)?.memory
        guard let start = Scan.started(pid) else { return nil }
        return validated(data, pid: pid, command: String(cString: name), started: start, bytes: bytes)
    }
}
