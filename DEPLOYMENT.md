# Deployment Guide

This guide explains how to deploy WevoSpace to production.

> 日本語版: [DEPLOYMENT_ja.md](DEPLOYMENT_ja.md)

## 📋 Pre-Deployment Checklist

### Required
- [ ] PostgreSQL database setup
- [ ] Environment variables configured
- [ ] HTTPS configured (reverse proxy)
- [ ] Migrations run

### Recommended
- [ ] Log monitoring configured
- [ ] Backup strategy in place
- [ ] Health check / uptime monitoring
- [ ] Error tracking

---

## Cloud Platforms

### Heroku

#### 1. Install Heroku CLI

```bash
brew tap heroku/brew && brew install heroku
heroku login
```

#### 2. Create Application

```bash
# Create Heroku app
heroku create your-app-name

# Add PostgreSQL add-on
heroku addons:create heroku-postgresql:mini

# Add Swift buildpack
heroku buildpacks:set vapor/vapor
```

#### 3. Configure Environment Variables

```bash
# DATABASE_URL is set automatically
heroku config

# Additional environment variables
heroku config:set ENVIRONMENT=production
heroku config:set LOG_LEVEL=info
```

#### 4. Deploy

```bash
git push heroku main

# Run migrations
heroku run WevoSpace migrate --env production

# View logs
heroku logs --tail
```

---

### Railway

#### 1. Create Project

```bash
# Install Railway CLI
npm install -g @railway/cli

# Login
railway login

# Initialize project
railway init
```

#### 2. Add PostgreSQL

From the Railway dashboard:
1. New → Database → PostgreSQL
2. `DATABASE_URL` is set automatically

#### 3. Deploy

```bash
# Deploy
railway up

# Check environment variables
railway variables

# View logs
railway logs
```

---

### Render

#### 1. Create render.yaml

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

#### 2. Deploy

1. Connect your GitHub repository to Render
2. Build and deploy starts automatically
3. Run migrations manually:

```bash
# From Render Shell
./WevoSpace migrate --env production
```

---

## VPS / Dedicated Server

### Manual Setup on Ubuntu 22.04

#### 1. Install Dependencies

```bash
# Install Swift
wget https://download.swift.org/swift-6.1-release/ubuntu2204/swift-6.1-RELEASE/swift-6.1-RELEASE-ubuntu22.04.tar.gz
tar xzf swift-6.1-RELEASE-ubuntu22.04.tar.gz
sudo mv swift-6.1-RELEASE-ubuntu22.04 /usr/share/swift
echo 'export PATH=/usr/share/swift/usr/bin:$PATH' >> ~/.bashrc
source ~/.bashrc

# Required packages
sudo apt update
sudo apt install -y git postgresql postgresql-contrib nginx
```

#### 2. PostgreSQL Setup

```bash
# Start PostgreSQL
sudo systemctl start postgresql
sudo systemctl enable postgresql

# Create database
sudo -u postgres psql <<EOF
CREATE USER vapor WITH PASSWORD 'your-secure-password';
CREATE DATABASE wevospace OWNER vapor;
GRANT ALL PRIVILEGES ON DATABASE wevospace TO vapor;
EOF
```

#### 3. Build the Application

```bash
# Clone repository
git clone https://github.com/yourusername/WevoSpace.git
cd WevoSpace

# Configure environment
cp .env.example .env
nano .env  # edit as needed

# Build
swift build -c release

# Run migrations
.build/release/WevoSpace migrate --env production
```

#### 4. Create Systemd Service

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

Start the service:

```bash
sudo systemctl daemon-reload
sudo systemctl start wevospace
sudo systemctl enable wevospace
sudo systemctl status wevospace
```

#### 5. Nginx Reverse Proxy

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

Enable:

```bash
sudo ln -s /etc/nginx/sites-available/wevospace /etc/nginx/sites-enabled/
sudo nginx -t
sudo systemctl reload nginx
```

`TRUSTED_PROXIES=127.0.0.1` in the service file above belongs to this setup. The rate limit counts requests per IP address, and behind a proxy every request comes from the proxy. Only for the proxies listed there does the server take the caller's address from `X-Forwarded-For` or `X-Real-IP`. Without it, all callers share one limit of 60 requests per minute.

List the exact IP addresses from which the server sees the proxy connect, separated by commas. Address ranges are not supported. If the server runs in Docker, the address is not `127.0.0.1`: see [Docker Behind a Reverse Proxy](#docker-behind-a-reverse-proxy). Do not list an address from which clients can connect directly.

#### 6. SSL Certificate (Optional)

If you have a domain, obtain a free SSL certificate from Let's Encrypt:

```bash
# Install Certbot
sudo apt install certbot python3-certbot-nginx

# Obtain SSL certificate
sudo certbot --nginx -d api.yourdomain.com

# Auto-renewal is already enabled
sudo systemctl status certbot.timer
```

**Note**: If running on an IP address only, SSL is not required and HTTP is sufficient.

---

## Docker Deployment

### Dockerfile

```dockerfile
# Build stage
FROM swift:6.1 as build

WORKDIR /build

# Copy dependencies
COPY Package.* ./
RUN swift package resolve

# Copy source
COPY . .

# Release build
RUN swift build -c release

# Run stage
FROM swift:6.1-slim

WORKDIR /app

# Copy build artifact
COPY --from=build /build/.build/release/WevoSpace ./WevoSpace

# Expose port
EXPOSE 8080

# Run
ENTRYPOINT ["./WevoSpace"]
CMD ["serve", "--env", "production", "--hostname", "0.0.0.0", "--port", "8080"]
```

### docker-compose.yml (Production)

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

### Deploy

```bash
# Build & start
docker-compose up -d

# Run migrations
docker-compose exec app ./WevoSpace migrate --env production

# View logs
docker-compose logs -f app
```

### Docker Behind a Reverse Proxy

This applies when Nginx runs on the host, as in [Nginx Reverse Proxy](#5-nginx-reverse-proxy), and the server runs in Docker. `127.0.0.1` inside the container is the container itself, so it is not the address the server sees for Nginx. Usually that is the gateway of the Docker network, for example `172.18.0.1`, but it depends on the Docker setup. Read it from the server's log:

1. In `docker-compose.yml`, publish the port on the host only, so that nobody can bypass Nginx: `"127.0.0.1:8080:8080"` instead of `"8080:8080"`. Otherwise, depending on the Docker setup, direct clients can arrive from the same address as Nginx, and the server would trust the headers they send.
2. Apply the change, then go over the rate limit through Nginx. Use the URL your callers use (`https://` if you set up a certificate). Other callers can get `429` for up to a minute.

```bash
docker-compose up -d
for i in $(seq 70); do curl -s -o /dev/null http://api.yourdomain.com/health; done
docker-compose logs app | grep "Rate limit exceeded for IP"
```

3. Put the address from the log into `.env` next to `docker-compose.yml`, for example `TRUSTED_PROXIES=172.18.0.1`, and run `docker-compose up -d` again.
4. Wait a minute and repeat the test. The log must now show the address of the machine you ran `curl` on, as Nginx sees it.

If the proxy is itself a container on the same Docker network, the server sees that container's address. Either address can change when the network or the container is created again, for example after `docker-compose down`. Repeat the test then, or assign fixed addresses in the compose file.

---

## Multi-Node Setup (High Availability)

By default, WevoSpace runs as a single node. Multi-node mode is opt-in: set `PEER_NODES` and each node will periodically pull from its peers and merge new proposes. Because signatures are append-only, there are no conflicts — a node never overwrites a non-nil field.

### Environment Variables

| Variable | Description | Default |
|---|---|---|
| `PEER_NODES` | Comma-separated URLs of peer nodes | *(unset — single-node)* |
| `SYNC_SECRET` | Shared Bearer token for inter-node auth | *(unset — no auth required)* |
| `SYNC_INTERVAL_SECONDS` | Pull interval in seconds | `60` |

### Two-Node docker-compose Example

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
      SYNC_SECRET: "change-this-to-a-strong-secret"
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
      SYNC_SECRET: "change-this-to-a-strong-secret"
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

Each node has its own PostgreSQL instance. Run migrations on each node before starting:

```bash
docker-compose run --rm node-a ./WevoSpace migrate --env production
docker-compose run --rm node-b ./WevoSpace migrate --env production
docker-compose up -d
```

### Adding a Third Node

To add node-c to an existing node-a / node-b cluster:

1. **Update all existing nodes** to include node-c in `PEER_NODES`:

```bash
# node-a: PEER_NODES=http://node-b:8080,http://node-c:8080
# node-b: PEER_NODES=http://node-a:8080,http://node-c:8080
```

2. **Start node-c** with both existing nodes as peers:

```bash
# node-c: PEER_NODES=http://node-a:8080,http://node-b:8080
```

3. On first boot, node-c performs a full pull from all peers and catches up automatically. No manual data migration is needed.

### Peer Discovery via `/info`

Clients can call `GET /info` on any node to retrieve the list of peer nodes:

```json
{
  "protocol": "wevo",
  "version": "0.2.0",
  "peers": ["https://node-b.example.com", "https://node-c.example.com"],
  "signatureSuites": ["p256-v1", "mldsa65-v1"]
}
```

The Wevo iOS/macOS client uses this to automatically discover all nodes when a Space is registered, enabling transparent failover to backup nodes if the primary is unavailable.

### Upgrading to a Release That Adds a Signature Suite

This applies to the first release that supports ML-DSA-65 (`mldsa65-v1`). `GET /info` lists the suites a node accepts.

- **No migration, and any order.** Nodes of different versions can run side by side. An older node skips records it cannot verify.
- **One full refetch.** After the upgrade, a node fetches all records from each peer once, including those it skipped before. Records it already has do not change. Traffic is higher until this is done. The peer's rate limit of 60 requests per minute allows at most about 5,400 records per minute, and less if other callers share the limit. A larger set takes several sync cycles, and warnings about a stopped pull are normal until then.
- **Behind a reverse proxy, set `TRUSTED_PROXIES` on every node before upgrading** (see [Nginx Reverse Proxy](#5-nginx-reverse-proxy) and [Docker Behind a Reverse Proxy](#docker-behind-a-reverse-proxy)). Otherwise the refetch of one node uses up the limit that all callers of its peer share, and users get `429 Too Many Requests`.
- **Rolling back.** The older version starts normally and continues from its own sync checkpoint. It still returns ML-DSA-65 records that are already stored, but accepts no new ones and no new signatures on them.
- **Upgrading again.** The node continues from where the newer version stopped, so records skipped during the rollback arrive as well.

Running the server on a Mac now requires macOS 26, and building it there Xcode 26 or later. Linux and the Docker image are unaffected.

### Security Recommendations for Multi-Node

- Set `SYNC_SECRET` to a strong random value shared across all nodes. Without it, any host that can reach the sync endpoint can read and inject proposes.
- Restrict access to `/v1/sync/` at the firewall or reverse proxy level so only peer nodes (not public internet) can reach it.
- Use HTTPS between nodes in production.

---

## Monitoring & Maintenance

### Health Check Endpoint

The `/health` endpoint is already implemented in `routes.swift` and returns the server status and current timestamp:

```
GET /health
→ {"status": "ok", "timestamp": "1711234567.0"}
```

### Log Monitoring

```bash
# Systemd
sudo journalctl -u wevospace -f

# Docker
docker-compose logs -f app

# Heroku
heroku logs --tail
```

### Database Backup

```bash
# PostgreSQL backup
pg_dump -U vapor wevospace > backup_$(date +%Y%m%d).sql

# Restore
psql -U vapor wevospace < backup_20260307.sql
```

---

## Troubleshooting

### Application Won't Start

```bash
# Check logs
sudo journalctl -u wevospace -n 100

# Check database connection
psql -U vapor -d wevospace -h localhost

# Check port
sudo lsof -i :8080
```

### Migration Errors

```bash
# Check migration status
./WevoSpace migrate --env production

# Revert all migrations
./WevoSpace migrate --revert --all --env production

# Re-run
./WevoSpace migrate --env production
```

### Performance Issues

```bash
# Check PostgreSQL connection count
SELECT count(*) FROM pg_stat_activity;

# Enable slow query logging
ALTER SYSTEM SET log_min_duration_statement = 1000;
SELECT pg_reload_conf();
```

---

## Security Recommendations

### Production

1. ✅ Use strong database passwords
2. ⚠️ HTTPS recommended (if you have a domain)
3. ✅ Firewall configuration (UFW, etc.)
4. ✅ Regular security updates
5. ✅ Monitoring and alerting
6. ✅ Automated backups

**Note**: Running on an IP address only, HTTP is acceptable. Migrating to HTTPS is recommended when a domain is obtained.

### Environment Variables

Never expose the following:
- `DATABASE_PASSWORD`
- `DATABASE_URL`
- `SYNC_SECRET` (inter-node authentication token)
- Any other sensitive credentials

---

## References

- [Vapor Deployment Guide](https://docs.vapor.codes/deploy/overview/)
- [PostgreSQL Documentation](https://www.postgresql.org/docs/)
- [Nginx Documentation](https://nginx.org/en/docs/)
- [Let's Encrypt](https://letsencrypt.org/)
