# デプロイガイド

本番環境へのデプロイ方法を説明します。

> English version: [DEPLOYMENT.md](DEPLOYMENT.md)

## 📋 デプロイ前チェックリスト

### 必須項目
- [ ] PostgreSQLデータベースのセットアップ
- [ ] 環境変数の設定
- [ ] HTTPS対応（リバースプロキシ）
- [ ] マイグレーション実行

### 推奨項目
- [ ] ログ監視の設定
- [ ] バックアップ戦略
- [ ] 死活監視（ヘルスチェック）
- [ ] エラートラッキング

---

## クラウドプラットフォーム

### Heroku

#### 1. Heroku CLI のインストール

```bash
brew tap heroku/brew && brew install heroku
heroku login
```

#### 2. アプリケーション作成

```bash
# Herokuアプリ作成
heroku create your-app-name

# PostgreSQLアドオン追加
heroku addons:create heroku-postgresql:mini

# Swiftビルドパック追加
heroku buildpacks:set vapor/vapor
```

#### 3. 環境変数設定

```bash
# 自動的にDATABASE_URLが設定されます
heroku config

# 追加の環境変数
heroku config:set ENVIRONMENT=production
heroku config:set LOG_LEVEL=info
```

#### 4. デプロイ

```bash
git push heroku main

# マイグレーション実行
heroku run WevoSpace migrate --env production

# ログ確認
heroku logs --tail
```

---

### Railway

#### 1. プロジェクト作成

```bash
# Railway CLI のインストール
npm install -g @railway/cli

# ログイン
railway login

# プロジェクト初期化
railway init
```

#### 2. PostgreSQL追加

Railwayダッシュボードから：
1. New → Database → PostgreSQL
2. `DATABASE_URL` が自動的に設定されます

#### 3. デプロイ

```bash
# デプロイ
railway up

# 環境変数確認
railway variables

# ログ確認
railway logs
```

---

### Render

#### 1. render.yaml 作成

```yaml
services:
  - type: web
    name: wevospace
    env: docker
    plan: starter
    buildCommand: swift build -c release
    startCommand: .build/release/WevoSpace serve --env production --hostname 0.0.0.0 --port $PORT
    envVars:
      - key: DATABASE_URL
        fromDatabase:
          name: wevospace-db
          property: connectionString
      - key: ENVIRONMENT
        value: production

databases:
  - name: wevospace-db
    plan: starter
    databaseName: wevospace
    user: vapor
```

#### 2. デプロイ

1. GitHubリポジトリをRenderに接続
2. 自動的にビルド・デプロイが開始
3. マイグレーションは手動で実行：

```bash
# Render Shell から
./WevoSpace migrate --env production
```

---

## VPS / 専用サーバー

### Ubuntu 22.04 での手動セットアップ

#### 1. 依存関係のインストール

```bash
# Swift インストール
wget https://download.swift.org/swift-6.1-release/ubuntu2204/swift-6.1-RELEASE/swift-6.1-RELEASE-ubuntu22.04.tar.gz
tar xzf swift-6.1-RELEASE-ubuntu22.04.tar.gz
sudo mv swift-6.1-RELEASE-ubuntu22.04 /usr/share/swift
echo 'export PATH=/usr/share/swift/usr/bin:$PATH' >> ~/.bashrc
source ~/.bashrc

# 必要なパッケージ
sudo apt update
sudo apt install -y git postgresql postgresql-contrib nginx
```

#### 2. PostgreSQL セットアップ

```bash
# PostgreSQL起動
sudo systemctl start postgresql
sudo systemctl enable postgresql

# データベース作成
sudo -u postgres psql <<EOF
CREATE USER vapor WITH PASSWORD 'your-secure-password';
CREATE DATABASE wevospace OWNER vapor;
GRANT ALL PRIVILEGES ON DATABASE wevospace TO vapor;
EOF
```

#### 3. アプリケーションのビルド

```bash
# リポジトリクローン
git clone https://github.com/yourusername/WevoSpace.git
cd WevoSpace

# 環境変数設定
cp .env.example .env
nano .env  # 編集

# ビルド
swift build -c release

# マイグレーション
.build/release/WevoSpace migrate --env production
```

#### 4. Systemd サービス作成

`/etc/systemd/system/wevospace.service`:

```ini
[Unit]
Description=WevoSpace API Server
After=postgresql.service
Wants=postgresql.service

[Service]
Type=simple
User=www-data
WorkingDirectory=/var/www/WevoSpace
ExecStart=/var/www/WevoSpace/.build/release/WevoSpace serve --env production --hostname 127.0.0.1 --port 8080
Restart=on-failure
RestartSec=5s

Environment=DATABASE_HOST=localhost
Environment=DATABASE_PORT=5432
Environment=DATABASE_USERNAME=vapor
Environment=DATABASE_PASSWORD=your-secure-password
Environment=DATABASE_NAME=wevospace
Environment=ENVIRONMENT=production
Environment=TRUSTED_PROXIES=127.0.0.1

[Install]
WantedBy=multi-user.target
```

起動：

```bash
sudo systemctl daemon-reload
sudo systemctl start wevospace
sudo systemctl enable wevospace
sudo systemctl status wevospace
```

#### 5. Nginx リバースプロキシ

`/etc/nginx/sites-available/wevospace`:

```nginx
server {
    listen 80;
    server_name api.yourdomain.com;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

有効化：

```bash
sudo ln -s /etc/nginx/sites-available/wevospace /etc/nginx/sites-enabled/
sudo nginx -t
sudo systemctl reload nginx
```

上のサービスファイルの `TRUSTED_PROXIES=127.0.0.1` は、この構成のための設定です。レート制限は IP アドレスごとに数えますが、プロキシの背後では全リクエストがプロキシから届きます。サーバーが `X-Forwarded-For` または `X-Real-IP` から呼び出し元のアドレスを読むのは、ここに挙げたプロキシからのリクエストだけです。設定しないと、全員で 60 リクエスト/分の枠を共有することになります。

サーバーから見たプロキシの接続元 IP アドレスを、カンマ区切りで正確に指定してください。アドレス範囲は指定できません。サーバーを Docker で動かす場合は `127.0.0.1` ではありません。[リバースプロキシの背後で Docker を使う場合](#リバースプロキシの背後で-docker-を使う場合)を参照してください。クライアントが直接接続してくるアドレスは指定しないでください。

#### 6. SSL証明書の設定（オプション）

HTTPSを使用する場合は、Let's Encryptで無料SSL証明書を取得できます：

```bash
# Certbot インストール
sudo apt install certbot python3-certbot-nginx

# SSL証明書取得（ドメインがある場合）
sudo certbot --nginx -d api.yourdomain.com

# 自動更新設定（既に有効）
sudo systemctl status certbot.timer
```

**Note**: IPアドレスでの運用の場合、SSL証明書は不要です。HTTPで稼働します。

---

## Docker デプロイ

### Dockerfile 作成

```dockerfile
# ビルドステージ
FROM swift:6.1 as build

WORKDIR /build

# 依存関係をコピー
COPY Package.* ./
RUN swift package resolve

# ソースコードをコピー
COPY . .

# リリースビルド
RUN swift build -c release

# 実行ステージ
FROM swift:6.1-slim

WORKDIR /app

# ビルド成果物をコピー
COPY --from=build /build/.build/release/WevoSpace ./WevoSpace

# ポート公開
EXPOSE 8080

# 実行
ENTRYPOINT ["./WevoSpace"]
CMD ["serve", "--env", "production", "--hostname", "0.0.0.0", "--port", "8080"]
```

### docker-compose.yml（本番用）

```yaml
version: '3.8'

services:
  app:
    build: .
    restart: always
    ports:
      - "8080:8080"
    environment:
      DATABASE_URL: postgres://vapor:password@postgres:5432/wevospace
      ENVIRONMENT: production
      TRUSTED_PROXIES: "${TRUSTED_PROXIES:-}"
    depends_on:
      - postgres
    networks:
      - wevospace

  postgres:
    image: postgres:15-alpine
    restart: always
    environment:
      POSTGRES_USER: vapor
      POSTGRES_PASSWORD: password
      POSTGRES_DB: wevospace
    volumes:
      - postgres_data:/var/lib/postgresql/data
    networks:
      - wevospace

volumes:
  postgres_data:

networks:
  wevospace:
    driver: bridge
```

### デプロイ

```bash
# ビルド & 起動
docker-compose up -d

# マイグレーション
docker-compose exec app ./WevoSpace migrate --env production

# ログ確認
docker-compose logs -f app
```

### リバースプロキシの背後で Docker を使う場合

[Nginx リバースプロキシ](#5-nginx-リバースプロキシ)のとおりホスト上で Nginx を動かし、サーバーを Docker で動かす場合の設定です。コンテナ内の `127.0.0.1` はコンテナ自身を指すため、サーバーから見た Nginx のアドレスにはなりません。通常は Docker ネットワークのゲートウェイ（例: `172.18.0.1`）になりますが、Docker の構成によって異なります。サーバーのログで確認してください。

1. `docker-compose.yml` のポート公開をホスト内だけに限定し、Nginx を迂回できないようにします。`"8080:8080"` を `"127.0.0.1:8080:8080"` に変更してください。変更しないと、Docker の構成によっては直接接続したクライアントも Nginx と同じアドレスに見え、そのクライアントが送ったヘッダーをサーバーが信用してしまいます。
2. 変更を反映し、Nginx 経由でレート制限を超えるまでリクエストを送ります。URL は呼び出し元が実際に使うもの（証明書を設定済みなら `https://`）にしてください。最長1分間、他の呼び出し元にも `429` が返ることがあります。

```bash
docker-compose up -d
for i in $(seq 70); do curl -s -o /dev/null http://api.yourdomain.com/health; done
docker-compose logs app | grep "Rate limit exceeded for IP"
```

3. ログに出たアドレスを、`docker-compose.yml` と同じ場所の `.env` に設定し（例: `TRUSTED_PROXIES=172.18.0.1`）、もう一度 `docker-compose up -d` を実行します。
4. 1分待ってから、同じ確認を繰り返します。今度は、`curl` を実行したマシンのアドレス（Nginx から見たもの）がログに出れば正しく設定できています。

プロキシ自体も同じ Docker ネットワーク上のコンテナである場合、サーバーから見えるのはそのコンテナのアドレスです。どちらのアドレスも、`docker-compose down` の後など、ネットワークやコンテナを作り直すと変わることがあります。その場合は確認をやり直すか、compose ファイルで固定アドレスを割り当ててください。

---

## マルチノード構築（高可用性）

デフォルトでは WevoSpace はシングルノードで動作します。マルチノードモードはオプトインで、`PEER_NODES` を設定すると各ノードが定期的にピアから Pull してマージします。署名は append-only であるため競合は発生しません。

### 環境変数

| 変数 | 説明 | デフォルト |
|---|---|---|
| `PEER_NODES` | ピアノード URL のカンマ区切りリスト | *(未設定 — シングルノード)* |
| `SYNC_SECRET` | ノード間認証用の共有 Bearer トークン | *(未設定 — 認証なし)* |
| `SYNC_INTERVAL_SECONDS` | Pull 間隔（秒） | `60` |

### 2ノード docker-compose 例

```yaml
version: '3.8'

services:
  node-a:
    build: .
    restart: always
    ports:
      - "8080:8080"
    environment:
      DATABASE_URL: postgres://vapor:password@postgres-a:5432/wevospace
      ENVIRONMENT: production
      PEER_NODES: "http://node-b:8080"
      SYNC_SECRET: "強力なシークレットに変更してください"
      SYNC_INTERVAL_SECONDS: "60"
      TRUSTED_PROXIES: "${TRUSTED_PROXIES:-}"
    depends_on:
      - postgres-a

  node-b:
    build: .
    restart: always
    ports:
      - "8081:8080"
    environment:
      DATABASE_URL: postgres://vapor:password@postgres-b:5432/wevospace
      ENVIRONMENT: production
      PEER_NODES: "http://node-a:8080"
      SYNC_SECRET: "強力なシークレットに変更してください"
      SYNC_INTERVAL_SECONDS: "60"
      TRUSTED_PROXIES: "${TRUSTED_PROXIES:-}"
    depends_on:
      - postgres-b

  postgres-a:
    image: postgres:15-alpine
    restart: always
    environment:
      POSTGRES_USER: vapor
      POSTGRES_PASSWORD: password
      POSTGRES_DB: wevospace
    volumes:
      - postgres_a_data:/var/lib/postgresql/data

  postgres-b:
    image: postgres:15-alpine
    restart: always
    environment:
      POSTGRES_USER: vapor
      POSTGRES_PASSWORD: password
      POSTGRES_DB: wevospace
    volumes:
      - postgres_b_data:/var/lib/postgresql/data

volumes:
  postgres_a_data:
  postgres_b_data:
```

各ノードは独自の PostgreSQL インスタンスを持ちます。起動前に各ノードでマイグレーションを実行してください：

```bash
docker-compose run --rm node-a ./WevoSpace migrate --env production
docker-compose run --rm node-b ./WevoSpace migrate --env production
docker-compose up -d
```

### 3台目のノードを追加する

既存の node-a / node-b 構成に node-c を追加する場合：

1. **既存ノードの `PEER_NODES` を更新**して node-c を追加：

```bash
# node-a: PEER_NODES=http://node-b:8080,http://node-c:8080
# node-b: PEER_NODES=http://node-a:8080,http://node-c:8080
```

2. **node-c を起動**し、既存ノードをピアとして指定：

```bash
# node-c: PEER_NODES=http://node-a:8080,http://node-b:8080
```

3. 初回起動時に node-c は全ピアからフル Pull を行い、自動的に追いつきます。手動のデータ移行は不要です。

### `/info` によるピア探索

クライアントは任意のノードの `GET /info` を呼び出してピアノード一覧を取得できます：

```json
{
  "protocol": "wevo",
  "version": "0.2.0",
  "peers": ["https://node-b.example.com", "https://node-c.example.com"],
  "signatureSuites": ["p256-v1", "mldsa65-v1"]
}
```

Wevo iOS/macOS クライアントはこの情報を使って Space 登録時に全ノードを自動的に発見し、プライマリが利用不能な場合にバックアップノードへ透過的にフェイルオーバーします。

### 署名スイートを追加するリリースへのアップグレード

ML-DSA-65（`mldsa65-v1`）に初めて対応するリリースが該当します。ノードが受け付けるスイートは `GET /info` で確認できます。

- **マイグレーションは不要で、順序も自由です。** 異なるバージョンのノードを同時に動かせます。古いノードは、検証できないレコードを読み飛ばします。
- **全件を1回だけ再取得します。** アップグレード後、ノードは各ピアから全レコードを1回取得し直します。以前に読み飛ばしたレコードもここで届きます。すでに持っているレコードは変わりません。完了までは通信量が増えます。ピア側のレート制限（60リクエスト/分）により、取得できるのは最大で毎分約5,400件です。同じ枠を他の呼び出し元と共有している場合は、さらに少なくなります。それより多い場合は複数の同期サイクルに分かれ、完了までは Pull が途中で止まったという警告がログに出ますが、正常です。
- **リバースプロキシの背後では、アップグレード前に全ノードで `TRUSTED_PROXIES` を設定してください**（[Nginx リバースプロキシ](#5-nginx-リバースプロキシ)と[リバースプロキシの背後で Docker を使う場合](#リバースプロキシの背後で-docker-を使う場合)を参照）。設定しないと、1台の再取得が、ピアの全呼び出し元で共有している枠を使い切り、ユーザーに `429 Too Many Requests` が返ります。
- **ロールバック。** 古いバージョンはそのまま起動し、自分の同期チェックポイントから続けます。保存済みの ML-DSA-65 レコードは引き続き返しますが、新しいレコードや、そのレコードへの新しい署名は受け付けません。
- **再アップグレード。** 新しいバージョンが前回止まった時点から続けるため、ロールバック中に読み飛ばしたレコードも届きます。

Mac でサーバーを実行するには macOS 26 が、ビルドするには Xcode 26 以降が必要になりました。Linux と Docker イメージには影響しません。

### マルチノード運用時のセキュリティ

- `SYNC_SECRET` には全ノードで共有する強力なランダム値を設定してください。未設定の場合、sync エンドポイントに到達できる任意のホストが Propose を読み書きできます。
- ファイアウォールまたはリバースプロキシで `/v1/sync/` へのアクセスをピアノードのみに制限してください（公開インターネットからのアクセスを遮断）。
- 本番環境ではノード間通信に HTTPS を使用してください。

---

## 監視とメンテナンス

### ヘルスチェックエンドポイント

`routes.swift` に追加：

```swift
app.get("health") { req async in
    return ["status": "ok"]
}
```

### ログ監視

```bash
# Systemd
sudo journalctl -u wevospace -f

# Docker
docker-compose logs -f app

# Heroku
heroku logs --tail
```

### データベースバックアップ

```bash
# PostgreSQL バックアップ
pg_dump -U vapor wevospace > backup_$(date +%Y%m%d).sql

# リストア
psql -U vapor wevospace < backup_20260307.sql
```

---

## トラブルシューティング

### アプリケーションが起動しない

```bash
# ログ確認
sudo journalctl -u wevospace -n 100

# データベース接続確認
psql -U vapor -d wevospace -h localhost

# ポート確認
sudo lsof -i :8080
```

### マイグレーションエラー

```bash
# マイグレーション状態確認
./WevoSpace migrate --env production

# 既存のマイグレーションをすべて取り消し
./WevoSpace migrate --revert --all --env production

# 再実行
./WevoSpace migrate --env production
```

### パフォーマンス問題

```bash
# PostgreSQL接続数確認
SELECT count(*) FROM pg_stat_activity;

# スロークエリログ有効化
ALTER SYSTEM SET log_min_duration_statement = 1000;
SELECT pg_reload_conf();
```

---

## セキュリティ推奨事項

### 本番環境

1. ✅ 強力なデータベースパスワード
2. ⚠️ HTTPS推奨（ドメインがある場合）
3. ✅ ファイアウォール設定（UFW等）
4. ✅ 定期的なセキュリティアップデート
5. ✅ 監視・アラート設定
6. ✅ バックアップの自動化

**Note**: IPアドレスでの運用の場合、HTTPで問題ありません。将来的にドメインを取得した際にHTTPSへ移行することを推奨します。

### 環境変数

絶対に公開しないこと：
- `DATABASE_PASSWORD`
- `DATABASE_URL`
- `SYNC_SECRET`（ノード間認証トークン）
- その他の機密情報

---

## 参考リンク

- [Vapor Deployment Guide](https://docs.vapor.codes/deploy/overview/)
- [PostgreSQL Documentation](https://www.postgresql.org/docs/)
- [Nginx Documentation](https://nginx.org/en/docs/)
- [Let's Encrypt](https://letsencrypt.org/)
