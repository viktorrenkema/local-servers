import SwiftUI
import ServiceManagement

// MARK: - Palette (direction AB: A's warm grey ground, amber for warnings, orange for critical)

extension Color {
    init(light: UInt32, dark: UInt32) {
        func rgb(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                    blue: CGFloat(hex & 0xff) / 255, alpha: 1)
        }
        self.init(nsColor: NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? rgb(dark) : rgb(light)
        })
    }
}

enum Palette {
    static let bg = Color(light: 0xf3f4f4, dark: 0x1c1c1d)
    static let fg = Color(light: 0x161718, dark: 0xededee)
    static let fg2 = Color(light: 0x6c7073, dark: 0x92959a)
    // Opaque versions of A's black/white overlays on bg, so nested fills never stack.
    static let line = Color(light: 0xdbdcdc, dark: 0x303031)
    static let hover = Color(light: 0xe6e7e7, dark: 0x2c2c2d)
    static let tint = Color(light: 0xeaebeb, dark: 0x262627)
    static let warn = Color(light: 0xb9770a, dark: 0xe3a43a)
    static let critical = Color(light: 0xe2560e, dark: 0xff7a33)
    static let ok = Color(light: 0x1f8a4c, dark: 0x4cc27c)

    // Red is reserved for trouble, so repo hues skip it.
    private static let hues: [UInt32] = [0x5b6cff, 0x0ea5e9, 0x14b8a6, 0x84cc16, 0xa855f7, 0x06b6d4, 0x8b5cf6, 0x64748b]
    static func repo(_ name: String) -> Color {
        let hash = name.unicodeScalars.reduce(UInt32(5381)) { ($0 << 5) &+ $0 &+ $1.value }
        let hex = hues[Int(hash % UInt32(hues.count))]
        return Color(light: hex, dark: hex)
    }

    static func level(_ level: Level) -> Color {
        level == .critical ? critical : level == .warn ? warn : fg
    }
}

func memory(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
}

private func shortDuration(_ seconds: Double) -> String {
    let minutes = Int(seconds / 60)
    if minutes < 60 { return "\(minutes)m" }
    let hours = minutes / 60
    return hours < 24 ? "\(hours)h" : "\(hours / 24)d \(hours % 24)h"
}

// MARK: - Panel

struct Panel: View {
    @ObservedObject var model: Monitor
    let close: () -> Void
    @State private var expanded: String?
    @State private var hover: String?
    @State private var filter = "all"
    @State private var showClaude = false
    @State private var showOther = false
    @State private var notice: String?
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    private var dev: [Server] { model.servers.filter(\.dev) }
    private var other: [Server] {
        let sessionPIDs = Set(model.sessions.map(\.pid))
        return model.servers.filter { !$0.dev && !sessionPIDs.contains($0.pid) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let dev = self.dev
        let flagged = Hygiene.flagged(dev)
        let filter = activeFilter(dev, flagged: flagged)
        let shown = dev.filter { filter == "all" || (filter == "issues" ? flagged.contains($0.id) : $0.origin ?? "Unknown" == filter) }
        let checkouts = Hygiene.duplicates(dev).mapValues(Hygiene.checkoutCount)
        let groups = Dictionary(grouping: shown, by: \.repo)
            .map { repo, servers in
                ProjectGroup(repo: repo, items: servers.sorted { ($0.memory ?? 0) > ($1.memory ?? 0) },
                             checkouts: checkouts[repo], collapsed: model.collapsedRepos.contains(repo))
            }
            .sorted { total($0.items) > total($1.items) }
        let visible = groups.flatMap(\.rows)

        VStack(spacing: 0) {
            header(dev, flagged: flagged)
            if model.failed {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("Scan failed. Showing the last results.")
                    Spacer()
                    Button("Retry") { model.refresh() }.controlSize(.small)
                }
                .font(.system(size: 12)).foregroundStyle(Palette.critical)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 7).fill(Palette.critical.opacity(0.1)))
                .padding(.horizontal, 10).padding(.bottom, 6)
            }
            ScrollView {
                VStack(spacing: 0) {
                    if dev.isEmpty {
                        if model.status != nil && !model.failed {
                            ForEach(0..<3, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 8).fill(Palette.hover).frame(height: 44).padding(.horizontal, 6)
                            }
                        } else {
                            empty("No dev servers running", "Servers you start appear here within a few seconds.")
                        }
                    } else if shown.isEmpty {
                        empty("Nothing matches this filter", nil)
                    }
                    ForEach(groups, id: \.repo) { group in
                        module(group)
                    }
                    if !model.sessions.isEmpty || !model.stoppedChats.isEmpty { claudeSessions }
                    if !other.isEmpty { otherProcesses }
                }
                .padding(.bottom, 8)
            }
            .frame(height: listHeight(groups: groups, rows: visible))
            footer
        }
        .frame(width: 440)
        .background(Palette.bg)
        .foregroundStyle(Palette.fg)
        .monospacedDigit()
        .onChange(of: visible.map(\.id)) { _, ids in
            if let expanded, !ids.contains(expanded) { self.expanded = nil }
            if let hover, !ids.contains(hover) { self.hover = nil }
        }
        .onDisappear {
            expanded = nil
            hover = nil
            notice = nil
            self.filter = "all"
        }
        .background {
            Button("", action: escape).keyboardShortcut(.cancelAction).opacity(0).allowsHitTesting(false)
        }
    }

    /// A filter whose chip disappeared (its servers stopped) falls back to All.
    private func activeFilter(_ dev: [Server], flagged: Set<String>) -> String {
        switch filter {
        case "all": return "all"
        case "issues": return flagged.isEmpty ? "all" : "issues"
        default: return dev.contains { ($0.origin ?? "Unknown") == filter } ? filter : "all"
        }
    }

    private func total(_ servers: [Server]) -> UInt64 { servers.compactMap(\.memory).reduce(0, +) }

    private func listHeight(groups: [ProjectGroup], rows: [Server]) -> CGFloat {
        let open = rows.contains { $0.id == expanded || $0.id == model.pendingStop?.id } ? 190 : 0
        let headers = groups.reduce(0) { $0 + ($1.hasHeader ? 33 : 7) }
        let others = showOther ? other.count * 26 : 0
        let count = model.sessions.count + model.stoppedChats.count + (model.confirmSession == nil ? 0 : 3)
        let claude = count == 0 ? 0 : 39 + (showClaude ? count * 48 + 28 : 0)
        let content = claude + headers + rows.count * 48 + open + others + (other.isEmpty ? 10 : 48)
        return CGFloat(min(520, max(110, content)))
    }

    private func escape() {
        if model.confirmSession != nil { model.confirmSession = nil }
        else if model.pendingStop != nil { model.pendingStop = nil }
        else if expanded != nil { expanded = nil }
        else { close() }
    }

    // MARK: Header: total, memory strip, filters

    private func header(_ dev: [Server], flagged: Set<String>) -> some View {
        let sum = total(dev)
        let scanning = model.status != nil && dev.isEmpty && !model.failed
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if scanning {
                    Text("Scanning…").font(.system(size: 22, weight: .semibold)).foregroundStyle(Palette.fg2)
                } else {
                    Text(memory(sum)).font(.system(size: 22, weight: .semibold)).kerning(-0.4)
                    Text("in \(dev.count) dev server\(dev.count == 1 ? "" : "s")").font(.system(size: 12)).foregroundStyle(Palette.fg2)
                }
                Spacer()
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise").frame(width: 26, height: 26).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(Palette.fg2).disabled(model.busy).help("Refresh")
            }
            if !dev.isEmpty {
                strip(dev, sum: sum).padding(.top, 9)
                HStack {
                    Text("0")
                    Spacer()
                    Text(memory(sum))
                }.font(.system(size: 10)).foregroundStyle(Palette.fg2).padding(.top, 3)
                chips(dev, flagged: flagged).padding(.vertical, 9)
            } else {
                Spacer().frame(height: 10)
            }
        }
        .padding(.horizontal, 12).padding(.top, 12)
    }

    private func strip(_ dev: [Server], sum: UInt64) -> some View {
        let ordered = Dictionary(grouping: dev, by: \.repo).values
            .sorted { total($0) > total($1) }
            .flatMap { $0.sorted { ($0.memory ?? 0) > ($1.memory ?? 0) } }
        return GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(ordered) { s in
                    let share = sum > 0 ? CGFloat(s.memory ?? 0) / CGFloat(sum) : 0
                    Rectangle().fill(Palette.repo(s.repo))
                        .overlay { if s.ramLevel == .critical { Hatch() } }
                        .frame(width: max(2, share * (geo.size.width - CGFloat(ordered.count))))
                        .opacity(hover == nil || hover == s.id ? 1 : 0.35)
                        .onHover { inside in if inside { hover = s.id } else if hover == s.id { hover = nil } }
                        .help("\(s.subname ?? s.repo): \(memory(s.memory ?? 0))")
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 12)
        .background(Palette.line)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .accessibilityElement().accessibilityLabel("Memory per server")
    }

    private func chips(_ dev: [Server], flagged: Set<String>) -> some View {
        let origins = Array(Set(dev.map { $0.origin ?? "Unknown" })).sorted()
        let active = activeFilter(dev, flagged: flagged)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                chip("all", "All", dev.count, red: false, active: active)
                if !flagged.isEmpty { chip("issues", "Issues", flagged.count, red: true, active: active) }
                ForEach(origins, id: \.self) { o in chip(o, o, dev.filter { ($0.origin ?? "Unknown") == o }.count, red: false, active: active) }
            }
        }
    }

    private func chip(_ key: String, _ label: String, _ count: Int, red: Bool, active: String) -> some View {
        let on = active == key
        return Button {
            filter = on && key != "all" ? "all" : key
            model.pendingStop = nil // a confirm row hidden by the filter would block every Stop
        } label: {
            HStack(spacing: 3) {
                AppLogo(name: key)
                Text(label).fontWeight(.medium).lineLimit(1)
                Text(String(count)).opacity(on ? 0.75 : 1).foregroundStyle(on ? (red ? Color.white : Palette.bg) : Palette.fg2)
            }
            .font(.system(size: 11))
            .foregroundStyle(on ? (red ? Color.white : Palette.bg) : red ? Palette.critical : Palette.fg)
            .padding(.horizontal, 6).frame(height: 22)
            .background(Capsule().fill(on ? (red ? Palette.critical : Palette.fg) : Color.clear))
            .overlay(Capsule().strokeBorder(on ? Color.clear : Palette.line))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func empty(_ title: String, _ detail: String?) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.system(size: 13, weight: .semibold))
            if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(Palette.fg2) }
        }.frame(maxWidth: .infinity).padding(.vertical, 34)
    }

    // MARK: Modules

    struct ProjectGroup {
        let repo: String
        let items: [Server]
        let checkouts: Int?
        let collapsed: Bool

        // A filter can reduce a collapsed group to a single row with no disclosure.
        var hasHeader: Bool { items.count > 1 || checkouts != nil }
        var rows: [Server] { hasHeader && collapsed ? [] : items }
    }

    private func module(_ group: ProjectGroup) -> some View {
        let repo = group.repo
        return VStack(spacing: 0) {
            Rectangle().fill(Palette.line).frame(height: 1)
            if group.hasHeader {
                Button { model.toggleRepo(repo) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: group.collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold)).frame(width: 10)
                        RoundedRectangle(cornerRadius: 2).fill(Palette.repo(repo)).frame(width: 7, height: 7)
                        Text(repo).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.fg).lineLimit(1)
                        if let checkouts = group.checkouts {
                            Text("\(checkouts) checkouts").foregroundStyle(Palette.warn)
                                .help("\(checkouts) checkouts of \(repo) are running. Stop the ones you no longer use.")
                        } else {
                            Text(String(group.items.count))
                        }
                        Spacer()
                        Text(memory(total(group.items)))
                    }
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.fg2)
                    .padding(.horizontal, 14).frame(height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(group.collapsed ? "Collapsed" : "Expanded")
            } else {
                Spacer().frame(height: 6)
            }
            ForEach(group.rows) { row($0, single: !group.hasHeader) }
        }
    }

    private func row(_ s: Server, single: Bool) -> some View {
        let open = expanded == s.id
        let confirming = model.pendingStop?.id == s.id
        let hovered = hover == s.id
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Group {
                        if single, let sub = s.subname {
                            Text(s.repo) + Text(" " + sub).fontWeight(.regular).foregroundColor(Palette.fg2)
                        } else {
                            Text(s.subname ?? s.repo)
                        }
                    }
                    .font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle).help(s.name)
                    HStack(spacing: 7) {
                        Text(":" + String(s.ports[0])) + Text(s.ports.count > 1 ? " +\(s.ports.count - 1)" : "").foregroundColor(Palette.fg2.opacity(0.7))
                        OriginPill(origin: s.origin)
                        Text((s.uptimeLevel == .warn ? "up " : "") + (s.uptime.map(shortDuration) ?? "-"))
                            .fontWeight(s.uptimeLevel == .warn ? .medium : .regular)
                            .foregroundStyle(s.uptimeLevel == .warn ? Palette.warn : Palette.fg2)
                    }
                    .font(.system(size: 11.5)).foregroundStyle(Palette.fg2).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if hovered && !confirming {
                    actions(s)
                } else {
                    Sparkline(samples: model.history[s.id] ?? [], color: s.ramLevel == .ok ? Palette.fg2 : Palette.level(s.ramLevel))
                        .frame(width: 56, height: 14)
                }
                Text(s.memory.map(memory) ?? "-").font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Palette.level(s.ramLevel))
                    .frame(width: 66, alignment: .trailing)
            }
            .padding(.horizontal, 8).frame(height: 48)
            .contentShape(Rectangle())
            .onTapGesture { expanded = open ? nil : s.id }
            .onHover { inside in if inside { hover = s.id } else if hover == s.id { hover = nil } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(s.name + ", port " + String(s.ports[0]) + ", " + (s.memory.map(memory) ?? "memory unknown"))
            .accessibilityAction { expanded = open ? nil : s.id }
            .accessibilityAction(named: "Open in browser") { self.open(s) }
            .accessibilityAction(named: "Copy URL") { copy(s) }
            .accessibilityAction(named: "Bring originating app to front") { jump(s) }
            .accessibilityAction(named: "Stop") { if s.canStop && !model.stopping && model.pendingStop == nil { askStop(s) } }

            if confirming { confirm(s) } else if open { detail(s) }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(open || confirming ? Palette.tint : hovered ? Palette.hover : Color.clear))
        .overlay { if open || confirming { RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.line, lineWidth: 0.5) } }
        .padding(.horizontal, 6)
    }

    private func actions(_ s: Server) -> some View {
        HStack(spacing: 0) {
            icon("arrow.up.right.square", "Open localhost:\(s.ports[0])") { open(s) }
            icon("doc.on.doc", "Copy URL") { copy(s) }
            icon("folder", "Reveal in Finder") { reveal(s) }.disabled(s.path == nil)
            icon("macwindow", "Bring \(s.origin ?? "its app") to front") { jump(s) }
            if s.dev {
                icon("stop.circle", s.canStop ? "Stop…" : "Cannot verify process identity", danger: true) { askStop(s) }
                    .disabled(!s.canStop || model.stopping || model.pendingStop != nil)
            }
        }
    }

    private func icon(_ symbol: String, _ help: String, danger: Bool = false, action: @escaping () -> Void) -> some View {
        IconButton(symbol: symbol, danger: danger, action: action).help(help).accessibilityLabel(help)
    }

    private func detail(_ s: Server) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                field("Process") { Text(s.executable) + Text("  PID \(String(s.pid))").foregroundColor(Palette.fg2) }
                field("Ports") { Text(s.ports.map(String.init).joined(separator: ", ")) }
                field("Connected") { clients(s) }
                if let up = s.uptime { field("Running") { Text(Duration.seconds(up).formatted(.units(allowed: [.days, .hours, .minutes], maximumUnitCount: 2))) } }
                field("CPU") {
                    Text(s.cpu.map { String(format: "%.1f%%", $0) } ?? "-")
                        + Text(s.power.map { $0 >= 1000 ? String(format: "  %.1f W", $0 / 1000) : String(format: "  %.0f mW", $0) } ?? "")
                            .foregroundColor(Palette.fg2)
                }
                field("Folder") {
                    Text(s.path ?? "Unavailable").font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 6) {
                Button { open(s) } label: { Label("Open localhost:\(String(s.ports[0]))", systemImage: "arrow.up.right.square") }
                Button { jump(s) } label: { Label(s.origin ?? "Session", systemImage: "macwindow") }
                Button { reveal(s) } label: { Label("Reveal", systemImage: "folder") }.disabled(s.path == nil)
                if s.dev {
                    Button { askStop(s) } label: { Label("Stop…", systemImage: "stop.circle") }
                        .disabled(!s.canStop || model.stopping || model.pendingStop != nil)
                }
            }
            .controlSize(.small)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func field(_ label: String, @ViewBuilder _ value: () -> some View) -> some View {
        GridRow {
            Text(label).foregroundStyle(Palette.fg2).gridColumnAlignment(.leading)
            value()
        }
    }

    private func clients(_ s: Server) -> Text {
        guard let clients = s.clients else { return Text("Unavailable").foregroundColor(Palette.fg2) }
        if clients.isEmpty { return Text("None").foregroundColor(Palette.fg2) }
        let sorted = clients.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        return sorted.enumerated().reduce(Text("")) { text, entry in
            text + Text((entry.offset > 0 ? ", " : "") + entry.element.key)
                + Text(" (\(entry.element.value))").foregroundColor(Palette.fg2)
        }
    }

    private func confirm(_ s: Server) -> some View {
        HStack(spacing: 8) {
            (Text("Stop \(s.subname ?? s.repo)? ").fontWeight(.semibold)
                + Text("Sends a quit signal to \(s.executable) (PID \(String(s.pid))) on :\(s.ports.map(String.init).joined(separator: ", :")).")
                .foregroundColor(Palette.fg2))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Cancel") { model.pendingStop = nil }
            Button("Stop", role: .destructive) { model.confirmStop() }
                .buttonStyle(.borderedProminent).tint(Palette.critical)
                .disabled(model.busy || !model.servers.contains(where: s.matchesTarget))
        }
        .font(.system(size: 12)).controlSize(.small)
        .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 10)
    }

    // MARK: Other processes and footer

    private func disclosure(_ title: String, count: Int, open: Binding<Bool>, summary: String? = nil) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(Palette.line).frame(height: 1).padding(.top, 6)
            Button { open.wrappedValue.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                    Text(title).fontWeight(.medium)
                    Text(String(count))
                    Spacer()
                    if let summary { Text(summary) }
                }
                .font(.system(size: 12)).foregroundStyle(Palette.fg2)
                .padding(.horizontal, 14).frame(height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private var claudeSessions: some View {
        let sessions = model.sessions
        let idle = sessions.filter { $0.status == "Idle" }.count
        let sizes = sessions.compactMap(\.bytes)
        let total = sizes.count == sessions.count ? memory(sizes.reduce(0, +)) : "-"
        return VStack(spacing: 0) {
            disclosure("Claude Code", count: sessions.count, open: $showClaude,
                       summary: "\(idle) idle · \(total)")
            if showClaude {
                ForEach(sessions) { session in
                    sessionRow(session)
                }
                if !model.stoppedChats.isEmpty {
                    Text("Recently stopped").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.fg2).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 14).padding(.vertical, 6)
                    ForEach(model.stoppedChats) { chat in
                        HStack(spacing: 5) {
                            sessionBadge(chat.source)
                            Text(chat.project).lineLimit(1).truncationMode(.middle)
                            Text(String(chat.uuid.prefix(8))).foregroundStyle(Palette.fg2)
                            Spacer(minLength: 0)
                            icon("arrow.up.forward.app", "Resume in Claude Desktop") { model.resume(chat) }
                            icon("doc.on.doc", "Copy Terminal resume command") { copyResume(chat) }
                            icon("xmark", "Remove shortcut only") { model.forget(chat) }
                        }
                        .disabled(model.chatBusy)
                        .font(.system(size: 12)).padding(.horizontal, 14).frame(height: 36)
                    }
                }
            }
        }
        .onChange(of: showClaude) { _, open in
            if !open { model.confirmSession = nil }
        }
    }

    private func sessionBadge(_ source: String) -> some View {
        let terminal = source == "Terminal"
        let desktop = source == "Desktop"
        let tint = terminal ? Palette.ok : desktop ? Palette.critical : Palette.fg2
        return HStack(spacing: 4) {
            Image(systemName: terminal ? "terminal.fill" : desktop ? "desktopcomputer" : "app")
                .foregroundStyle(tint)
            Text(source).foregroundStyle(Palette.fg)
        }
        .font(.system(size: 10.5, weight: .medium)).lineLimit(1).fixedSize()
        .padding(.horizontal, 6).frame(height: 18)
        .overlay(Capsule().strokeBorder(Palette.line))
    }

    private func copyResume(_ chat: ClaudeChat) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(chat.resumeCommand, forType: .string)
        model.stopMessage = nil
        notice = "Copied the Terminal command for this conversation."
    }

    private func sessionRow(_ session: ClaudeSession) -> some View {
        let confirming = model.confirmSession?.id == session.id
        let idle = session.status == "Idle"
        let hasServer = dev.contains { $0.ancestors.contains(session.pid) }
        let reason = !idle ? "Only idle sessions can be stopped" :
            hasServer ? "This session has a running dev server" :
            !session.saved ? "Could not verify a saved chat in this folder" : "Stop idle session…"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.project).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        sessionBadge(session.source)
                        Text("PID " + String(session.pid)).font(.system(size: 10)).foregroundStyle(Palette.fg2)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                .help([session.project, session.title].compactMap { $0 }.joined(separator: " · "))
                HStack(spacing: 4) {
                    Circle().fill(session.status == "Working" ? Palette.ok : Palette.fg2).frame(width: 6, height: 6)
                    Text(session.status).lineLimit(1)
                }.frame(width: 62, alignment: .leading)
                Text(shortDuration(max(0, -session.started.timeIntervalSinceNow)))
                    .foregroundStyle(Palette.fg2).frame(width: 52, alignment: .trailing).help("Process uptime")
                Text(session.bytes.map(memory) ?? "-").frame(width: 68, alignment: .trailing)
                    .help("Memory excludes child processes")
                icon("doc.on.doc", "Copy Terminal resume command") {
                    if let chat = session.chat { copyResume(chat) }
                }.disabled(!session.saved)
                icon("stop.circle", reason, danger: true) {
                    model.stopMessage = nil
                    notice = nil
                    model.confirmSession = session
                }
                .disabled(!idle || hasServer || !session.saved || model.chatBusy || model.confirmSession != nil || model.pendingStop != nil || model.stopping)
            }.frame(height: 48)
            if confirming {
                Text(session.title ?? session.project).fontWeight(.medium).lineLimit(2)
                Text("Stop this idle session? Saved messages stay in Claude. Unsaved input and running tools may be lost.")
                    .foregroundStyle(Palette.fg2).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Cancel") { model.confirmSession = nil }
                    Button("Stop session", role: .destructive) { model.stopSession() }
                        .disabled(hasServer || !session.saved || !idle)
                        .buttonStyle(.borderedProminent).tint(Palette.critical)
                }.controlSize(.small).padding(.bottom, 8)
            }
        }
        .font(.system(size: 12)).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(confirming ? Palette.tint : Color.clear))
        .padding(.horizontal, 6)
    }

    private var otherProcesses: some View {
        VStack(spacing: 0) {
            disclosure("Other processes", count: other.count, open: $showOther)
            if showOther {
                ForEach(other) { s in
                    HStack(spacing: 8) {
                        AppLogo(name: s.executable)
                        Text(s.name).lineLimit(1)
                        Spacer()
                        Text(":" + s.ports.map(String.init).joined(separator: ", :")).foregroundStyle(Palette.fg2).lineLimit(1)
                        Text(s.memory.map(memory) ?? "-").frame(width: 62, alignment: .trailing)
                    }
                    .font(.system(size: 12)).padding(.leading, 32).padding(.trailing, 14).frame(height: 26)
                }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        let message = model.stopMessage ?? notice
        VStack(spacing: 0) {
            Rectangle().fill(Palette.line).frame(height: 1)
            if let message {
                HStack(spacing: 8) {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if !model.stopping {
                        Button("Dismiss") { model.stopMessage = nil; notice = nil }.buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Palette.tint)
            } else {
                if let loginError {
                    Text(loginError).foregroundStyle(Palette.critical).padding(.horizontal, 12).padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Toggle("Launch at login", isOn: Binding(get: { login }, set: changeLogin))
                        .toggleStyle(.switch).controlSize(.mini)
                    Spacer()
                    Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
            }
        }
        .font(.system(size: 12))
    }

    private func changeLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginError = SMAppService.mainApp.status == .requiresApproval ? "Allow Local Servers in System Settings > Login Items." : nil
        } catch { loginError = error.localizedDescription }
        login = SMAppService.mainApp.status == .enabled
    }

    // MARK: Actions

    private func url(_ s: Server) -> URL { URL(string: "http://localhost:\(s.ports[0])")! }

    private func open(_ s: Server) { NSWorkspace.shared.open(url(s)) }

    private func copy(_ s: Server) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url(s).absoluteString, forType: .string)
        notice = "Copied \(url(s).absoluteString)"
    }

    private func reveal(_ s: Server) {
        guard let path = s.path else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func jump(_ s: Server) {
        // The first regular app in the parent chain is the terminal or agent app that started the server.
        for pid in s.ancestors {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                NSApp.yieldActivation(to: app)
                if !app.activate() { notice = "macOS did not let \(app.localizedName ?? "the app") come to front." }
                return
            }
        }
        notice = "Could not find the app that started \(s.subname ?? s.repo)."
    }

    private func askStop(_ s: Server) {
        model.stopMessage = nil
        notice = nil
        model.confirmSession = nil
        model.pendingStop = s
    }
}

// MARK: - Small views

struct AppLogo: View {
    let name: String

    // Resolve once, without network requests or repeated Launch Services lookups.
    static let images: [String: NSImage] = {
        var icons = [String: NSImage]()
        for key in ["claude", "codex", "cursor", "docker"] {
            if let url = Bundle.module.url(forResource: key, withExtension: "svg", subdirectory: "Logos"),
               let image = NSImage(contentsOf: url) {
                icons[key] = image
            }
        }
        let workspace = NSWorkspace.shared
        for (key, id) in ["iterm": "com.googlecode.iterm2", "terminal": "com.apple.Terminal",
                          "code": "com.microsoft.VSCode", "warp": "dev.warp.Warp-Stable",
                          "ghostty": "com.mitchellh.ghostty", "wezterm": "com.github.wez.wezterm",
                          "alacritty": "org.alacritty", "spotify": "com.spotify.client"] {
            if let url = workspace.urlForApplication(withBundleIdentifier: id) {
                icons[key] = workspace.icon(forFile: url.path)
            }
        }
        return icons
    }()

    var body: some View {
        let key = Scan.isDocker(name) ? "docker" : name.lowercased()
        if let image = Self.images[key] {
            Image(nsImage: image)
                .renderingMode(key == "cursor" ? .template : .original)
                .resizable().scaledToFit().frame(width: 13, height: 13)
                .accessibilityHidden(true)
        }
    }
}

private struct OriginPill: View {
    let origin: String?
    var body: some View {
        HStack(spacing: 4) {
            if let origin { AppLogo(name: origin) }
            Text(origin ?? "Unknown")
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Palette.fg)
        .padding(.horizontal, 6).frame(height: 18)
        .overlay(Capsule().strokeBorder(Palette.line))
    }
}

private struct IconButton: View {
    let symbol: String
    let danger: Bool
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12))
                .frame(width: 23, height: 23)
                .background(RoundedRectangle(cornerRadius: 5).fill(hover ? Palette.line : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(hover && danger ? Palette.critical : hover ? Palette.fg : Palette.fg2)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }
    }
}

/// Diagonal hatch marking a server over the critical RAM threshold in the memory strip.
private struct Hatch: View {
    var body: some View {
        Canvas { context, size in
            var x: CGFloat = -size.height
            while x < size.width {
                var line = Path()
                line.move(to: CGPoint(x: x, y: size.height))
                line.addLine(to: CGPoint(x: x + size.height, y: 0))
                context.stroke(line, with: .color(.white.opacity(0.4)), lineWidth: 1.2)
                x += 4.5
            }
        }
    }
}

/// RAM over the last 30 minutes. A dashed tick marks where it first crossed the warning threshold.
struct Sparkline: View {
    let samples: [(date: Date, bytes: UInt64)]
    let color: Color
    var body: some View {
        Canvas { context, size in
            let values = samples.map(\.bytes)
            guard samples.count > 1, let high = values.max(), let low = values.min() else { return }
            let floor = Double(low) * 0.9, span = max(1, Double(high) - floor)
            let end = Date(), window: TimeInterval = 1800
            // x is time over the last 30 minutes, so sparse closed-panel samples and dense open-panel ones line up
            let point = { (i: Int) in
                CGPoint(x: 1 + CGFloat(max(0, 1 - end.timeIntervalSince(samples[i].date) / window)) * (size.width - 2),
                        y: size.height - 1.5 - CGFloat((Double(values[i]) - floor) / span) * (size.height - 3))
            }
            if let onset = values.indices.dropFirst().first(where: { values[$0] > Hygiene.ramWarn && values[$0 - 1] <= Hygiene.ramWarn }) {
                var tick = Path()
                tick.move(to: CGPoint(x: point(onset).x, y: 1))
                tick.addLine(to: CGPoint(x: point(onset).x, y: size.height - 1))
                context.stroke(tick, with: .color(Palette.fg2), style: StrokeStyle(lineWidth: 0.8, dash: [1.5, 1.5]))
            }
            var line = Path()
            line.move(to: point(0))
            for i in samples.indices.dropFirst() { line.addLine(to: point(i)) }
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.3, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}
