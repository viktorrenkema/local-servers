import SwiftUI
import ServiceManagement

@MainActor
final class Monitor: ObservableObject {
    @Published var servers = [Server]() {
        didSet {
            if let target = pendingStop, !servers.contains(where: target.matchesTarget) {
                pendingStop = nil
                stopMessage = "Server changed or already stopped. Nothing was sent."
            }
        }
    }
    @Published var status: String? = "Scanning…"
    @Published var failed = false
    /// RAM samples per server id for the last 30 minutes, at most one per 10 seconds.
    private(set) var history = [String: [(date: Date, bytes: UInt64)]]()
    @Published var busy = false
    @Published private(set) var collapsedRepos: Set<String> = []

    func toggleRepo(_ repo: String) {
        if collapsedRepos.remove(repo) == nil {
            collapsedRepos.insert(repo)
            if pendingStop?.repo == repo { pendingStop = nil }
        }
    }

    @Published var pendingStop: Server?
    @Published var stopping = false
    @Published var stopMessage: String?

    func confirmStop() {
        guard let target = pendingStop, !stopping else { return }
        pendingStop = nil
        stopping = true
        stopMessage = "Stopping " + target.name + "…"
        Task {
            defer {
                stopping = false
                refresh()
            }
            do {
                try await Task.detached(priority: .userInitiated) { try target.requestStop() }.value
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(150))
                    if Usage.read(target.pid)?.start != target.usage?.start { break }
                }
                let current = try await Task.detached(priority: .utility) { try Scan.discover() }.value
                if current.contains(where: { $0.id == target.id }) {
                    stopMessage = "Still listening after 3 seconds. No forced stop."
                } else if current.contains(where: { !Set($0.ports).isDisjoint(with: target.ports) }) {
                    stopMessage = "Another process is listening on the same port. Check for automatic restarts."
                } else {
                    stopMessage = nil
                }
            } catch Server.StopFailure.changed {
                stopMessage = "Server changed or already stopped. Nothing was sent."
            } catch Server.StopFailure.denied {
                stopMessage = "Could not send the stop request."
            } catch {
                stopMessage = "Could not verify the server. Refresh to check."
            }
        }
    }

    var onChange: () -> Void = {}

    private func record() {
        let now = Date()
        var next = [String: [(date: Date, bytes: UInt64)]]()
        for server in servers where server.dev {
            guard let bytes = server.memory else { continue }
            var samples = (history[server.id] ?? []).filter { now.timeIntervalSince($0.date) < 1800 }
            if let last = samples.last, now.timeIntervalSince(last.date) < 10 {
                samples[samples.count - 1].bytes = bytes
            } else {
                samples.append((now, bytes))
            }
            next[server.id] = samples
        }
        history = next
        onChange()
    }
    @Published private(set) var sessions = [ClaudeSession]()
    @Published var confirmSession: ClaudeSession?
    @Published var chatBusy = false
    @Published private(set) var recentChats: [ClaudeChat] = {
        guard let data = UserDefaults.standard.data(forKey: "recentClaudeChats") else { return [] }
        return (try? JSONDecoder().decode([ClaudeChat].self, from: data)) ?? []
    }() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(recentChats), forKey: "recentClaudeChats") }
    }

    var stoppedChats: [ClaudeChat] {
        let running = Set(sessions.compactMap { $0.chat?.id })
        return recentChats.filter { !running.contains($0.id) }
    }

    func forget(_ chat: ClaudeChat) {
        recentChats.removeAll { $0.id == chat.id }
    }

    func stopSession() {
        guard let target = confirmSession, let chat = target.chat, !chatBusy else { return }
        confirmSession = nil
        chatBusy = true
        stopMessage = nil
        Task {
            defer { chatBusy = false; readSessions() }
            do {
                try await Task.detached(priority: .userInitiated) { try target.stopIdle() }.value
                recentChats = [chat] + recentChats.filter { $0.id != chat.id }
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(150))
                    if Scan.started(target.pid) != target.started { break }
                }
                if Scan.started(target.pid) == target.started { throw ClaudeChat.Failure.active }
                let current = await Task.detached { ClaudeSession.discover() }.value
                if current.contains(where: { $0.chat?.id == chat.id }) { throw ClaudeChat.Failure.restart }
                stopMessage = "Session stopped. Find it under Recently stopped."
            } catch { stopMessage = error.localizedDescription }
        }
    }

    func resume(_ chat: ClaudeChat) {
        guard !chatBusy else { return }
        chatBusy = true
        stopMessage = nil
        Task {
            defer { chatBusy = false; readSessions() }
            do { try await Task.detached { try chat.openDesktop() }.value }
            catch { stopMessage = error.localizedDescription }
        }
    }

    private var readingSessions = false

    private func readSessions() {
        guard visible, !readingSessions else { return }
        readingSessions = true
        Task {
            let result = await Task.detached(priority: .utility) { ClaudeSession.discover() }.value
            if let target = confirmSession, !result.contains(where: target.matchesIdle) {
                confirmSession = nil
                stopMessage = "Session changed. Nothing was stopped."
            }
            sessions = result
            readingSessions = false
        }
    }

    private var timer: Timer?
    private var visible = false
    private var lastScan = Date.distantPast

    func setVisible(_ open: Bool) {
        visible = open
        if !open { pendingStop = nil; confirmSession = nil }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: open ? 3 : 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.busy, !self.stopping else { return }
                if open && Date().timeIntervalSince(self.lastScan) < 14 {
                    self.sample()
                } else {
                    self.refresh()
                }
            }
        }
        timer?.tolerance = open ? 0.3 : 10
        if open { refresh() }
    }

    private func sample() {
        readSessions()
        servers = servers.compactMap { server in
            var row = server
            let current = Usage.read(row.pid)
            if let old = row.usage, let current, old.start != current.start { return nil }
            if current == nil && row.usage != nil { return nil }
            row.update(current, since: row.usage)
            return row
        }
        record()
    }

    func refresh() {
        readSessions()
        guard !busy, !stopping else { return }
        busy = true
        let includeClients = visible
        let previous = Dictionary(uniqueKeysWithValues: servers.map { ($0.pid, $0.usage) })
        Task {
            do {
                var rows = try await Task.detached(priority: .utility) {
                    var discovered = try Scan.discover()
                    if includeClients { Connections.attach(to: &discovered) }
                    return discovered
                }.value
                for index in rows.indices {
                    let row = rows[index]
                    rows[index].update(row.usage, since: previous[row.pid] ?? nil)
                }
                servers = rows
                lastScan = Date()
                status = nil
                failed = false
                record()
            } catch {
                status = "Scan failed. Last results may be outdated."
                failed = true
                onChange()
            }
            busy = false
            if visible && !includeClients { refresh() }
        }
    }
}

@main
@MainActor
final class App: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let monitor = Monitor()
    private let panel = NSPopover()
    private var item: NSStatusItem!
    private var outsideClick: Any?
    private var localClick: Any?

    static func main() {
        if CommandLine.arguments.contains("--list") {
            do {
                for row in try Scan.discover().sorted(by: { $0.pid < $1.pid }) {
                    print(row.dev ? "dev" : "other", row.pid, row.name, row.ports, row.origin ?? "?", row.usage.map { String($0.memory) } ?? "-")
                }
            } catch { exit(1) }
            return
        }
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = item.button else { return }
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(toggle)
        monitor.onChange = { [weak self] in self?.updateIcon() }
        updateIcon()
        panel.behavior = .applicationDefined
        panel.appearance = NSAppearance(named: .darkAqua) // Always dark, whatever the system theme.
        panel.delegate = self
        panel.contentViewController = NSHostingController(rootView: Panel(model: monitor) { [weak self] in
            self?.panel.close()
        })
        monitor.setVisible(false)
        monitor.refresh()
        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.async { self.toggle() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !panel.isShown { toggle() }
        return true
    }

    @objc func toggle() {
        guard let button = item.button else { return }
        if panel.isShown { panel.close(); return }
        button.highlight(true)
        monitor.setVisible(true)
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        panel.contentViewController?.view.window?.makeKey()
        // The status button owns its click so dismissal cannot immediately reopen the panel.
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.panel.close()
        }
        localClick = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if let self, event.window !== self.item.button?.window,
               event.window !== self.panel.contentViewController?.view.window {
                self.panel.close()
            }
            return event
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        if let localClick { NSEvent.removeMonitor(localClick) }
        outsideClick = nil
        localClick = nil
        item.button?.highlight(false)
        monitor.setVisible(false)
    }

    /// Severity dial: three arc zones (healthy, warning, critical) and a needle from Hygiene.severity. Healthy: the template dial alone.
    /// Warning or critical: the dial's arc fills orange or red and the title shows the RAM total in whole GB.
    private func updateIcon() {
        guard let button = item?.button else { return }
        let dev = monitor.servers.filter(\.dev)
        let used = dev.compactMap(\.memory).reduce(0, +)
        let level = Hygiene.level(dev)
        button.image = Self.dial(fraction: Hygiene.severity(dev), level: level)
        let scanning = monitor.status != nil && !monitor.failed && dev.isEmpty
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let title = NSMutableAttributedString()
        if monitor.failed || scanning {
            title.append(NSAttributedString(string: monitor.failed ? " ?" : " …", attributes: [.font: font]))
        } else if level > .ok {
            // Menu bar space is scarce: only the RAM total, in whole GiB, and only when something needs attention.
            let gigabytes = Int((Double(used) / Double(1 << 30)).rounded())
            title.append(NSAttributedString(string: " \(gigabytes) GB", attributes: [.font: font]))
        }
        button.attributedTitle = title
        button.imagePosition = title.length == 0 ? .imageOnly : .imageLeading
        let issues = Hygiene.flagged(dev).count
        button.toolTip = "Local Servers: \(dev.count) dev servers, \(memory(used))" + (issues > 0 ? ", \(issues) need attention" : "")
    }

    static func dial(fraction: Double, level: Level) -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            let ink = level == .ok ? NSColor.black : NSColor.labelColor
            let center = NSPoint(x: 8, y: 5.5), angle = 180 * (1 - max(0.03, fraction))
            // Zones split at 135° and 45° (25% and 75%), with a small gap so they read as three steps.
            let zones: [(start: Double, end: Double)] = [(180, 139), (131, 49), (41, 0)]
            func arc(_ start: Double, _ end: Double, width: CGFloat, color: NSColor) {
                let path = NSBezierPath()
                path.appendArc(withCenter: center, radius: 6.2, startAngle: start, endAngle: end, clockwise: true)
                path.lineWidth = width
                path.lineCapStyle = .butt
                color.setStroke()
                path.stroke()
            }
            for zone in zones { arc(zone.start, zone.end, width: 1.35, color: level == .ok ? ink : ink.withAlphaComponent(0.4)) }
            if level > .ok {
                let signal = level == .critical ? NSColor.systemRed : NSColor.systemOrange
                for zone in zones where angle < zone.start { arc(zone.start, max(zone.end, angle), width: 2, color: signal) }
            }
            let radians = angle * .pi / 180
            let needle = NSBezierPath()
            needle.move(to: center)
            needle.line(to: NSPoint(x: center.x + cos(radians) * 4.6, y: center.y + sin(radians) * 4.6))
            needle.lineWidth = 1.5
            needle.lineCapStyle = .round
            ink.setStroke()
            needle.stroke()
            ink.setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 1.3, y: center.y - 1.3, width: 2.6, height: 2.6)).fill()
            let base = NSBezierPath()
            base.move(to: NSPoint(x: 3, y: 2.4))
            base.line(to: NSPoint(x: 13, y: 2.4))
            base.lineWidth = 1.35
            base.lineCapStyle = .round
            ink.withAlphaComponent(0.55).setStroke()
            base.stroke()
            return true
        }
        image.isTemplate = level == .ok
        image.accessibilityDescription = "Local Servers"
        return image
    }
}
