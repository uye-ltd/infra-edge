
# uye-edge

NGINX-based edge gateway for UYE. It terminates TLS and proxies Navidrome,
Keycloak, Grafana, Filebrowser, Portainer, uyepress, uyecast, uyecat, Lexikon, SHM, Plex and proxy-service.
It also ends TLS for the mail program of the owner (IMAP and submission).

```
Browser / Client
       │  HTTPS
       ▼
┌─────────────────────────┐
│     uye-edge (NGINX)    │
│  - TLS termination      │
│  - Rate limiting        │
│  - Gzip compression     │
│  - Security headers     │
│  - Access logging (JSON)│
│  - X-Request-ID tracing │
└──────────┬──────────────┘
           ├──▶ Navidrome / uyepress (public)
           ├──▶ Keycloak / Lexikon (prepared for the Internet, see "Production release")
           └──▶ Grafana / Filebrowser / Portainer / SHM / Plex / proxy-service (LAN and WireGuard)
```

---

## Repository layout

```
uye-edge/
├── Dockerfile
├── docker-compose.yml          # Base compose file for local development
├── docker-compose.local.yml    # Local overrides (local build, local cert, stub upstream)
├── Makefile                    # Local shortcuts (`make help`)
├── .env.example                # All supported environment variables (the only tracked .env*)
├── nginx/
│   ├── nginx.conf              # Main nginx config (static — tuned defaults)
│   ├── conf.d/                 # Static modular configs (included at build time)
│   │   ├── logging.conf        # JSON access log format
│   │   ├── gzip.conf           # Gzip compression settings
│   │   ├── security.conf       # UA filtering, method blocking, maps
│   │   ├── stream-logging.conf # JSON log of the mail listeners
│   │   ├── ssl-params.conf     # TLS protocols and ciphers
│   │   └── proxy-params.conf   # Upstream headers, buffering, timeouts
│   ├── snippets/               # Shared server/location includes (headers, access list, guard rails, health, errors, TLS)
│   ├── templates/              # envsubst templates → /etc/nginx/generated/ at startup
│   │   ├── rate-limit.conf.template
│   │   ├── http-server.conf.template   # :80 default server (health, redirect)
│   │   ├── https-server.conf.template  # :443 default server (unknown hosts → 444)
│   │   ├── stream/mail.conf.template   # :993 and :465, TLS for the mail program
│   │   └── sites/                      # Nine production site templates
│   └── examples/
│       └── app.conf.template   # Starting point for a new application site
├── scripts/
│   ├── init-local-env.sh       # Local: generate .env.local from .env.example
│   └── generate-local-certs.sh # Local: certs/local/ via mkcert (fallback: openssl)
├── local/
│   ├── demo-stub.conf          # upstream stub for the demo site
│   ├── uyepress-stub.conf      # upstream stub for press.localhost
│   ├── observability/          # local Prometheus / Loki / Alloy / Grafana configs
│   └── sites/                  # local-only demo.conf and uye-gate-stub.conf
└── tests/
    ├── config/                 # env-var sync, compose config, nginx -t + gixy, private-sites.sh, mail.sh
    └── smoke/                  # hurl smoke tests (`make smoke`)
```

---

## Quick start (local)

Environments: **local** = developer machine, **dev** = reserved for a future shared
dev server, **production** = Compose manifest and environment supplied by Ansible.

### 1. One-time setup
```bash
# Optional, for browser-trusted certs (no warnings, no --cacert):
brew install mkcert && mkcert -install

make init   # .env.local (generated from .env.example) + certs/local/*
```
Without mkcert, the script generates a self-signed certificate. Run
`make certs-force` after installing mkcert or to add `press.localhost` to an
existing local certificate. Refresh an existing `.env.local` with
`scripts/init-local-env.sh --force` when you need the current defaults.

### 2. Start the stack
```bash
make up     # nginx + demo and uyepress stubs + nginx-exporter
```

### 3. Verify
```bash
curl --cacert certs/local/ca.pem https://localhost/healthz
# {"status":"ok","service":"uye-edge"}

curl --cacert certs/local/ca.pem https://demo.localhost/
# {"service":"demo-stub","host":"demo.localhost","path":"/",...}

curl --cacert certs/local/ca.pem https://press.localhost/
# {"service":"uyepress-stub","host":"press.localhost","path":"/",...}
```

`demo.localhost` and `press.localhost` exercise routing to separate upstreams.
`*.localhost` resolves to 127.0.0.1 without `/etc/hosts` edits.

Other targets: `make reload` (static config), `make restart` (templates), `make logs`,
`make down`; see `make help`.

---

## Checks

```bash
make hooks         # one-time: git hooks (lint on commit, nginx -t + gixy on push)
make lint          # shellcheck, hadolint, yamllint, dotenv-linter, env/compose checks
make test-config   # nginx -t + gixy for both envs, site behaviour checks (Docker only)
make smoke         # hurl smoke tests against the running local stack
make test          # test-config + up + smoke
```

CI (`.github/workflows/ci.yml`) runs the same `make lint`-equivalent pre-commit
hooks, `make test-config` and `make init up smoke` on every PR and push to `main`.

---

## Production release

CI runs lint, configuration and smoke checks, builds a SHA-tagged image with an OCI revision label, signs its digest and only then promotes the same digest to `latest`. Merging to `main` therefore deploys to production. Dependabot proposes only nginx patch releases; moving to a new nginx branch is manual. The GHCR package must be public. CI has no SSH or server deployment credential.

`infra-ansible/roles/uye_deploy` installs the host executor, the root-owned Compose manifest (`/etc/uye-deploy/compose/edge.yml`) and environment (`/etc/uye-deploy/secrets/edge.env`). The executor independently verifies protected `main`, SHA/latest digest agreement, exact cosign identity and image revision before `docker compose up` for the fixed `infra-edge/nginx` target. It checks NGINX health and restores the previous signed digest on a post-update health failure. Changes to the Compose manifest or environment require Ansible; nothing from the server checkout is executed on deploy.

Production NGINX uses the host network because Portainer listens on a host-local port. Its existing `infra-edge_certbot_certs` volume is preserved. Certificate issuance and renewal run on the host through the Ansible `edge` role using a dedicated systemd timer.

| Hostname | Backend | Access |
|---|---|---|
| `navidrome.uye.rocks` | `127.0.0.1:4533`; custom icons and login background: `127.0.0.1:4534` | public |
| `grafana.uye.rocks` | `127.0.0.1:3000` | LAN and WireGuard |
| `filebrowser.uye.rocks` | `127.0.0.1:3001` | LAN and WireGuard |
| `portainer.uye.rocks` | `127.0.0.1:9000` | LAN and WireGuard |
| `auth.uye.rocks` | `127.0.0.1:8016` | pages of realm `uye`: public by allow list, with limits; the rest: LAN and WireGuard (Keycloak; query strings are not logged) |
| `proxy.uye.rocks` | `127.0.0.1:8013` | LAN and WireGuard (no login; `/metrics` blocked) |
| `press.uye.rocks` | `127.0.0.1:8017` (`/auth/`, `/api/`; uye-gate), `127.0.0.1:8012` (everything else, `/api/v1/public/` included) | public (own CSP, strict login rate limit) |
| `cast.uye.rocks` | `127.0.0.1:8017` (`/auth/`, `/api/`; uye-gate), `127.0.0.1:8018` (everything else) | LAN and WireGuard (`/live`, `/ready` answer `404`); the client container sends the CSP |
| `cat.uye.rocks` | `127.0.0.1:8017` (`/auth/`, `/api/`; uye-gate), `127.0.0.1:8019` (everything else) | LAN and WireGuard (`/live`, `/ready` answer `404`); the client container sends the CSP |
| `shm.uye.rocks` | `127.0.0.1:8088` | LAN and WireGuard |
| `plex.uye.rocks` | `127.0.0.1:32400` | LAN, WireGuard and friends' devices in `10.0.1.0/24` (query strings are not logged) |
| `lexikon.uye.rocks` | `127.0.0.1:8017` (`/auth/`, `/api/`; uye-gate), `127.0.0.1:8014` (`/api/` with `Bearer lx_…`), `127.0.0.1:8015` | public, with limits (`/metrics` blocked) |

`auth` and `lexikon` are opened by one line each, in `nginx/snippets/auth-public-access.conf` and `nginx/snippets/lexikon-public-access.conf`; reverting that change closes the site again. The order of the opening is in `docs/rollout.md` of `infra-keycloak`. On `auth.uye.rocks` only the pages of realm `uye` can become public; the admin console and the other realms stay on LAN and WireGuard.

Two ports are not HTTP. nginx ends TLS there and passes the bytes on with the PROXY protocol; the mail server (`uye-mail`) checks the login. Limits are in AGENTS.md, "Mail listeners".

| Address | Backend | Access |
|---|---|---|
| `mail.uye.rocks:993` (IMAP) | `127.0.0.1:10993` | LAN and WireGuard |
| `mail.uye.rocks:465` (submission) | `127.0.0.1:10465` | LAN and WireGuard |

The server has already passed its Caddy-to-NGINX migration. A bad signature or unavailable registry leaves the running container unchanged. Executor status is authoritative.

---

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `NGINX_SSL_CERT_PATH` | `/etc/nginx/ssl/live/…/fullchain.pem` | Path to TLS certificate inside container |
| `NGINX_SSL_KEY_PATH` | `/etc/nginx/ssl/live/…/privkey.pem` | Path to TLS private key |
| `APP_UYEPRESS_DOMAIN` | `press.uye.rocks` | uyepress hostname |
| `APP_UYEPRESS_UPSTREAM_HOST` / `APP_UYEPRESS_UPSTREAM_PORT` | `127.0.0.1` / `8012` | uyepress upstream address |
| `APP_UYEPRESS_RATE_LIMIT_RATE` | `300r/m` | uyepress site rate limit |
| `APP_UYEPRESS_AUTH_RATE_LIMIT_RATE` | `5r/m` | Rate limit for the uyepress login |

---

## Observability

### Prometheus metrics
Locally, `make up` starts `nginx-exporter`. It reads `/nginx-status` and serves
Prometheus metrics on port 9113.

```bash
curl http://localhost:9113/metrics
```

Key metrics exposed:
- `nginx_connections_active`
- `nginx_http_requests_total`
- `nginx_connections_accepted`

In production, `infra-ansible` manages a separate exporter on the host loopback
and `alloy-node` forwards its metrics to Prometheus.

### Local monitoring
```bash
make up-monitoring   # + Prometheus (:9090), Loki, Alloy, Grafana (:3000)
```
Grafana opens without login on the "uye-edge (local)" dashboard: connections,
requests by status/host, request and upstream latency percentiles, live access log.
Configs: `local/observability/`.

### Access logs
Logs are written in JSON to the container's stdout (`/var/log/nginx/access.log` is a symlink to `/dev/stdout`; buffered, flushed every 5 s) — read them with `docker logs uye-edge` or a log shipper. Each line includes:
- `request_id` — unique per-request ID, also propagated as `X-Request-ID` header
- `upstream_response_time` — latency contribution from the upstream application
- `status`, `request_time`, `remote_addr`, TLS details, and more

Query strings and referrers that carry credentials (`auth`, `token`, `password`, Subsonic `p`/`t`/`s`, …) are logged as `[redacted]`.
The error log of the other sites is not filtered.

Query strings of `auth.uye.rocks` and of the Grafana login callback carry login codes and tokens.
The access log shows them as `[redacted]`. Their upstream errors are not in the error log, which
would quote the full request; look for `upstream_status` in the access log instead.

### Distributed tracing
`X-Request-ID` is generated by nginx (`$request_id`) and:
1. Forwarded to the upstream application as a proxy header
2. Returned to the client in the response by every site except auth (an upstream's own copy is hidden)

---

## Horizontal scaling

Declare additional backends in the application's upstream block in
`nginx/templates/sites/` (sites that `proxy_pass` to an address need one first). Add `least_conn;` to the upstream block for
connection-aware balancing.

### Kubernetes
Replace docker-compose with Helm. Use envsubst or Helm values to populate the same environment variables. The HTTPS server template is compatible with cert-manager — set `NGINX_SSL_CERT_PATH` to the Kubernetes secret mount path.

---

## Security notes

- TLS 1.0 and 1.1 are disabled. Only TLS 1.2 and 1.3 are accepted.
- **Public DNS records of this server are "DNS only" at Cloudflare, never "Proxied".** Behind the proxy the edge sees the addresses of Cloudflare instead of the visitors: the limits hit everybody at once and the logs lose the client. Networks in Russia have also cut transfers from Cloudflare after 16 KB. The proxy would not hide the address of the server, because mail and VPN need it in public DNS. Before a site is switched to "Proxied":
  - take the client address from `CF-Connecting-IP` (`real_ip_header`), and only from the networks of Cloudflare (`set_real_ip_from`), never from `X-Forwarded-For`: a client can put a LAN address there;
  - refuse requests to that site that come neither through Cloudflare nor from LAN and WireGuard;
  - download more than 16 KB through Cloudflare from Russian mobile networks.
- Every site sends HSTS with a 2-year max-age and `preload` to prevent downgrade attacks (on `auth.uye.rocks` Keycloak sends its own). The other security headers are sent only by uyepress and Grafana.
- `auth` and `lexikon` limit requests per IPv4 address or IPv6 /64 network and answer `429` with a readable page (the API of Lexikon with problem details); the values are in AGENTS.md, "Rate limits".
- Of the `Upgrade` requests only WebSocket reaches an upstream.
- On sites that include `guard-rails.conf` (in production, uyepress and Lexikon):
  - Empty `User-Agent` and known scanner signatures (`sqlmap`, `nikto`, `nmap`, `masscan`, `zgrab`) return `403`.
  - `TRACE` and `TRACK` methods return `405`.
  - Any path segment starting with `.git`, `.env`, `.htaccess`, `.htpasswd`, `.DS_Store` (e.g. `/.git/config`, `/.env.local`) returns `404`.
- `client_max_body_size` is `10m` by default (`nginx.conf`). Exceptions: uyepress 30m (its `/auth/` 128k), Lexikon `/api/` 1m, uyecast `/api/` 11m, public pages of Keycloak 128k, Filebrowser and Portainer unlimited (streamed, LAN/VPN only).
- To add IP blocklists, uncomment and populate the `geo $blocked_ip` block in `nginx/conf.d/security.conf` and add `if ($blocked_ip) { return 403; }` to `nginx/snippets/guard-rails.conf` (covers only the sites that include it).
