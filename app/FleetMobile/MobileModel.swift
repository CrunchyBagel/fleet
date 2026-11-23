import Foundation
import SwiftUI

/// Everything the phone shows. Polls every host itself (the phone is a
/// control machine: it holds a key every Mac accepts, and the Macs need no
/// keys to each other), so `status --json` and `hosts --info-local` run on
/// each host directly and the results are merged here.
@MainActor
final class MobileModel: ObservableObject {
    @AppStorage("username") var username = ""
    @AppStorage("hostsJSON") private var hostsJSON = "[]"
    @Published var sessions: [Session] = []
    @Published var infos: [String: HostInfo] = [:]
    @Published var down: [String: String] = [:]
    @Published var projects: [String: [ProjectEntry]] = [:]
    @Published var lastRefresh: Date?
    @Published var error: String?
    @Published var note: String?                            // an action's outcome worth reading (reload), not an error
    @Published var busy: String?
    @Published var icons: [String: UIImage] = [:]          // Session.projectKey -> its app icon, kept while the app runs
    private var iconAsked: Set<String> = []                // "projectKey host": each host is asked once per project
    @Published var models: [String: ModelsList] = [:]
    @Published var doctor: [String: [DoctorLine]] = [:]
    @Published var doctorText: [String: String] = [:]
    @Published var doctorRunning: Set<String> = []

    private var runner: SSHRunner?
    private var runnerUser = ""

    var hosts: [String] {
        get { (try? JSONDecoder().decode([String].self, from: Data(hostsJSON.utf8))) ?? [] }
        set { hostsJSON = String(decoding: (try? JSONEncoder().encode(newValue)) ?? Data("[]".utf8), as: UTF8.self); objectWillChange.send() }
    }
    var setupComplete: Bool { !username.isEmpty && !hosts.isEmpty && KeyStore.hasKey }

    func ssh() -> SSHRunner {
        if let r = runner, runnerUser == username { return r }
        let r = SSHRunner(username: username); runner = r; runnerUser = username
        return r
    }

    /// The host list in the Mac app's order: the ones answering as `fleet
    /// hosts info` sorts them (desktops before laptops, then by chip, then
    /// fewer sessions), then the ones down, then the ones not heard from yet.
    var orderedHosts: [String] {
        let list = hosts
        func key(_ h: String) -> (Int, Int, Int, Int, Int) {
            let at = list.firstIndex(of: h) ?? 0
            if down[h] != nil { return (1, 0, 0, 0, at) }
            guard let i = infos[h] else { return (2, 0, 0, 0, at) }
            return (0, i.laptop ? 1 : 0, -i.chipScore, sessions.filter { $0.host == h }.count, at)
        }
        return list.sorted { key($0) < key($1) }
    }

    func sessions(on host: String) -> [Session] { sessions.filter { $0.host == host }.sorted { ($0.project, $0.name) < ($1.project, $1.name) } }
    func session(id: String) -> Session? { sessions.first { $0.id == id } }
    var usage: UsageLimits? { UsageLimits.freshest(in: sessions) }
    var needsYou: [Session] { sessions.filter { $0.state == "blocked" }.sorted { ($0.shownTime ?? .distantPast) < ($1.shownTime ?? .distantPast) } }

    /// Hosts with a request in flight. Each host is asked on its own and its
    /// section updates as soon as it answers, so one slow or unreachable Mac
    /// never holds up the others.
    @Published private(set) var inFlight: Set<String> = []
    /// Failures in a row per host. One is a blip (a dropped connection, a
    /// slow answer): the last good sessions stay; the second marks it down.
    private var failures: [String: Int] = [:]
    var refreshing: Bool { !inFlight.isEmpty }
    /// Asked but not answered yet (first load): the section shows a spinner.
    func loading(_ host: String) -> Bool { inFlight.contains(host) && infos[host] == nil && down[host] == nil }

    /// Ask every host at once; returns when all have answered. A host still
    /// busy from the last round is left to finish.
    func refresh() async {
        guard setupComplete else { return }
        let list = hosts
        sessions.removeAll { !list.contains($0.host) }
        await withTaskGroup(of: Void.self) { g in
            for h in list { g.addTask { await self.refresh(host: h) } }
        }
    }

    /// One host: `status --json` (and `hosts --info-local` until it has
    /// answered once, it only changes with the hardware), applied as it lands.
    func refresh(host h: String) async {
        guard setupComplete, !inFlight.contains(h) else { return }
        inFlight.insert(h); defer { inFlight.remove(h) }
        let r = ssh()
        do {
            async let status = r.fleet(on: h, ["status", "--json"], timeout: .seconds(15))
            if infos[h] == nil {
                let out = try await r.fleet(on: h, ["hosts", "--info-local"], timeout: .seconds(12))
                infos[h] = try JSONDecoder().decode(HostInfo.self, from: Data(out.utf8))
            }
            let s = try JSONDecoder().decode([Session].self, from: Data(try await status.utf8)).filter(\.managed)
            sessions = sessions.filter { $0.host != h } + s
            down[h] = nil; failures[h] = 0
            lastRefresh = Date()
        } catch {
            let n = (failures[h] ?? 0) + 1
            failures[h] = n
            if n >= 2 || (infos[h] == nil && !sessions.contains { $0.host == h }) {
                sessions.removeAll { $0.host == h }
                down[h] = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
    }

    func loadProjects(on host: String) async {
        do {
            let out = try await ssh().fleet(on: host, ["projects", "--json"])
            projects[host] = try JSONDecoder().decode(ProjectsList.self, from: Data(out.utf8)).projects
        } catch { self.error = "projects on \(host): \(error.localizedDescription)" }
    }

    /// The project's app icon (`fleet icon --local` on the host), as the Mac
    /// app does: one answer serves every Mac with that repo, and a host
    /// without one is not asked again.
    func loadIcon(key: String, host: String, project: String) {
        guard icons[key] == nil, iconAsked.insert(key + " " + host).inserted else { return }
        Task {
            guard let out = try? await ssh().fleet(on: host, ["icon", "--local", project], timeout: .seconds(20)),
                  let data = Data(base64Encoded: out.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let image = UIImage(data: data) else { return }
            icons[key] = image
        }
    }
    func loadIcon(for s: Session) { loadIcon(key: s.projectKey, host: s.host, project: s.project) }

    /// What Claude Code on the host can start with. Never an error: unknown means Automatic only.
    func loadModels(on host: String) async {
        guard models[host] == nil else { return }
        let out = try? await ssh().fleet(on: host, ["models", "--local"])
        models[host] = out.flatMap { try? JSONDecoder().decode(ModelsList.self, from: Data($0.utf8)) } ?? .unknown
    }

    /// Earlier conversations in the project there, for New session's Resume.
    func history(on host: String, project: String) async throws -> [HistoryEntry] {
        let out = try await ssh().fleet(on: host, ["history", "--local", project], timeout: .seconds(30))
        return try JSONDecoder().decode([HistoryEntry].self, from: Data(out.utf8))
    }

    /// `fleet doctor --local` there: read-only, exit 1 meaning "has FAILs".
    func runDoctor(on host: String) async {
        guard doctorRunning.insert(host).inserted else { return }
        defer { doctorRunning.remove(host) }
        do {
            let out = try await ssh().fleet(on: host, ["doctor", "--local"], tolerate: true, timeout: .seconds(60))
            doctorText[host] = out; doctor[host] = DoctorLine.parse(out)
        } catch { self.error = "doctor: \(error.localizedDescription)" }
    }

    /// `fleet new --local` there, with `--model` and `--resume` as the Mac
    /// app passes them; throws so the sheet can stay up and say why.
    func newSession(on host: String, project: String, name: String?, model: String? = nil, resume: String? = nil) async throws {
        var args = ["new", "--local", project]
        if let n = name, !n.isEmpty { args.append(n) }
        if let m = model, !m.isEmpty { args += ["--model", m] }
        if let r = resume, !r.isEmpty { args += ["--resume", r] }
        _ = try await ssh().fleet(on: host, args, timeout: .seconds(40))
        await refresh(host: host)
    }

    /// `fleet rename --local` on the session's host: it becomes
    /// <project>-<name> there and in the Claude apps. fleet's note when the
    /// agent was busy (its Claude Code name is unchanged) goes to the banner.
    func renameSession(_ s: Session, to name: String) async {
        busy = "Renaming \(s.title)…"; defer { busy = nil }
        do {
            let out = try await ssh().fleet(on: s.host, ["rename", "--local", s.session, name], timeout: .seconds(30))
            if let note = out.split(separator: "\n").first(where: { $0.contains("/rename") }) {
                self.error = note.trimmingCharacters(in: .whitespaces)
            }
            await refresh(host: s.host)
        } catch { self.error = "rename: \(error.localizedDescription)" }
    }

    /// `fleet reload --local` on the host: /reload-plugins, or with `mcp`
    /// `/mcp reconnect all`, typed into the agent between turns (Claude Code
    /// refuses /reload-plugins over Remote Control, so the Claude app can
    /// not). `s` nil = every fleet session on `host`. A FAIL goes to the
    /// banner as an error; otherwise what fleet did or skipped, as a note.
    func reload(_ s: Session?, host: String, mcp: Bool) async {
        busy = (mcp ? "Reconnecting MCP servers" : "Reloading plugins") + (s.map { " in \($0.title)…" } ?? " on \(host)…")
        defer { busy = nil }
        error = nil; note = nil
        var args = ["reload", "--local"] + (mcp ? ["--mcp", "all"] : [])
        args += s.map { [$0.session] } ?? ["--all"]
        do {
            let out = try await ssh().fleet(on: host, args, tolerate: true, timeout: .seconds(30))
            let lines = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let fails = lines.filter { $0.hasPrefix("FAIL") }
            let said = lines.filter { $0.hasPrefix("ok") || $0.hasPrefix("·") }
                .map { $0.drop(while: { $0 != " " }).trimmingCharacters(in: .whitespaces) }
            if !fails.isEmpty { self.error = (fails + said).joined(separator: "\n") }
            else { note = said.isEmpty ? "No fleet sessions to reload" : said.joined(separator: "\n") }
        } catch { self.error = "reload: \(error.localizedDescription)" }
    }

    func endSession(_ s: Session) async {
        busy = "Ending \(s.title): asking the agent to exit…"; defer { busy = nil }
        do { _ = try await ssh().fleet(on: s.host, ["kill", "--local", s.session], timeout: .seconds(30)); await refresh(host: s.host) }
        catch { self.error = "end: \(error.localizedDescription)" }
    }

    /// Onboarding: learn the host list from one Mac (`fleet hosts`).
    func discoverHosts(from entry: String) async throws -> [String] {
        let out = try await ssh().fleet(on: entry, ["hosts"])
        let names = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("(") }
        return names.isEmpty ? [entry] : names
    }

    /// Settings: ask the Macs already known, answering ones first, for the
    /// current list; the first that answers wins. Returns it and who said so.
    func refreshHosts() async throws -> ([String], String) {
        let order = hosts.filter { down[$0] == nil } + hosts.filter { down[$0] != nil }
        var last: Error = SSHRunner.RemoteError(host: "hosts", message: "none to ask")
        for h in order {
            do { return (try await discoverHosts(from: h), h) } catch { last = error }
        }
        throw last
    }

    func resetConnections() { Task { await runner?.disconnectAll() } }
}

extension HostInfo {
    /// The CLI's power score for `hosts info` (hostinfo_rows): generation
    /// M1..M4 times two plus tier base/Pro/Max/Ultra = 0..3.
    var chipScore: Int {
        let gen = chip.firstMatch(of: /M([0-9]+)/).flatMap { Int($0.1) } ?? 0
        let tier = chip.contains("Ultra") ? 3 : chip.contains("Max") ? 2 : chip.contains("Pro") ? 1 : 0
        return gen * 2 + tier
    }
}

extension UsageLimits {
    /// One account across the fleet: the freshest snapshot with limits wins.
    static func freshest(in sessions: [Session]) -> UsageLimits? {
        guard let s = sessions.filter({ $0.hasStats && (($0.limit5h ?? -1) >= 0 || ($0.limit7d ?? -1) >= 0) })
                .max(by: { ($0.statsTs ?? 0) < ($1.statsTs ?? 0) }) else { return nil }
        func date(_ t: Int?) -> Date? { (t ?? 0) > 0 ? Date(timeIntervalSince1970: TimeInterval(t!)) : nil }
        return UsageLimits(fiveHour: (s.limit5h ?? -1) >= 0 ? s.limit5h : nil, fiveHourResets: date(s.limit5hReset),
                           sevenDay: (s.limit7d ?? -1) >= 0 ? s.limit7d : nil, sevenDayResets: date(s.limit7dReset),
                           at: Date(timeIntervalSince1970: TimeInterval(s.statsTs ?? 0)))
    }
}
