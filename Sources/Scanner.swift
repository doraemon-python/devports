import Foundation

/// 外部コマンド実行
enum Shell {
    struct Result {
        let status: Int32
        let out: String
        let err: String
    }

    final class DataBox { var data = Data() }

    static func firstExecutable(_ candidates: [String]) -> String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 8) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return Result(status: -1, out: "", err: error.localizedDescription)
        }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

        let errBox = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        killer.cancel()
        return Result(status: p.terminationStatus,
                      out: String(decoding: outData, as: UTF8.self),
                      err: String(decoding: errBox.data, as: UTF8.self))
    }
}

/// プロセス・ポート・tailscale・docker の状態を集める（バックグラウンドスレッドで呼ぶ）
enum SystemScanner {
    static let myUID = getuid()
    static let myPID = getpid()

    static let lsofPath = Shell.firstExecutable(["/usr/sbin/lsof", "/usr/bin/lsof"]) ?? "/usr/sbin/lsof"
    static let psPath = Shell.firstExecutable(["/bin/ps", "/usr/bin/ps"]) ?? "/bin/ps"

    static let tailscaleCandidates = [
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    static var dockerCandidates: [String] {
        [
            "/usr/local/bin/docker",
            "/opt/homebrew/bin/docker",
            NSHomeDirectory() + "/.orbstack/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker",
        ]
    }

    // MARK: - snapshot

    static func snapshot() -> Snapshot {
        let procs = listProcesses()
        var byPID: [Int32: ProcInfo] = [:]
        var children: [Int32: [Int32]] = [:]
        for p in procs {
            byPID[p.pid] = p
            children[p.ppid, default: []].append(p.pid)
        }

        let listeners = listListeners()
        let cwds = currentDirectories(Array(listeners.keys))

        let needsDocker = listeners.values.contains { isContainerHostName($0.name) }
        let containers = needsDocker ? listContainers() : []

        // 親を辿った一番上が launchd 直下なら launchd ジョブの可能性がある
        var topOf: [Int32: Int32] = [:]
        var parentsOf: [Int32: [ProcInfo]] = [:]
        for pid in listeners.keys {
            let parents = runnerParents(of: pid, byPID: byPID)
            parentsOf[pid] = parents
            topOf[pid] = parents.last?.pid ?? pid
        }
        let needsLaunchd = topOf.values.contains { byPID[$0]?.ppid == 1 }
        let launchdLabels = needsLaunchd ? launchdJobs() : [:]
        var jobCache: [String: LaunchdJob] = [:]

        var servers: [ServerEntry] = []
        for (pid, info) in listeners where pid != myPID {
            let proc = byPID[pid]
            let command = proc?.command ?? info.name
            let parents = parentsOf[pid] ?? []
            let top = topOf[pid] ?? pid

            var job: LaunchdJob?
            if let label = launchdLabels[top] ?? launchdLabels[pid], !label.hasPrefix("com.apple.") {
                if let cached = jobCache[label] {
                    job = cached
                } else {
                    let detail = launchdDetail(label: label)
                    jobCache[label] = detail
                    job = detail
                }
            }
            let parentCommand: String?
            if let topProc = byPID[top] {
                parentCommand = topProc.ppid == 1 ? "launchd" : byPID[topProc.ppid]?.command
            } else {
                parentCommand = nil
            }
            let targets = subtree(of: top, children: children).filter { p in
                p == pid || byPID[p]?.uid == myUID
            }
            let containerHost = isContainerHostName(info.name)
            let ports = Set(info.addrs.map { $0.port })
            let matched = containerHost ? containers.filter { !ports.isDisjoint(with: $0.ports) } : []
            servers.append(ServerEntry(
                pid: pid,
                name: info.name,
                addresses: info.addrs,
                command: command,
                cwd: cwds[pid],
                elapsed: proc?.elapsed ?? "",
                runnerParents: parents,
                killTargets: targets,
                isDev: classifyDev(command: command, name: info.name),
                isContainerHost: containerHost,
                containers: matched,
                launchdJob: job,
                parentCommand: parentCommand
            ))
        }
        servers.sort { a, b in
            (a.ports.first ?? 0, a.pid) < (b.ports.first ?? 0, b.pid)
        }

        let (state, routes) = tailscaleRoutes()
        let fgCLI = procs.filter { $0.uid == myUID && isTailscaleServeCLI($0.command) }

        return Snapshot(servers: servers, routes: routes, tailscale: state,
                        tailscaleForegroundCLI: fgCLI, date: Date())
    }

    // MARK: - ps

    static func listProcesses() -> [ProcInfo] {
        // BSD ps では "pid=,ppid=" とまとめると見出し扱いになるので -o を分ける
        let r = Shell.run(psPath, ["-axww", "-o", "pid=", "-o", "ppid=", "-o", "uid=", "-o", "etime=", "-o", "command="])
        var result: [ProcInfo] = []
        for line in r.out.split(separator: "\n") {
            guard let parsed = splitFields(line, count: 4),
                  let pid = Int32(parsed.fields[0]),
                  let ppid = Int32(parsed.fields[1]),
                  let uid = UInt32(parsed.fields[2]) else { continue }
            result.append(ProcInfo(pid: pid, ppid: ppid, uid: uid, elapsed: parsed.fields[3], command: parsed.rest))
        }
        return result
    }

    static func splitFields(_ s: Substring, count n: Int) -> (fields: [String], rest: String)? {
        var fields: [String] = []
        var idx = s.startIndex
        for _ in 0..<n {
            while idx < s.endIndex, s[idx] == " " || s[idx] == "\t" { idx = s.index(after: idx) }
            let start = idx
            while idx < s.endIndex, s[idx] != " " && s[idx] != "\t" { idx = s.index(after: idx) }
            if start == idx { return nil }
            fields.append(String(s[start..<idx]))
        }
        let rest = s[idx...].trimmingCharacters(in: .whitespaces)
        return (fields, rest)
    }

    // MARK: - lsof

    struct ListenerInfo {
        var name: String
        var addrs: [ListenAddr]
    }

    static func listListeners() -> [Int32: ListenerInfo] {
        let r = Shell.run(lsofPath, ["+c", "0", "-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"])
        var map: [Int32: ListenerInfo] = [:]
        var pid: Int32 = -1
        var name = ""
        for raw in r.out.split(separator: "\n") {
            guard let tag = raw.first else { continue }
            let value = String(raw.dropFirst())
            switch tag {
            case "p":
                pid = Int32(value) ?? -1
                name = ""
            case "c":
                name = value.replacingOccurrences(of: "\\x20", with: " ")
            case "n":
                guard pid > 0, let addr = parseAddr(value) else { continue }
                var info = map[pid] ?? ListenerInfo(name: name, addrs: [])
                if info.name.isEmpty { info.name = name }
                if !info.addrs.contains(addr) { info.addrs.append(addr) }
                map[pid] = info
            default:
                break
            }
        }
        return map
    }

    static func parseAddr(_ s: String) -> ListenAddr? {
        guard let idx = s.lastIndex(of: ":"),
              let port = Int(s[s.index(after: idx)...]) else { return nil }
        return ListenAddr(host: String(s[..<idx]), port: port)
    }

    static func currentDirectories(_ pids: [Int32]) -> [Int32: String] {
        guard !pids.isEmpty else { return [:] }
        let list = pids.map { String($0) }.joined(separator: ",")
        let r = Shell.run(lsofPath, ["-a", "-d", "cwd", "-p", list, "-Fpn"])
        var map: [Int32: String] = [:]
        var pid: Int32 = -1
        for raw in r.out.split(separator: "\n") {
            guard let tag = raw.first else { continue }
            let value = String(raw.dropFirst())
            if tag == "p" { pid = Int32(value) ?? -1 }
            else if tag == "n", pid > 0 { map[pid] = value }
        }
        return map
    }

    // MARK: - プロセスツリー

    static let runnerNames: Set<String> = [
        "npm", "npx", "pnpm", "pnpx", "yarn", "bun", "bunx", "deno", "turbo", "concurrently",
        "nodemon", "nx", "lerna", "npm-run-all", "run-p", "run-s", "cross-env", "dotenv",
        "tsx", "ts-node-dev", "make", "bundle", "foreman", "overmind", "honcho", "poetry",
        "uv", "pipenv", "cargo-watch", "watchexec", "air", "wrangler", "vercel", "netlify",
    ]
    static let shellNames: Set<String> = ["sh", "bash", "zsh", "dash", "fish"]

    static func basename(_ s: String) -> String { (s as NSString).lastPathComponent }

    static func isRunner(_ command: String) -> Bool {
        let tokens = command.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true).map(String.init)
        guard let first = tokens.first else { return false }
        let firstBase = basename(first)
        // sh -c "vite" のようなスクリプト実行シェル（対話シェル "-zsh" は対象外）
        if shellNames.contains(firstBase) {
            return tokens.dropFirst().prefix(3).contains { t in
                t.hasPrefix("-") && !t.hasPrefix("--") && t.contains("c")
            }
        }
        // node /opt/homebrew/bin/npm run dev のようなケースも拾うため先頭 3 トークンを見る
        return tokens.prefix(3).contains { runnerNames.contains(basename($0)) }
    }

    static func runnerParents(of pid: Int32, byPID: [Int32: ProcInfo]) -> [ProcInfo] {
        var result: [ProcInfo] = []
        var current = byPID[pid]?.ppid ?? 0
        var depth = 0
        while current > 1, depth < 6, current != myPID,
              let p = byPID[current], p.uid == myUID, isRunner(p.command) {
            result.append(p)
            current = p.ppid
            depth += 1
        }
        return result
    }

    static func subtree(of root: Int32, children: [Int32: [Int32]]) -> [Int32] {
        var out: [Int32] = []
        var stack = [root]
        var seen = Set<Int32>()
        while let p = stack.popLast() {
            guard seen.insert(p).inserted else { continue }
            if p != myPID { out.append(p) }
            stack.append(contentsOf: children[p] ?? [])
        }
        return out
    }

    // MARK: - 分類

    static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"]
    static let appDevKeywords = ["docker", "orbstack", "ollama", "postgres", "mysql", "redis", "mongo",
                                 "node", "python", "ruby", "java", "deno", "bun", "colima", "lima", "vpnkit"]

    static func classifyDev(command: String, name: String) -> Bool {
        if systemPrefixes.contains(where: { command.hasPrefix($0) }) { return false }
        if command.contains(".app/Contents/") {
            let n = name.lowercased()
            return appDevKeywords.contains { n.contains($0) }
        }
        return true
    }

    static func isContainerHostName(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("docker") || n.contains("orbstack") || n.contains("vpnkit")
            || n.contains("limactl") || n.contains("colima")
    }

    // MARK: - launchd

    static let launchctlPath = "/bin/launchctl"

    /// `launchctl list`（ログイン中ユーザーのジョブ）から PID → ラベル
    static func launchdJobs() -> [Int32: String] {
        let r = Shell.run(launchctlPath, ["list"], timeout: 5)
        var map: [Int32: String] = [:]
        for line in r.out.split(separator: "\n") {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 3, let pid = Int32(cols[0].trimmingCharacters(in: .whitespaces)) else { continue }
            map[pid] = String(cols[2]).trimmingCharacters(in: .whitespaces)
        }
        return map
    }

    /// `launchctl print gui/<uid>/<label>` から plist の場所と自動起動の設定を読む
    static func launchdDetail(label: String) -> LaunchdJob {
        let r = Shell.run(launchctlPath, ["print", "gui/\(myUID)/\(label)"], timeout: 5)
        var path: String?
        var properties: String?
        for line in r.out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if path == nil, t.hasPrefix("path = ") {
                path = String(t.dropFirst("path = ".count))
            }
            if properties == nil, t.hasPrefix("properties = ") {
                properties = t
            }
        }
        let props = properties ?? ""
        return LaunchdJob(label: label, plistPath: path,
                          keepAlive: props.contains("keepalive"),
                          runAtLoad: props.contains("runatload"))
    }

    static var brewPath: String? {
        Shell.firstExecutable(["/opt/homebrew/bin/brew", "/usr/local/bin/brew"])
    }

    // MARK: - docker

    static func listContainers() -> [ContainerInfo] {
        guard let docker = Shell.firstExecutable(dockerCandidates) else { return [] }
        let r = Shell.run(docker, ["ps", "--format", "{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Ports}}"], timeout: 5)
        guard r.status == 0 else { return [] }
        var result: [ContainerInfo] = []
        for line in r.out.split(separator: "\n") {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 4 else { continue }
            var ports = Set<Int>()
            // 例: "0.0.0.0:5432->5432/tcp, [::]:5432->5432/tcp"
            for part in cols[3].components(separatedBy: ", ") {
                guard let arrow = part.range(of: "->") else { continue }
                let left = part[..<arrow.lowerBound]
                if let colon = left.lastIndex(of: ":") {
                    let portStr = left[left.index(after: colon)...]
                    // 範囲指定 "8000-8002" にも対応
                    let bounds = portStr.split(separator: "-").compactMap { Int($0) }
                    if bounds.count == 2, bounds[0] <= bounds[1], bounds[1] - bounds[0] < 1000 {
                        for p in bounds[0]...bounds[1] { ports.insert(p) }
                    } else if let p = bounds.first {
                        ports.insert(p)
                    }
                }
            }
            result.append(ContainerInfo(id: cols[0], name: cols[1], image: cols[2], ports: ports.sorted()))
        }
        return result
    }

    static var dockerPath: String? { Shell.firstExecutable(dockerCandidates) }

    // MARK: - tailscale

    static var tailscalePath: String? { Shell.firstExecutable(tailscaleCandidates) }

    static func isTailscaleServeCLI(_ command: String) -> Bool {
        let tokens = command.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 2, basename(tokens[0]).lowercased() == "tailscale" else { return false }
        guard tokens[1] == "serve" || tokens[1] == "funnel" else { return false }
        let sub = tokens.count >= 3 ? tokens[2] : ""
        return !["status", "reset", "clear", "get-config", "set-config", "advertise", "drain"].contains(sub)
    }

    static func tailscaleRoutes() -> (TailscaleState, [ServeRoute]) {
        guard let cli = tailscalePath else { return (.notInstalled, []) }
        let r = Shell.run(cli, ["serve", "status", "--json"])
        let out = r.out
        guard let brace = out.firstIndex(of: "{") else {
            if r.status != 0 {
                let msg = (r.err.isEmpty ? out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
                return (.error(msg.components(separatedBy: "\n").first ?? "不明なエラー"), [])
            }
            return (.ok(cli: cli), [])
        }
        let json = String(out[brace...])
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (.error("serve status の JSON を解析できませんでした"), [])
        }
        var routes = parseServeConfig(obj, foreground: false, service: nil, idPrefix: "bg")
        if let fg = obj["Foreground"] as? [String: Any] {
            for (session, v) in fg {
                if let c = v as? [String: Any] {
                    routes += parseServeConfig(c, foreground: true, service: nil, idPrefix: "fg-\(session)")
                }
            }
        }
        if let svcs = obj["Services"] as? [String: Any] {
            for (name, v) in svcs {
                if let c = v as? [String: Any] {
                    routes += parseServeConfig(c, foreground: false, service: name, idPrefix: "svc-\(name)")
                }
            }
        }
        routes.sort { ($0.port, $0.displayURL) < ($1.port, $1.displayURL) }
        return (.ok(cli: cli), routes)
    }

    static func parseServeConfig(_ cfg: [String: Any], foreground: Bool, service: String?, idPrefix: String) -> [ServeRoute] {
        var routes: [ServeRoute] = []
        let tcp = cfg["TCP"] as? [String: Any] ?? [:]
        let web = cfg["Web"] as? [String: Any] ?? [:]
        let funnelMap = cfg["AllowFunnel"] as? [String: Any] ?? [:]

        func funnelOn(port: Int) -> Bool {
            funnelMap.contains { entry in
                entry.key.hasSuffix(":\(port)") && (entry.value as? Bool) == true
            }
        }

        for (portStr, v) in tcp {
            guard let port = Int(portStr), let h = v as? [String: Any] else { continue }
            if let fwd = h["TCPForward"] as? String, !fwd.isEmpty {
                let tls = ((h["TerminateTLS"] as? String) ?? "").isEmpty == false
                routes.append(ServeRoute(
                    id: "\(idPrefix)-tcp-\(port)", hostPort: ":\(port)", port: port,
                    kind: .tcp(terminateTLS: tls), target: fwd,
                    funnel: funnelOn(port: port), foreground: foreground, service: service))
            }
        }

        for (hostPort, v) in web {
            guard let h = v as? [String: Any], let handlers = h["Handlers"] as? [String: Any] else { continue }
            let port = hostPort.split(separator: ":").last.flatMap { Int($0) } ?? 443
            let tcpEntry = tcp[String(port)] as? [String: Any]
            let https = (tcpEntry?["HTTP"] as? Bool) == true ? false : true
            let funnel = (funnelMap[hostPort] as? Bool) == true
            for (path, hv) in handlers {
                guard let hd = hv as? [String: Any] else { continue }
                let target: String
                if let proxy = hd["Proxy"] as? String {
                    target = proxy
                } else if let p = hd["Path"] as? String {
                    target = "ファイル配信: \(p)"
                } else if hd["Text"] != nil {
                    target = "固定テキスト"
                } else {
                    target = "?"
                }
                routes.append(ServeRoute(
                    id: "\(idPrefix)-web-\(hostPort)\(path)", hostPort: hostPort, port: port,
                    kind: .web(path: path, https: https), target: target,
                    funnel: funnel, foreground: foreground, service: service))
            }
        }
        return routes
    }
}
