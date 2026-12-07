import Foundation

/// `ps` で取得したプロセス 1 行分
struct ProcInfo: Hashable {
    let pid: Int32
    let ppid: Int32
    let uid: UInt32
    let elapsed: String
    let command: String
}

/// lsof の待ち受けアドレス（例: 127.0.0.1:3000, *:5173, [::1]:8080）
struct ListenAddr: Hashable {
    let host: String
    let port: Int

    var isWildcard: Bool { host == "*" || host == "0.0.0.0" || host == "[::]" || host == "::" }
    var isLoopback: Bool { host == "127.0.0.1" || host == "[::1]" || host == "localhost" }
}

/// docker ps で見つかったコンテナ
struct ContainerInfo: Hashable {
    let id: String
    let name: String
    let image: String
    let ports: [Int]
}

/// launchd（~/Library/LaunchAgents など）から起動されたジョブ
struct LaunchdJob: Hashable {
    let label: String
    let plistPath: String?
    let keepAlive: Bool
    let runAtLoad: Bool

    /// brew services で管理されているもの
    var homebrewName: String? {
        let prefix = "homebrew.mxcl."
        return label.hasPrefix(prefix) ? String(label.dropFirst(prefix.count)) : nil
    }

    var serviceTarget: String { "gui/\(getuid())/\(label)" }
}

/// 待ち受け中のプロセス
struct ServerEntry: Identifiable {
    let pid: Int32
    let name: String
    let addresses: [ListenAddr]
    let command: String
    let cwd: String?
    let elapsed: String
    /// npm / pnpm / sh -c など、一緒に止める親プロセス（近い順）
    let runnerParents: [ProcInfo]
    /// 停止時に SIGTERM を送る PID（親ランナー以下のツリー全体）
    let killTargets: [Int32]
    let isDev: Bool
    /// Docker Desktop / OrbStack などコンテナのポートを転送しているプロセス
    let isContainerHost: Bool
    let containers: [ContainerInfo]
    /// launchd ジョブとして起動されている場合
    let launchdJob: LaunchdJob?
    /// 停止対象ツリーのさらに上の親（"launchd" / 起動したアプリやスクリプト）
    let parentCommand: String?

    var id: Int32 { pid }

    var ports: [Int] { Array(Set(addresses.map { $0.port })).sorted() }

    var listensOnAllInterfaces: Bool { addresses.contains { $0.isWildcard } }

    func browserHost(for port: Int) -> String {
        let addrs = addresses.filter { $0.port == port }
        if addrs.isEmpty || addrs.contains(where: { $0.isWildcard || $0.isLoopback }) {
            return "localhost"
        }
        return addrs[0].host
    }
}

enum RouteKind: Hashable {
    case web(path: String, https: Bool)
    case tcp(terminateTLS: Bool)
}

/// tailscale serve / funnel の 1 ルート
struct ServeRoute: Identifiable {
    let id: String
    let hostPort: String
    let port: Int
    let kind: RouteKind
    let target: String
    let funnel: Bool
    let foreground: Bool
    let service: String?

    var displayURL: String {
        switch kind {
        case .web(let path, let https):
            let host = hostPort.split(separator: ":").first.map(String.init) ?? hostPort
            let scheme = https ? "https" : "http"
            let defaultPort = https ? 443 : 80
            let portPart = port == defaultPort ? "" : ":\(port)"
            return "\(scheme)://\(host)\(portPart)\(path)"
        case .tcp(let tls):
            return tls ? "tls-tcp :\(port)" : "tcp :\(port)"
        }
    }

    var openableURL: URL? {
        if case .web = kind { return URL(string: displayURL) }
        return nil
    }

    /// 転送先のローカルポート（http://127.0.0.1:3000 → 3000）
    var localTargetPort: Int? {
        var s = Substring(target)
        if let r = s.range(of: "://") { s = s[r.upperBound...] }
        if let slash = s.firstIndex(of: "/") { s = s[..<slash] }
        if let colon = s.lastIndex(of: ":") { return Int(s[s.index(after: colon)...]) }
        return nil
    }

    /// このルートだけを止める tailscale コマンド引数（フォアグラウンドはプロセスを止めるので nil）
    var offArguments: [String]? {
        if foreground { return nil }
        if let service = service { return ["serve", "clear", service] }
        let base = funnel ? "funnel" : "serve"
        switch kind {
        case .web(let path, let https):
            var args = [base, https ? "--https=\(port)" : "--http=\(port)"]
            if path != "/" && !path.isEmpty { args.append("--set-path=\(path)") }
            args.append("off")
            return args
        case .tcp(let tls):
            return [base, tls ? "--tls-terminated-tcp=\(port)" : "--tcp=\(port)", "off"]
        }
    }
}

enum TailscaleState: Equatable {
    case unknown
    case notInstalled
    case error(String)
    case ok(cli: String)
}

struct Snapshot {
    var servers: [ServerEntry]
    var routes: [ServeRoute]
    var tailscale: TailscaleState
    var tailscaleForegroundCLI: [ProcInfo]
    var date: Date
}

enum Format {
    /// ps の etime（"05:12", "01:02:03", "2-01:02:03"）を日本語に
    static func elapsed(_ e: String) -> String {
        var days = 0
        var rest = Substring(e)
        if let dash = rest.firstIndex(of: "-") {
            days = Int(rest[..<dash]) ?? 0
            rest = rest[rest.index(after: dash)...]
        }
        let parts = rest.split(separator: ":").compactMap { Int($0) }
        var h = 0, m = 0, s = 0
        switch parts.count {
        case 3: h = parts[0]; m = parts[1]; s = parts[2]
        case 2: m = parts[0]; s = parts[1]
        case 1: s = parts[0]
        default: return e
        }
        if days > 0 { return "\(days)日\(h)時間" }
        if h > 0 { return "\(h)時間\(m)分" }
        if m > 0 { return "\(m)分" }
        return "\(s)秒"
    }

    static func shortCommand(_ c: String, limit: Int = 60) -> String {
        let tokens = c.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let first = tokens.first else { return c }
        let exe = (first as NSString).lastPathComponent
        let s = ([exe] + tokens.dropFirst()).joined(separator: " ")
        if s.count <= limit { return s }
        return String(s.prefix(limit)) + "…"
    }
}
