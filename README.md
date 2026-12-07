# DevPorts

`npm run dev` などで知らないうちに立ち上がっている開発サーバーと、`tailscale serve` / `funnel` での公開状況をメニューバーから確認・停止できる macOS アプリです。

## インストール

macOS 13 以降と Command Line Tools（`xcode-select --install`）が必要です。

```sh
cd DevPorts
./build.sh
```

`~/Applications/DevPorts.app` にインストールされ、そのまま起動します。Dock には出ず、メニューバーにアイコンが出ます。

## 見方

メニューバーのアイコンと数字の意味:

| アイコン | 状態 |
|---|---|
| 🗄 server.rack + 数字 | 開発サーバーが N 個待ち受け中 |
| 🔗 network | tailscale serve で tailnet に公開中のものがある |
| 🌐 globe | **funnel でインターネットに公開中のものがある** |

クリックするとパネルが開きます（5 秒ごとに自動更新）。

### Tailscale serve / funnel

- `SERVE`（紫）= tailnet 内に公開、`FUNNEL`（赤）= インターネットに公開
- 転送先のポートで動いているプロセス名、または「転送先なし」を表示
- `フォアグラウンド` は、どこかのターミナルで `tailscale serve 3000` が実行されたままのもの
- **停止**: バックグラウンド設定は `tailscale serve --https=443 [--set-path=/x] off` を実行。フォアグラウンドは該当の tailscale プロセスに Ctrl‑C（SIGINT）を送ります
- **すべてリセット**: `tailscale serve reset`（確認あり）

### 開発サーバー

`lsof -iTCP -sTCP:LISTEN` で自分のユーザーのプロセスを一覧にしています。

- `:3000` のようなポートをクリックするとブラウザで開きます
- 📁 は起動したフォルダ（どのプロジェクトのサーバーかわかります）
- `LAN公開` = `*` / `0.0.0.0` で待ち受けていて、同じ Wi‑Fi の他の端末からも見える状態
- `Tailscale serve` / `Funnel 公開中` = そのポートが tailscale で転送されている
- **停止**: SIGTERM を送ります。`npm run dev` → `sh -c vite` → `node vite` のように親が npm / pnpm / yarn / bun / `sh -c` などの場合は、親ごとまとめて止めます（「親:」に表示されているもの）。2.5 秒たっても残っていれば「強制終了」（SIGKILL）ボタンに変わります
- `…` メニュー: Finder / ターミナルでフォルダを開く、コマンドをコピー、親を残してこのプロセスだけ止める
- **launchd から起動されたもの**（`~/Library/LaunchAgents` の plist など）には `launchd: <ラベル>` バッジが付きます。KeepAlive が有効なものには `自動再起動` も付きます。プロセスだけを止めると launchd がすぐ起動し直すため、「停止」では `launchctl bootout gui/<uid>/<ラベル>` を実行してジョブごと止めます
  - RunAtLoad が有効だと、次のログイン時にはまた起動します。今後も起動させたくない場合は `…` →「停止して今後も起動しない」を選んでください（`launchctl disable` も実行します。元に戻すには `launchctl enable gui/<uid>/<ラベル>`）
  - `homebrew.mxcl.*`（brew services）のものは `brew services stop` で止めます
  - `…` → plist を Finder で表示、ラベルをコピー
- 止めた直後に同じポートが別の PID で開き直された場合は、上部に「再起動されました」と、起動し直している親（launchd のラベルや親プロセス）を表示します
- Docker / OrbStack 経由のポートは本体を止めると他のコンテナも止まるため、`docker stop` で該当コンテナだけを止めます

macOS 標準のサービス（AirPlay レシーバーなど）やほかのアプリのポートは、下の「その他のプロセスも表示」にチェックを入れると見られます。

## メモ

- tailscale CLI は `/usr/local/bin/tailscale`、`/opt/homebrew/bin/tailscale`、`/Applications/Tailscale.app/Contents/MacOS/Tailscale` の順に探します
- 「ログイン時に起動」をオンにすると、ログイン項目に登録されます
- 自分のユーザーで動いているプロセスだけが対象です（root のプロセスは表示・停止しません）
- 停止したいのに止まらないサーバーがあれば、`…` → コマンドをコピーで中身を確認してください
