import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: FleetModel
    @Environment(\.openWindow) private var openWindow
    @State private var collapsed: Set<String> = []      // machines the user folded; everything starts expanded
    @State private var query = ""                        // sidebar search (⌘F)
    @State private var renameText = ""                   // the Rename dialog's field

    func expanded(_ host: String) -> Binding<Bool> {
        Binding(get: { !collapsed.contains(host) },
                set: { open in if open { collapsed.remove(host) } else { collapsed.insert(host) } })
    }

    /// The tree as plain rows, a folded machine's sessions left out. Sessions
    /// used to sit in a DisclosureGroup per machine; the outline view behind
    /// that strands the selected row's cell whenever rows around it come or
    /// go (a stale copy drawn over its neighbour until the next change), with
    /// or without animations or an id on the group. A flat list does not.
    private var rows: [SidebarRow] {
        var out: [SidebarRow] = []
        for node in model.tree(matching: query) {
            guard case .host(let h) = node.item else { continue }
            out.append(.host(h, foldable: node.children != nil))      // not answering: nothing beneath
            guard let kids = node.children, !collapsed.contains(h) else { continue }
            for k in kids { if case .session(let id) = k.item { out.append(.session(id)) } }
            if query.isEmpty { out.append(.newSession(h)) }                  // one click to start one, under every machine
        }
        return out
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selected) {
                Label("Overview", systemImage: "square.grid.2x2").tag(Item.overview)
                // The tag goes after .badge: under it the List no longer sees the tag and the row cannot be selected.
                Label("Claude Setup", systemImage: "slider.horizontal.3")
                    .badge(model.claudeSetup?.differing ?? 0)
                    .help("How the Macs' Claude Code setups differ")
                    .tag(Item.claudeSetup)
                Section("Machines") {
                    // Flat rows, not DisclosureGroups: see `rows`.
                    ForEach(rows) { row in
                        switch row {
                        case .host(let h, let foldable):
                            HostRow(host: h, expanded: foldable ? expanded(h) : nil).tag(Item.host(h))
                                .contextMenu { HostMenu(host: h) }
                        case .session(let id):
                            if let s = model.session(id: id) {
                                SessionRow(session: s).padding(.leading, 18).tag(Item.session(id))
                                    .contextMenu { SessionMenu(session: s) }
                            }
                        case .newSession(let h):
                            Button { model.newSessionOn = NewSessionTarget(host: h) } label: {
                                HStack(spacing: 8) {     // same shape as SessionRow so it lines up
                                    Image(systemName: "plus.circle").frame(width: 28)
                                    Text("New session…")
                                }
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain).padding(.leading, 18)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $query, placement: .sidebar, prompt: "Project, branch or session")
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
            .sheet(item: $model.newSessionOn) { t in NewSessionSheet(host: t.host) }
            .overlay {
                if model.hosts.hosts.isEmpty && model.hosts.down.isEmpty && model.lastRefresh != nil {
                    Text("No hosts. Run `fleet hosts add`.").foregroundStyle(.secondary)
                }
            }
        } detail: {
            switch model.selected {
            case .host(let h): HostView(host: h)
            case .session(let id):
                if let s = model.session(id: id) { SessionView(session: s) }
                else { ContentUnavailableView("Session ended", systemImage: "moon.zzz", description: Text("It is no longer in Fleet's list.")) }
            case .claudeSetup: ClaudeSetupView()
            case .overview, nil: Overview(selected: $model.selected)
            }
        }
        .onAppear { model.openMain = { openWindow(id: "main") } }
        .confirmationDialog(
            "End \(model.confirmEnd?.title ?? "") on \(model.confirmEnd?.host ?? "")?",
            isPresented: Binding(get: { model.confirmEnd != nil }, set: { if !$0 { model.confirmEnd = nil } }),
            presenting: model.confirmEnd
        ) { s in
            Button("End Session", role: .destructive) { model.endSession(s) }
        } message: { s in
            Text(s.worktree
                 ? "The agent is asked to exit (a running turn is interrupted), then the tmux session is closed. The worktree and its branch stay; fleet reap removes it once merged."
                 : "The agent is asked to exit (a running turn is interrupted), then the tmux session is closed. Uncommitted work in the checkout is untouched.")
        }
        .alert(
            "Rename \(model.renaming?.title ?? "")",
            isPresented: Binding(get: { model.renaming != nil }, set: { if !$0 { model.renaming = nil } }),
            presenting: model.renaming
        ) { s in
            TextField("Name", text: $renameText)
            Button("Rename") {
                let n = renameText.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty && n != s.name { model.renameSession(s, to: n) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { s in
            Text("It becomes \(s.project)-<name> on \(s.host), and \(s.host)-\(s.project)-<name> in the Claude apps.")
        }
        .onChange(of: model.renaming?.id) { _, _ in renameText = model.renaming.map { $0.name == "main" ? "" : $0.name } ?? "" }
        .confirmationDialog(
            "Move \(model.confirmMove?.session.title ?? "") to \(model.confirmMove?.target ?? "")?",
            isPresented: Binding(get: { model.confirmMove != nil }, set: { if !$0 { model.confirmMove = nil } }),
            presenting: model.confirmMove
        ) { m in
            Button("Move Session") { model.moveSession(m.session, to: m.target) }
        } message: { m in
            Text("The agent writes a handoff note, this session on \(m.session.host) ends, and a new one starts on \(m.target) with the note, on \(m.session.branch) as pushed.")
        }
        .toolbar {
            ToolbarItem {
                Button { model.refreshNow() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh (⌘R)")
                    .disabled(model.refreshing)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let h = model.screenSharingTest {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Testing connection to \(h)…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
            }
            if let e = model.actionError ?? model.lastError {
                HStack(alignment: .top, spacing: 8) {
                    Text(e).font(.caption).foregroundStyle(.red).lineLimit(6).textSelection(.enabled)
                    Spacer()
                    if model.actionError != nil {
                        Button { model.actionError = nil } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss")
                    }
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
            } else if let n = model.actionNote {
                HStack(alignment: .top, spacing: 8) {
                    Text(n).font(.caption).foregroundStyle(.secondary).lineLimit(6).textSelection(.enabled)
                    Spacer()
                    Button { model.actionNote = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss")
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
            }
        }
    }
}

private enum SidebarRow: Identifiable {
    case host(String, foldable: Bool)
    case session(String)          // Session.id
    case newSession(String)       // the machine it would start on
    var id: String {
        switch self {
        case .host(let h, _): return "host/\(h)"
        case .session(let s): return "session/\(s)"
        case .newSession(let h): return "new/\(h)"
        }
    }
}

/// Right-click on a session in the sidebar.
struct SessionMenu: View {
    @EnvironmentObject var model: FleetModel
    let session: Session
    var body: some View {
        Button("Attach") { model.attach(session) }
        Button("Shell Here") { model.shell(on: session.host, dir: session.path) }
        Button("Open Checkout Here") { model.open(session) }
        if let cu = session.claudeURL { Button("Open in Claude") { NSWorkspace.shared.open(cu) } }
        if let gh = session.githubURL { Button("GitHub") { NSWorkspace.shared.open(gh) } }
        Button("Copy Path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(session.path, forType: .string) }
        Menu("Move To") {
            if let b = session.moveBlocker {
                Text("Can't move yet: \(b)")
            } else if let mt = model.moveTargets[session.id] {
                ForEach(mt.targets) { t in
                    Button(t.ok ? t.host : "\(t.host): \(t.why)") { model.confirmMove = PendingMove(session: session, target: t.host) }
                        .disabled(!t.ok)
                }
            } else {
                Button("Show Session to Find Macs…") { model.selected = .session(session.id) }   // its screen loads the targets
            }
        }
        .disabled(model.busy[session.id] != nil)
        Divider()
        Button("Rename…") { model.renaming = session }
            .disabled(session.worktree || model.busy[session.id] != nil)
        ReloadItems(session: session)
        Button("End Session…") { model.confirmEnd = session }
    }
}

/// Typed into the agent by fleet (Claude Code will not take /reload-plugins
/// over Remote Control); between turns only, fleet says when it skipped.
struct ReloadItems: View {
    @EnvironmentObject var model: FleetModel
    let session: Session?
    var body: some View {
        Button("Reload Plugins") { model.reload(session) }
            .disabled(session == nil || model.busy[session?.id ?? ""] != nil)
            .help("Types /reload-plugins into the agent when its turn is over")
        Button("Reconnect MCP Servers") { model.reload(session, mcp: "all") }
            .disabled(session == nil || model.busy[session?.id ?? ""] != nil)
            .help("Types /mcp reconnect all into the agent when its turn is over")
    }
}

/// Right-click on a machine in the sidebar.
struct HostMenu: View {
    @EnvironmentObject var model: FleetModel
    let host: String
    var body: some View {
        let down = model.downReason(for: host) != nil
        Button("New Session…") { model.newSessionOn = NewSessionTarget(host: host) }.disabled(down)
        Button("Shell") { model.shell(on: host) }.disabled(down)
        if !model.isSelf(host) { Button("Screen Sharing") { model.screenShare(host) }.disabled(down) }
        Divider()
        Button("Reload Plugins in All Sessions") { model.reload(nil, hosts: [host]) }.disabled(down)
        Button("Reconnect MCP Servers in All Sessions") { model.reload(nil, hosts: [host], mcp: "all") }.disabled(down)
        Divider()
        Button("Run Doctor") { model.runDoctor(on: host) }
        Button("Update Fleet…") { model.updateFleet(on: host) }.disabled(down)
    }
}

struct HostRow: View {
    @EnvironmentObject var model: FleetModel
    let host: String
    var expanded: Binding<Bool>? = nil      // the sidebar's fold chevron; nil = nothing to fold
    @State private var hovering = false
    var body: some View {
        let down = model.downReason(for: host)
        HStack {
            if let expanded {
                Button { expanded.wrappedValue.toggle() } label: {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                        .frame(width: 12, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Image(systemName: model.info(for: host)?.symbol ?? "desktopcomputer")
                .foregroundStyle(down == nil ? .primary : .secondary)
            Text(host).fontWeight(.semibold).foregroundStyle(down == nil ? .primary : .secondary)
            Spacer()
            if hovering && down == nil && !model.isSelf(host) {       // Screen Sharing without opening the machine first
                Button { model.screenShare(host) } label: { Image(systemName: "display") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Screen Sharing to \(host)")
            }
            if model.loading.contains(host) {
                ProgressView().controlSize(.mini).help("Asking \(host)…")
            } else if down != nil {
                Image(systemName: "bolt.slash").foregroundStyle(.secondary).help(down!)
            } else {
                let n = model.sessions(on: host).filter { $0.state == "blocked" }.count
                if n > 0 { Text("\(n)").font(.caption).foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(.orange)) }
            }
        }
        .onHover { hovering = $0 }
    }
}

struct SessionRow: View {
    let session: Session
    var body: some View {
        HStack(spacing: 8) {
            ProjectIcon(session: session)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    // The session's own name first, the project after it and the first to
                    // give way: the icon already says which project it is.
                    if session.name == "main" {
                        Text(session.project).lineLimit(1)
                    } else {
                        Text(session.name).lineLimit(1).layoutPriority(1)
                        Text(session.project).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    ModelTag(session: session)
                    if !session.attachedFrom.isEmpty { Image(systemName: "rectangle.connected.to.line.below").foregroundStyle(.secondary).help("attached: \(session.attachedFrom.joined(separator: ", "))") }
                }
                // Always a second line: the List caches row heights, and a row that
                // grows when a prompt first appears is drawn over its neighbour.
                Text(session.doing ?? session.branch).font(.caption).lineLimit(1)
                    .foregroundStyle(session.doing != nil && session.state == "blocked" ? Color.orange : Color.secondary)
            }
        }
        .help(session.title)
    }
}
