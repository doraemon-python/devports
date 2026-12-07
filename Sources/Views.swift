import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var m: Monitor

    var body: some View {
        VStack(spacing: 0) {
            HeaderView()
            Divider()
            if let msg = m.message {
                MessageBanner(text: msg) { m.message = nil }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TailscaleSection()
                    ServerSection(title: "開発サーバー",
                                  servers: m.devServers,
                                  emptyText: "リッスン中の開発サーバーはありません")
                    if m.showAll {
                        ServerSection(title: "その他のリッスン中プロセス",
                                      servers: m.otherServers,
                                      emptyText: "ありません")
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            FooterView()
        }
        .frame(width: 520, height: 600)
    }
}

// MARK: - ヘッダー / フッター

struct HeaderView: View {
    @EnvironmentObject var m: Monitor

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack")
            Text("DevPorts").font(.headline)
            Spacer()
            if let d = m.lastUpdated {
                Text(d, style: .time)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button {
                m.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("今すぐ更新（5 秒ごとに自動更新）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

struct FooterView: View {
    @EnvironmentObject var m: Monitor

    var body: some View {
        HStack(spacing: 14) {
            Toggle("その他のプロセスも表示", isOn: $m.showAll)
                .toggleStyle(.checkbox)
            Toggle("ログイン時に起動", isOn: Binding(
                get: { m.launchAtLogin },
                set: { m.setLaunchAtLogin($0) }
            ))
            .toggleStyle(.checkbox)
            Spacer()
            Button("終了") { NSApp.terminate(nil) }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

struct MessageBanner: View {
    let text: String
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.orange)
            Text(text)
                .font(.caption)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
    }
}

// MARK: - 共通パーツ

struct SectionTitle: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(verbatim: String(count))
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color
    var help: String = ""

    var body: some View {
        Text(verbatim: text)
            .lineLimit(1)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
            .help(help)
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            content()
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.045)))
    }
}

// MARK: - Tailscale

struct TailscaleSection: View {
    @EnvironmentObject var m: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle(title: "Tailscale serve / funnel", count: m.routes.count)
                Spacer()
                if m.tailscaleAvailable && !m.routes.isEmpty {
                    resetControls
                }
            }
            switch m.tailscale {
            case .unknown:
                Text("確認中…").font(.caption).foregroundStyle(.secondary)
            case .notInstalled:
                Text("tailscale コマンドが見つかりません（/usr/local/bin, /opt/homebrew/bin, Tailscale.app を確認しました）")
                    .font(.caption).foregroundStyle(.secondary)
            case .error(let msg):
                Text("状態を取得できません: \(msg)")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            case .ok:
                if m.routes.isEmpty {
                    Text("公開中の serve / funnel はありません")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(m.routes) { r in
                        RouteRow(r: r)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var resetControls: some View {
        if m.busy.contains("reset") {
            ProgressView().controlSize(.small)
        } else if m.confirmReset {
            HStack(spacing: 6) {
                Text("全部止めますか？").font(.caption)
                Button("キャンセル") { m.confirmReset = false }
                    .controlSize(.small)
                Button("リセット") { m.resetTailscale() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.red)
            }
        } else {
            Button("すべてリセット") { m.confirmReset = true }
                .controlSize(.small)
                .help("tailscale serve reset を実行して、serve / funnel の設定をすべて消します")
        }
    }
}

struct RouteRow: View {
    @EnvironmentObject var m: Monitor
    let r: ServeRoute

    private var stopHelp: String {
        if r.foreground { return "フォアグラウンドの tailscale プロセスに Ctrl-C を送ります" }
        return "tailscale " + (r.offArguments ?? []).joined(separator: " ")
    }

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: 8) {
                Badge(text: r.funnel ? "FUNNEL" : "SERVE",
                      color: r.funnel ? Color.red : Color.purple,
                      help: r.funnel ? "インターネットに公開されています" : "tailnet 内に公開されています")
                if let url = r.openableURL {
                    Button {
                        m.open(url)
                    } label: {
                        Text(verbatim: r.displayURL)
                            .font(.system(.callout, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                    .help("ブラウザで開く")
                } else {
                    Text(verbatim: r.displayURL)
                        .font(.system(.callout, design: .monospaced))
                }
                Spacer(minLength: 4)
                if m.busy.contains(r.id) {
                    ProgressView().controlSize(.small)
                } else {
                    Button("停止") { m.stopRoute(r) }
                        .controlSize(.small)
                        .help(stopHelp)
                }
            }
            HStack(spacing: 6) {
                Text(verbatim: "→ \(r.target)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if r.foreground {
                    Badge(text: "フォアグラウンド", color: Color.blue,
                          help: "ターミナル等で tailscale serve を実行中。そのプロセスを止めると消えます")
                }
                if let svc = r.service {
                    Badge(text: svc, color: Color.teal)
                }
                if let port = r.localTargetPort {
                    if let s = m.server(forPort: port) {
                        Badge(text: "\(s.name) (PID \(s.pid))", color: Color.green)
                    } else if r.target.contains("127.0.0.1") || r.target.contains("localhost") {
                        Badge(text: "転送先なし", color: Color.gray,
                              help: "転送先のポートで待ち受けているプロセスがありません")
                    }
                }
            }
        }
    }
}

// MARK: - サーバー一覧

struct ServerSection: View {
    let title: String
    let servers: [ServerEntry]
    let emptyText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(title: title, count: servers.count)
            if servers.isEmpty {
                Text(emptyText).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(servers) { s in
                    ServerRow(s: s)
                }
            }
        }
    }
}

struct ServerRow: View {
    @EnvironmentObject var m: Monitor
    let s: ServerEntry

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: 6) {
                Text(verbatim: s.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                ForEach(s.ports, id: \.self) { port in
                    Button {
                        m.openBrowser(s, port: port)
                    } label: {
                        Text(verbatim: ":\(port)")
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: "http://\(s.browserHost(for: port)):\(port) をブラウザで開く"))
                }
                Spacer(minLength: 4)
                actions
            }

            HStack(spacing: 6) {
                Text(verbatim: "PID \(s.pid)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if !s.elapsed.isEmpty {
                    Text(verbatim: "稼働 \(Format.elapsed(s.elapsed))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if s.listensOnAllInterfaces {
                    Badge(text: "LAN公開", color: Color.orange,
                          help: "全インターフェース（* / 0.0.0.0）で待ち受けています。同じネットワークの他の端末からアクセスできます")
                }
                ForEach(m.routes(for: s)) { r in
                    Badge(text: r.funnel ? "Funnel 公開中" : "Tailscale serve",
                          color: r.funnel ? Color.red : Color.purple,
                          help: r.displayURL)
                }
            }

            if let job = s.launchdJob {
                HStack(spacing: 6) {
                    Badge(text: "launchd: \(job.label)", color: Color.indigo,
                          help: launchdHelp(job))
                    if job.keepAlive {
                        Badge(text: "自動再起動", color: Color.indigo,
                              help: "KeepAlive が有効です。プロセスだけを止めても launchd がすぐ起動し直します")
                    }
                }
            }

            if !s.containers.isEmpty {
                ForEach(s.containers, id: \.id) { c in
                    Text(verbatim: "🐳 \(c.name)  (\(c.image))")
                        .font(.caption)
                        .lineLimit(1)
                }
            }

            if let cwd = s.cwd, cwd != "/" {
                Text(verbatim: "📁 " + (cwd as NSString).abbreviatingWithTildeInPath)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
            }

            Text(verbatim: s.command)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)

            if !s.runnerParents.isEmpty {
                Text(verbatim: "親: " + s.runnerParents.map { Format.shortCommand($0.command, limit: 40) }.joined(separator: " ← "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("停止すると、これらの親プロセスもまとめて終了します")
            }
        }
    }

    private var stopHelp: String {
        if let job = s.launchdJob {
            if let name = job.homebrewName {
                return "brew services stop \(name) を実行します（ログイン時の自動起動も解除されます）"
            }
            var text = "launchctl bootout \(job.serviceTarget) を実行して、launchd ジョブごと止めます。"
            if job.runAtLoad {
                text += "次のログイン時にはまた起動します（今後も止めたい場合は … メニューから）"
            }
            return text
        }
        return "SIGTERM を送ります（npm run dev などの親プロセスも含む PID: "
            + s.killTargets.map { String($0) }.joined(separator: ", ") + "）"
    }

    private func launchdHelp(_ job: LaunchdJob) -> String {
        var lines = ["launchd から起動されています"]
        if let p = job.plistPath { lines.append(p) }
        var props: [String] = []
        if job.keepAlive { props.append("KeepAlive（落ちたら再起動）") }
        if job.runAtLoad { props.append("RunAtLoad（ログイン時に起動）") }
        if !props.isEmpty { lines.append(props.joined(separator: " / ")) }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 4) {
            if m.busy.contains("p\(s.pid)") {
                ProgressView().controlSize(.small)
            } else if s.isContainerHost {
                if !s.containers.isEmpty {
                    Button("コンテナ停止") { m.stopContainers(s) }
                        .controlSize(.small)
                        .help("docker stop " + s.containers.map { $0.name }.joined(separator: " "))
                } else {
                    Text("コンテナ")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Docker 等のポート転送です。本体を止めると他のコンテナも止まるため、ここからは停止しません")
                }
            } else if m.stuck[s.pid] != nil {
                Button("強制終了") { m.forceKill(s) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.red)
                    .help("SIGTERM で終了しなかったため SIGKILL を送ります")
            } else {
                Button("停止") { m.stop(s) }
                    .controlSize(.small)
                    .help(stopHelp)
            }
            Menu {
                if let job = s.launchdJob {
                    if job.homebrewName == nil {
                        Button("停止して今後も起動しない（launchctl disable）") {
                            m.stopLaunchd(s, job: job, disable: true)
                        }
                    }
                    if let plist = job.plistPath {
                        Button("plist を Finder で表示") { m.selectInFinder(plist) }
                    }
                    Button("ラベルをコピー") { m.copy(job.label) }
                    Divider()
                }
                if let cwd = s.cwd {
                    Button("Finder でフォルダを開く") { m.revealInFinder(cwd) }
                    Button("ターミナルでフォルダを開く") { m.openInTerminal(cwd) }
                    Divider()
                }
                Button("コマンドをコピー") { m.copy(s.command) }
                Button("PID をコピー") { m.copy(String(s.pid)) }
                if !s.isContainerHost && s.launchdJob == nil {
                    Divider()
                    Button("このプロセスだけ停止（親は残す）") {
                        kill(s.pid, SIGTERM)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { m.refresh() }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}
