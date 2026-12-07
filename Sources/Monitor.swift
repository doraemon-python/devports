import Foundation
import AppKit
import ServiceManagement

/// 状態の保持と操作。@Published の更新はすべてメインスレッドで行う。
final class Monitor: ObservableObject {
    @Published private(set) var servers: [ServerEntry] = []
    @Published private(set) var routes: [ServeRoute] = []
    @Published private(set) var tailscale: TailscaleState = .unknown
    @Published private(set) var lastUpdated: Date?
    @Published var showAll = false
    @Published var busy: Set<String> = []
    /// SIGTERM 後も生きている PID（キーは一覧の PID）
    @Published var stuck: [Int32: [Int32]] = [:]
    @Published var message: String?
    @Published var confirmReset = false
    @Published private(set) var launchAtLogin = false

    private var foregroundCLI: [ProcInfo] = []
    private var scanning = false
    private var timer: Timer?

    init() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
        refresh()
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: - 表示用

    var devServers: [ServerEntry] { servers.filter { $0.isDev } }
    var otherServers: [ServerEntry] { servers.filter { !$0.isDev } }
    var funnelActive: Bool { routes.contains { $0.funnel } }

    var tailscaleAvailable: Bool {
        if case .ok = tailscale { return true }
        return false
    }

    var menuIcon: String {
        if funnelActive { return "globe" }
        if !routes.isEmpty { return "network" }
        return "server.rack"
    }

    var menuCount: String {
        let n = devServers.count
        return n == 0 ? "" : String(n)
    }

    func routes(for s: ServerEntry) -> [ServeRoute] {
        routes.filter { r in
            guard let p = r.localTargetPort else { return false }
            return s.ports.contains(p)
        }
    }

    func server(forPort port: Int?) -> ServerEntry? {
        guard let port = port else { return nil }
        return servers.first { $0.ports.contains(port) }
    }

    // MARK: - 更新

    private var pendingCompletions: [() -> Void] = []
    private var rescanRequested = false

    /// 状態を取り直す。completion は「呼び出し後に始まったスキャン」の結果が反映されてから呼ぶ
    func refresh(then completion: (() -> Void)? = nil) {
        if let c = completion { pendingCompletions.append(c) }
        if scanning {
            if completion != nil { rescanRequested = true }
            return
        }
        scanning = true
        DispatchQueue.global(qos: .utility).async {
            let snap = SystemScanner.snapshot()
            DispatchQueue.main.async {
                self.apply(snap)
                self.scanning = false
                if self.rescanRequested {
                    self.rescanRequested = false
                    self.refresh()
                    return
                }
                let callbacks = self.pendingCompletions
                self.pendingCompletions = []
                callbacks.forEach { $0() }
            }
        }
    }

    /// 停止したはずのポートが別 PID で復活していたら知らせる
    private func checkRespawn(ports: [Int], oldPIDs: Set<Int32>) {
        let portSet = Set(ports)
        guard let reborn = servers.first(where: { !oldPIDs.contains($0.pid) && !portSet.isDisjoint(with: $0.ports) }) else {
            return
        }
        let portText = reborn.ports.filter { portSet.contains($0) }.map { String($0) }.joined(separator: ", ")
        var text = "停止した直後に、ポート \(portText) で新しいプロセス（PID \(reborn.pid)）が起動しました。"
        if let job = reborn.launchdJob {
            text += "\nlaunchd の \(job.label) が自動で再起動しています。もう一度「停止」を押すと launchd ジョブごと止めます。"
        } else if let parent = reborn.parentCommand {
            text += "\n親プロセス「\(Format.shortCommand(parent, limit: 80))」が自動で再起動している可能性があります。"
        }
        message = text
    }

    private func apply(_ snap: Snapshot) {
        servers = snap.servers
        routes = snap.routes
        tailscale = snap.tailscale
        foregroundCLI = snap.tailscaleForegroundCLI
        lastUpdated = snap.date
        let alive = Set(snap.servers.map { $0.pid })
        stuck = stuck.filter { alive.contains($0.key) }
    }

    private func after(_ seconds: Double, _ block: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: block)
    }

    static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    // MARK: - プロセス停止

    func stop(_ s: ServerEntry) {
        if let job = s.launchdJob {
            stopLaunchd(s, job: job, disable: false)
            return
        }
        let key = "p\(s.pid)"
        busy.insert(key)
        let targets = s.killTargets.isEmpty ? [s.pid] : s.killTargets
        var errors: [String] = []
        for pid in targets {
            if kill(pid, SIGTERM) != 0 && errno != ESRCH {
                errors.append("PID \(pid): \(String(cString: strerror(errno)))")
            }
        }
        after(2.5) {
            let alive = targets.filter { Monitor.isAlive($0) }
            self.busy.remove(key)
            if alive.isEmpty {
                self.stuck[s.pid] = nil
            } else {
                self.stuck[s.pid] = alive
            }
            if !errors.isEmpty {
                self.message = "停止できなかったプロセスがあります\n" + errors.joined(separator: "\n")
            }
            let ports = s.ports
            let old = Set(targets)
            self.refresh(then: { self.checkRespawn(ports: ports, oldPIDs: old) })
        }
    }

    /// launchd ジョブを止める。disable=true なら次回ログイン以降も起動しないようにする
    func stopLaunchd(_ s: ServerEntry, job: LaunchdJob, disable: Bool) {
        let key = "p\(s.pid)"
        busy.insert(key)
        let targets = s.killTargets.isEmpty ? [s.pid] : s.killTargets
        DispatchQueue.global().async {
            var errors: [String] = []
            if let name = job.homebrewName, let brew = SystemScanner.brewPath {
                // brew services 管理のものは brew 経由で止める（ログイン時の自動起動も解除される）
                let r = Shell.run(brew, ["services", "stop", name], timeout: 30)
                if r.status != 0 { errors.append((r.err.isEmpty ? r.out : r.err)) }
            } else {
                if disable {
                    let r = Shell.run(SystemScanner.launchctlPath, ["disable", job.serviceTarget])
                    if r.status != 0 { errors.append("launchctl disable: " + (r.err.isEmpty ? r.out : r.err)) }
                }
                let r = Shell.run(SystemScanner.launchctlPath, ["bootout", job.serviceTarget], timeout: 30)
                let detail = (r.err + r.out).lowercased()
                // すでに止まっている場合（No such process 等）はエラー扱いしない
                if r.status != 0 && !detail.contains("no such process") && !detail.contains("could not find") {
                    errors.append("launchctl bootout: " + (r.err.isEmpty ? r.out : r.err))
                }
            }
            Thread.sleep(forTimeInterval: 1.5)
            DispatchQueue.main.async {
                let alive = targets.filter { Monitor.isAlive($0) }
                self.busy.remove(key)
                self.stuck[s.pid] = alive.isEmpty ? nil : alive
                if !errors.isEmpty {
                    let text = errors.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
                    self.message = "\(job.label) を止められませんでした\n\(text)"
                } else if disable {
                    self.message = "\(job.label) を停止し、今後は自動で起動しないようにしました。\n元に戻すには: launchctl enable \(job.serviceTarget)"
                }
                let ports = s.ports
                let old = Set(targets)
                self.refresh(then: { self.checkRespawn(ports: ports, oldPIDs: old) })
            }
        }
    }

    func forceKill(_ s: ServerEntry) {
        let key = "p\(s.pid)"
        busy.insert(key)
        let killed = stuck[s.pid] ?? s.killTargets
        for pid in killed {
            kill(pid, SIGKILL)
        }
        stuck[s.pid] = nil
        after(1.0) {
            self.busy.remove(key)
            let ports = s.ports
            let old = Set(killed + [s.pid])
            self.refresh(then: { self.checkRespawn(ports: ports, oldPIDs: old) })
        }
    }

    func stopContainers(_ s: ServerEntry) {
        guard let docker = SystemScanner.dockerPath, !s.containers.isEmpty else {
            message = "docker コマンドが見つからないか、対応するコンテナがありません"
            return
        }
        let key = "p\(s.pid)"
        busy.insert(key)
        let ids = s.containers.map { $0.id }
        DispatchQueue.global().async {
            let r = Shell.run(docker, ["stop"] + ids, timeout: 40)
            DispatchQueue.main.async {
                self.busy.remove(key)
                if r.status != 0 {
                    self.message = "docker stop に失敗しました\n" + (r.err.isEmpty ? r.out : r.err)
                }
                self.refresh()
            }
        }
    }

    // MARK: - tailscale

    func stopRoute(_ r: ServeRoute) {
        if r.foreground {
            let portStrings = [r.localTargetPort, r.port].compactMap { $0 }.map { String($0) }
            let matched = foregroundCLI.filter { p in
                p.command.split(separator: " ").contains { tok in
                    portStrings.contains { tok.hasSuffix($0) }
                }
            }
            let list = matched.isEmpty ? foregroundCLI : matched
            if list.isEmpty {
                message = "フォアグラウンドで動いている tailscale serve/funnel のプロセスが見つかりません。「すべてリセット」を試してください。"
                return
            }
            busy.insert(r.id)
            // Ctrl-C と同じ SIGINT で止めると tailscale 側が設定を片付ける
            for p in list { kill(p.pid, SIGINT) }
            after(1.5) {
                self.busy.remove(r.id)
                self.refresh()
            }
            return
        }
        guard let args = r.offArguments else { return }
        runTailscale(args, key: r.id)
    }

    func resetTailscale() {
        confirmReset = false
        for p in foregroundCLI { kill(p.pid, SIGINT) }
        runTailscale(["serve", "reset"], key: "reset")
    }

    private func runTailscale(_ args: [String], key: String) {
        guard case .ok(let cli) = tailscale else { return }
        busy.insert(key)
        DispatchQueue.global().async {
            let r = Shell.run(cli, args, timeout: 15)
            DispatchQueue.main.async {
                self.busy.remove(key)
                if r.status != 0 {
                    let detail = (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
                    self.message = "tailscale \(args.joined(separator: " ")) が失敗しました\n\(detail)"
                }
                self.refresh()
            }
        }
    }

    // MARK: - 補助操作

    @MainActor
    func openBrowser(_ s: ServerEntry, port: Int) {
        let host = s.browserHost(for: port)
        if let url = URL(string: "http://\(host):\(port)") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    @MainActor
    func selectInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @MainActor
    func revealInFinder(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @MainActor
    func openInTerminal(_ path: String) {
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: terminal,
                                configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    @MainActor
    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            message = "ログイン時の起動を設定できませんでした: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
