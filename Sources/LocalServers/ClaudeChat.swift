import Foundation
import Darwin

/// A local reference only. Claude owns the transcript and its retention policy.
struct ClaudeChat: Codable, Equatable, Identifiable {
    let id: UUID
    let cwd: String
    let source: String
    var uuid: String { id.uuidString.lowercased() }
    var project: String { Scan.projectInfo(cwd)?.name ?? (cwd == NSHomeDirectory() ? "~" : "Unknown") }
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static var cli: URL { home.appendingPathComponent(".local/bin/claude") }

    var resumeCommand: String {
        let quoted = cwd.replacingOccurrences(of: "'", with: "'\\''")
        return "cd -- '\(quoted)' && \"$HOME/.local/bin/claude\" --resume \(uuid)"
    }

    func hasHistory(in projects: URL = home.appendingPathComponent(".claude/projects")) -> Bool {
        guard cwd.hasPrefix("/"), !cwd.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              (try? URL(fileURLWithPath: cwd).resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        else { return false }
        let folder = cwd.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
        let dir = projects.appendingPathComponent(folder)
        let file = dir.appendingPathComponent(uuid + ".jsonl")
        guard (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              (info.fileSize ?? 0) > 0 else { return false }
        return FileManager.default.isReadableFile(atPath: file.path)
    }

    enum Failure: LocalizedError {
        case changed, missing, denied, active, unavailable, restart, server
        var errorDescription: String? {
            switch self {
            case .server: return "This session has a running dev server. Stop that server first."
            case .changed: return "Session changed or started working. Nothing was stopped."
            case .missing: return "Cannot verify saved history in this project."
            case .denied: return "macOS did not allow the stop request."
            case .active: return "Session is still running. No forced stop."
            case .unavailable: return "Could not open Claude Desktop. Copy the resume command instead."
            case .restart: return "Claude restarted this conversation. Check the active list."
            }
        }
    }

    func openDesktop() throws {
        guard hasHistory() else { throw Failure.missing }
        guard !ClaudeSession.discover().contains(where: { $0.chat?.id == id }) else { throw Failure.active }
        let process = Process()
        process.executableURL = Self.cli
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.arguments = ["--desktop", "--resume", uuid]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.unavailable }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.unavailable }
    }
}

extension ClaudeSession {
    private func verifiedBinary() -> Bool {
        var path = [CChar](repeating: 0, count: 4096)
        guard pid > 1, pid != getpid(), proc_pidpath(pid, &path, 4096) > 0 else { return false }
        let executable = String(cString: path)
        if source == "Desktop" {
            return executable.hasPrefix(NSHomeDirectory() + "/Library/Application Support/Claude/")
                && executable.hasSuffix("/claude.app/Contents/MacOS/claude")
        }
        return source == "Terminal" && (executable.hasPrefix(NSHomeDirectory() + "/.local/share/claude/versions/")
            || executable == ClaudeChat.cli.resolvingSymlinksInPath().path)
    }

    func stopIdle() throws {
        guard let chat, chat.hasHistory() else { throw ClaudeChat.Failure.missing }
        guard try !Scan.discover().contains(where: { $0.dev && $0.ancestors.contains(pid) }) else {
            throw ClaudeChat.Failure.server
        }
        let file = ClaudeChat.home.appendingPathComponent(".claude/sessions/\(pid).json")
        guard verifiedBinary(), let live = Self.read(file), matchesIdle(live),
              Scan.started(pid) == started else { throw ClaudeChat.Failure.changed }
        guard Darwin.kill(pid, SIGTERM) == 0 else { throw ClaudeChat.Failure.denied }
    }
}
