#!/bin/sh
# Exercise all production site templates inside an isolated container network
# namespace: routing, private-site source restrictions, the public Navidrome
# site, the public parts of Keycloak and Lexikon with their limits, the split of
# uyepress between its client and uye-gate, the private sites of uyecast and uyecat, common headers, request body limits
# and credential redaction in the access log.
# Run by nginx-t.sh.
set -eu

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

for address in 192.168.1.15 192.168.1.20 192.168.1.1 10.0.0.2 10.0.0.3 10.0.0.4 10.0.1.4 198.51.100.20 \
    198.51.100.21 198.51.100.22 198.51.100.23 198.51.100.24 198.51.100.25 198.51.100.26 198.51.100.27 198.51.100.28 \
    198.51.100.29 198.51.100.30 198.51.100.31 198.51.100.32 198.51.100.33; do
    ip addr add "$address/32" dev lo
done
for address in 2001:db8:0:1::1 2001:db8:0:1:ffff::2 2001:db8:0:2::1; do
    ip addr add "$address/128" dev lo
done

cat > /etc/nginx/local-sites/private-test-backends.conf <<'NGINX'
server {
    listen 127.0.0.1:4533;

    location / {
        return 200 "navidrome:$http_host";
    }

    location = /client-headers {
        return 200 "$http_x_real_ip|$http_x_forwarded_for|$http_true_client_ip|$http_remote_user";
    }
}
server {
    listen 127.0.0.1:4534;

    location / {
        return 200 "navidrome-static:$uri";
    }

    location = /app/favicon-missing.png {
        return 404;
    }

    # Closes the connection, like a stopped container.
    location = /app/mstile-down.png {
        return 444;
    }
}
server {
    listen 127.0.0.1:8012;
    return 200 "uyepress:$http_host:$request_uri";
}
server {
    listen 127.0.0.1:8018;
    client_max_body_size 0;

    # Like the real client.
    add_header Content-Security-Policy "default-src 'self'" always;

    location / {
        return 200 "uyecast:$http_host:$request_uri";
    }
}
server {
    listen 127.0.0.1:8019;

    # Like the real client.
    add_header Content-Security-Policy "default-src 'self'; script-src 'self' https://sdk.scdn.co" always;

    location / {
        return 200 "uyecat:$http_host:$request_uri";
    }

    # Closes the connection, so the edge logs an upstream error.
    location = /spotify/callback {
        if ($arg_state = broken) {
            return 444;
        }
        return 200 "uyecat:$http_host:$request_uri";
    }
}
server {
    listen 127.0.0.1:3000;

    location / {
        return 200 "grafana:$http_host";
    }

    location = /login/generic_oauth {
        return 444;
    }

    location = /api/live/ws {
        return 200 "$http_host:$http_upgrade:$http_connection";
    }
}
server {
    listen 127.0.0.1:3001;
    return 200 "filebrowser:$http_host";
}
server {
    listen 127.0.0.1:9000;
    return 200 "portainer:$http_host";
}
server {
    listen 127.0.0.1:8013;
    # Like the real service: the edge must not pass a second X-Request-ID on.
    add_header X-Request-ID upstream-id;
    return 200 "proxy:$http_host";
}
server {
    listen 127.0.0.1:8088;
    return 200 "shm:$http_host";
}
server {
    listen 127.0.0.1:8014;
    return 200 "backend:$http_host:$http_x_forwarded_proto:$request_uri";
}
server {
    listen 127.0.0.1:8015;
    return 200 "lexikon:$http_host";
}
server {
    listen 127.0.0.1:32400;

    location / {
        return 200 "plex:$http_host:$http_x_forwarded_for";
    }

    location = /:/websockets/notifications {
        return 200 "$http_upgrade:$http_connection";
    }

    # Closes the connection, so the edge logs an upstream error.
    location = /:/broken {
        return 444;
    }
}
server {
    listen 127.0.0.1:8016;

    location / {
        return 200 "auth:$http_host";
    }

    location = /realms/uye/account/forwarded {
        return 200 "$http_x_forwarded_for|$http_x_forwarded_proto|$http_x_forwarded_host|$http_x_forwarded_port|$http_x_forwarded_prefix|$http_forwarded";
    }

    location = /realms/uye/account/upgrade {
        return 200 "$http_upgrade:$http_connection";
    }

    # 28 KB of response headers, more than a Keycloak login sends.
    location = /large-headers {
        add_header Set-Cookie "A=$x3500$x3500";
        add_header Set-Cookie "B=$x3500$x3500";
        add_header Set-Cookie "C=$x3500$x3500";
        add_header X-Location "https://auth.uye.rocks/$x3500$x3500";
        return 200 "large";
    }

    # Closes the connection, so the edge logs an upstream error.
    location = /broken {
        return 444;
    }
}
NGINX
mkdir -p /tmp/endless
head -c 65536 /dev/zero | tr '\0' x >/tmp/endless/body
chmod -R a+rX /tmp/endless
# uye-gate has its own file, so that it can be stopped below.
cat > /etc/nginx/local-sites/private-test-gate.conf <<'NGINX'
server {
    listen 127.0.0.1:8017;
    client_max_body_size 0;

    location / {
        return 200 "gate:$http_host:$request_uri";
    }

    # A file of the audio API, which answers ranges, and one that never ends.
    location = /api/v1/audio/file {
        alias /tmp/endless/body;
    }

    location = /api/v1/audio/endless {
        alias /tmp/endless/body;
        limit_rate_after 8k;
        limit_rate 1k;
    }

    location = /auth/forwarded {
        return 200 "$http_x_forwarded_for|$http_x_forwarded_proto|$http_x_forwarded_host|$http_x_forwarded_port|$http_x_forwarded_prefix|$http_forwarded";
    }
}
NGINX
# shellcheck disable=SC2016 # an nginx variable
printf 'map "" $x3500 { default "%s"; }\n' "$(head -c 3500 /dev/zero | tr '\0' x)" \
    >>/etc/nginx/local-sites/private-test-backends.conf

/docker-entrypoint.d/20-envsubst-on-templates.sh >/dev/null

# Foreground mode: a daemonized nginx points stdout, and with it access.log, at
# /dev/null.
log=/tmp/nginx.log
nginx -g 'daemon off;' >"$log" 2>&1 &
nginx_pid=$!
tries=0
until curl -sf -o /dev/null http://127.0.0.1/healthz; do
    tries=$((tries + 1))
    if [ "$tries" -ge 50 ] || ! kill -0 "$nginx_pid" 2>/dev/null; then
        cat "$log" >&2
        fail 'nginx did not start'
    fi
    sleep 0.1
done

request() {
    curl -ksS --max-time 5 --interface "$source" --resolve "$host:443:127.0.0.1" "$@"
}

# expect_status <expected> <what> <curl arguments>...
expect_status() {
    expected=$1 what=$2
    shift 2
    status=$(request -o /dev/null -w '%{http_code}' "$@") || fail "$host: $what: request failed"
    [ "$status" = "$expected" ] || fail "$host: $what: HTTP $status from $source, expected $expected"
}

# What the Internet gets as released. The pull request that opens a site changes
# snippets/<site>-public-access.conf and `released` here.
source=198.51.100.20
host=auth.uye.rocks
released=200
expect_status "$released" 'login page' "https://$host/realms/uye/protocol/openid-connect/auth"
host=lexikon.uye.rocks
released=200
expect_status "$released" 'start page' "https://$host/"
expect_status "$released" 'API' -H 'Authorization: Bearer lx_abc' "https://$host/api/v1/words"
expect_status "$released" 'login' "https://$host/auth/callback"

# The rest of this file looks at both sites as they are once opened.
for site in auth lexikon; do
    echo 'allow all;' >"/etc/nginx/snippets/$site-public-access.conf"
done
nginx -s reload
host=lexikon.uye.rocks
tries=0
until [ "$(request -o /dev/null -w '%{http_code}' "https://$host/")" = 200 ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 50 ] || fail 'the opened sites still refuse an outside client'
    sleep 0.1
done

for service in grafana filebrowser portainer shm proxy lexikon auth; do
    host="$service.uye.rocks"
    for source in 192.168.1.20 192.168.1.1 10.0.0.2 10.0.0.3 10.0.0.4; do
        body=$(request "https://$host/") || fail "$host: request from $source failed"
        [ "$body" = "$service:$host" ] || {
            echo "FAIL: $host did not route $source to $service" >&2
            exit 1
        }
    done
    [ "$service" = lexikon ] && continue
    for source in 127.0.0.1 10.0.1.4 198.51.100.20; do
        status=$(request -H 'X-Forwarded-For: 10.0.0.2' -o /dev/null -w '%{http_code}' "https://$host/") || fail "$host: request from $source failed"
        [ "$status" = 403 ] || {
            echo "FAIL: $host returned $status to $source" >&2
            exit 1
        }
    done
done

# Plex is also open to friends' devices (10.0.1.0/24), which the loop above keeps out elsewhere.
host=plex.uye.rocks
for source in 192.168.1.20 10.0.0.2 10.0.1.4; do
    body=$(request -H 'X-Forwarded-For: 127.0.0.1' "https://$host/") || fail "$host: request from $source failed"
    [ "$body" = "plex:$host:$source" ] || fail "$host: request from $source reached Plex as '$body'"
done
for source in 127.0.0.1 198.51.100.20; do
    status=$(request -H 'X-Forwarded-For: 10.0.1.4' -o /dev/null -w '%{http_code}' "https://$host/") || fail "$host: request from $source failed"
    [ "$status" = 403 ] || fail "$host returned $status to $source"
done
source=10.0.1.4
body=$(request --http1.1 -H 'Upgrade: websocket' -H 'Connection: Upgrade' "https://$host/:/websockets/notifications?X-Plex-Token=hidden-value") ||
    fail "$host: WebSocket request failed"
[ "$body" = 'websocket:upgrade' ] || fail "$host did not forward the WebSocket upgrade: '$body'"
request -o /dev/null "https://$host/library/parts/1/file.flac?download=0&X-Plex-Token=hidden-value" || fail "$host: request failed"
request -o /dev/null "https://$host/:/broken?X-Plex-Token=hidden-value" || fail "$host: broken upstream request failed"
request -o /dev/null -H "Referer: https://$host/web/?X-Plex-Token=hidden-value" "https://$host/" || fail "$host: Referer request failed"
source=198.51.100.20
request -o /dev/null "https://$host/?X-Plex-Token=hidden-value" || fail "$host: denied request failed"

host=proxy.uye.rocks
source=192.168.1.20
status=$(request -o /dev/null -w '%{http_code}' "https://$host/metrics") || fail "$host: /metrics request failed"
[ "$status" = 403 ] || {
    echo "FAIL: $host exposes /metrics (HTTP $status)" >&2
    exit 1
}

host=grafana.uye.rocks
source=192.168.1.20
headers=$(request --http1.1 -H 'Upgrade: websocket' -H 'Connection: Upgrade' "https://$host/api/live/ws") || fail 'Grafana Live request failed'
[ "$headers" = "$host:websocket:upgrade" ] || {
    echo 'FAIL: Grafana Live did not forward Host, Upgrade and Connection' >&2
    exit 1
}

host=lexikon.uye.rocks
source=10.0.0.4
# expect_body <expected> <what> <curl arguments>...
expect_body() {
    expected=$1 what=$2
    shift 2
    body=$(request "$@") || fail "$host: $what: request failed"
    [ "$body" = "$expected" ] || fail "$host: $what: got '$body', expected '$expected'"
}
# Only this exact form of an API token goes straight to the backend; everything else passes uye-gate.
api="https://$host/api/v1/words?limit=1&q=%D1%8F%2F"
direct="backend:$host:https:/api/v1/words?limit=1&q=%D1%8F%2F"
gate="gate:$host:/api/v1/words?limit=1&q=%D1%8F%2F"
expect_body "$gate" 'API of a browser' -H 'Cookie: __Host-uye-session=x' "$api"
expect_body "$direct" 'API token' -H 'Authorization: Bearer lx_abc' "$api"
expect_body "$direct" 'API token and a session cookie' -H 'Authorization: Bearer lx_abc' -H 'Cookie: __Host-uye-session=x' "$api"
expect_body "$direct" 'POST with an API token' -H 'Authorization: Bearer lx_abc' -d x=1 "$api"
for value in 'Bearer eyJhbGciOi' 'Basic lx_abc' 'Bearer x lx_abc' 'Bearer xBearer lx_abc' 'Bearer' 'lx_abc'; do
    expect_body "$gate" "Authorization '$value'" -H "Authorization: $value" "$api"
done
status=$(request -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer lx_abc' -H 'Authorization: Bearer other' "$api") ||
    fail "$host: request with two Authorization headers failed"
[ "$status" = 400 ] || fail "$host accepted two Authorization headers (HTTP $status)"
expect_body "gate:$host:/auth/login?next=/x" 'login' "https://$host/auth/login?next=/x"
expect_body "gate:$host:/auth/logout" 'login routes ignore an API token' -X POST -H 'Authorization: Bearer lx_abc' "https://$host/auth/logout"

# The private paths of the gate and the backend, with and without an API token, also hidden behind
# dot segments and encodings: /metrics is refused, the rest is a page of the web client.
for auth in 'X-None: 1' 'Authorization: Bearer lx_abc'; do
    for path in /internal/backchannel-logout /live /ready //internal/backchannel-logout /auth/../internal/backchannel-logout \
        /api/%2e%2e/internal/backchannel-logout /auth/..%2finternal/backchannel-logout /api/../live '/internal/x?/api/' /API/v1/words; do
        body=$(request --path-as-is -H "$auth" "https://$host$path") || fail "$host: $path request failed"
        [ "$body" = "lexikon:$host" ] || fail "$host: $path with '$auth' reached '$body'"
    done
    for path in /metrics //metrics /api/../metrics /api/%2e%2e/metrics /auth/..%2fmetrics /%6detrics; do
        status=$(request --path-as-is -H "$auth" -o /dev/null -w '%{http_code}' "https://$host$path") || fail "$host: $path request failed"
        [ "$status" = 403 ] || fail "$host exposes /metrics as $path with '$auth' (HTTP $status)"
    done
done

# The gate builds its answers from the forwarding headers.
expect_body "$source|https|$host|443||" 'client forwarding headers' -H 'X-Forwarded-For: 203.0.113.9' -H 'X-Forwarded-Proto: http' \
    -H 'X-Forwarded-Host: evil.example' -H 'X-Forwarded-Port: 80' -H 'X-Forwarded-Prefix: /evil' \
    -H 'Forwarded: for=203.0.113.9;host=evil.example' "https://$host/auth/forwarded"
# Navidrome is public.
host=navidrome.uye.rocks
source=198.51.100.20
body=$(request "https://$host/") || fail "$host: request from $source failed"
[ "$body" = "navidrome:$host" ] || fail "$host did not serve $source: '$body'"
for path in /app/favicon-32x32.png /app/safari-pinned-tab.svg /static/images_/uye_bg.webp; do
    body=$(request "https://$host$path") || fail "$host: $path request failed"
    [ "$body" = "navidrome-static:$path" ] || fail "$host: $path is not the custom file: '$body'"
done
for path in /app/ /app/manifest.webmanifest /app/favicon-missing.png /app/mstile-down.png; do
    body=$(request "https://$host$path") || fail "$host: $path request failed"
    [ "$body" = "navidrome:$host" ] || fail "$host: $path did not reach Navidrome: '$body'"
done
# Navidrome trusts the edge for the client address.
body=$(request -H 'X-Real-IP: 203.0.113.9' -H 'X-Forwarded-For: 203.0.113.9' -H 'True-Client-IP: 203.0.113.9' \
    -H 'Remote-User: admin' "https://$host/client-headers") || fail "$host: request with client headers failed"
[ "$body" = "$source|$source||" ] || fail "$host passed client identity headers on: '$body'"

# uyepress is public. Its admin area passes uye-gate, everything else stays with the client container.
host=$APP_UYEPRESS_DOMAIN
for path in '/api/v1/auth/me?x=%2F' /api/v1/reviews /api/v1/publicx /api/x /api/ \
    '/auth/login?next=/admin' '/auth/callback' /auth/logout //api/v1/reviews /%61pi/v1/reviews /api/v1/PUBLIC/reviews \
    /api/v1/public/../reviews /api/v1/public/%2E%2E/reviews /api/v1/public/..%2Freviews /api/v1/public%2F..%2Freviews \
    /api/v1/public//..//reviews /internal/..%2Fapi/v1/reviews; do
    expect_body "gate:$host:$path" "$path" --path-as-is "https://$host$path"
done
source=198.51.100.29
for path in / '/reviews/some-slug?x=%2F' /admin /admin/login /assets/x.js /config.js /ready /authx /API/v1/reviews \
    '/api/v1/public/reviews?q=%D1%8F%2F' /api/v1/public/meta /api//v1//public/reviews /api/v1/%70ublic/reviews \
    /api/v1/reviews/../public/reviews /api/v1/reviews/..%2Fpublic/reviews /auth/..%2Fapi/v1/public/reviews \
    /internal/backchannel-logout /metrics /live //internal/backchannel-logout /auth/../internal/backchannel-logout \
    /api/%2E%2E/internal/backchannel-logout /auth/..%2Finternal/backchannel-logout /api/../metrics /auth/%2E%2E/live; do
    expect_body "uyepress:$host:$path" "$path" --path-as-is "https://$host$path"
done
expect_body "gate:$host:/api/v1/auth/login" 'the old password form' -d x=1 "https://$host/api/v1/auth/login"
expect_body "$source|https|$host|443||" 'client forwarding headers' -H 'X-Forwarded-For: 203.0.113.9' -H 'X-Forwarded-Proto: http' \
    -H 'X-Forwarded-Host: evil.example' -H 'X-Forwarded-Port: 80' -H 'X-Forwarded-Prefix: /evil' \
    -H 'Forwarded: for=203.0.113.9;host=evil.example' "https://$host/auth/forwarded"

# uyecast is private. Logins and the API pass uye-gate, the rest is the web client.
host=cast.uye.rocks
for source in 192.168.1.20 10.0.0.2; do
    for path in '/auth/login?next=/x' /auth/callback /auth/logout '/api/v1/me?x=%2F' /api/v1/covers /api/ \
        //api/v1/me /api/v1/audio/spotify:x; do
        expect_body "gate:$host:$path" "$path" --path-as-is "https://$host$path"
    done
    for path in / '/programmes/x?q=%2F' /assets/x.js /config.js /authx /livex /readyz /internal/backchannel-logout; do
        expect_body "uyecast:$host:$path" "$path" --path-as-is "https://$host$path"
    done
done
for path in /live /ready //ready /api/../live /%6cive; do
    expect_status 404 "$path" --path-as-is "https://$host$path"
done
for source in 127.0.0.1 10.0.1.4 198.51.100.20; do
    for path in / /auth/login /api/v1/me /api/v1/audio/file; do
        expect_status 403 "$path" -H 'X-Forwarded-For: 10.0.0.2' "https://$host$path"
    done
done
source=10.0.0.2
expect_body "$source|https|$host|443||" 'client forwarding headers' -H 'X-Forwarded-For: 203.0.113.9' -H 'X-Forwarded-Proto: http' \
    -H 'X-Forwarded-Host: evil.example' -H 'X-Forwarded-Port: 80' -H 'X-Forwarded-Prefix: /evil' \
    -H 'Forwarded: for=203.0.113.9;host=evil.example' "https://$host/auth/forwarded"
count=$(request -D - -o /dev/null "https://$host/" | grep -ci '^content-security-policy:' || true)
[ "$count" = 1 ] || fail "$host sent $count policies, expected one"
answer=$(request -o /dev/null -w '%{http_code}:%{size_download}' -H 'Range: bytes=100-199' "https://$host/api/v1/audio/file") ||
    fail "$host: range request failed"
[ "$answer" = 206:100 ] || fail "$host answered a range of the audio with $answer"
size=$(curl -ksS --max-time 2 --interface "$source" --resolve "$host:443:127.0.0.1" -o /dev/null \
    -w '%{size_download}' "https://$host/api/v1/audio/endless" 2>/dev/null || true)
if [ "$size" -lt 8192 ] || [ "$size" -ge 65536 ]; then fail "$host: the audio delivered $size bytes in 2 seconds"; fi
# Covers: 11 MiB to the API, the usual 10 MiB elsewhere.
for case in /api/v1/covers:11534336:200 /api/v1/covers:11534337:413 /x:11534336:413 /auth/logout:11534336:413; do
    path=${case%%:*} size=${case#*:}
    head -c "${size%:*}" /dev/zero >/tmp/upload
    expect_status "${size#*:}" "${size%:*} bytes to $path" --data-binary @/tmp/upload "https://$host$path"
done

# uyecat is private. Logins and the API pass uye-gate, the rest is the web client, Spotify's callback too.
host=cat.uye.rocks
for source in 192.168.1.20 10.0.0.2; do
    for path in '/auth/login?next=/x' /auth/callback /auth/logout /api/v1/me /api/v1/spotify/callback /api/; do
        expect_body "gate:$host:$path" "$path" --path-as-is "https://$host$path"
    done
    for path in / '/releases/x?q=%2F' /assets/x.js /config.js /spotify/callback '/spotify/callback?code=x' \
        /spotify /authx /livex /internal/backchannel-logout; do
        expect_body "uyecat:$host:$path" "$path" --path-as-is "https://$host$path"
    done
done
for path in /live /ready //ready /api/../live /%6cive; do
    expect_status 404 "$path" --path-as-is "https://$host$path"
done
for source in 127.0.0.1 10.0.1.4 198.51.100.20; do
    for path in / /auth/login /api/v1/me /spotify/callback; do
        expect_status 403 "$path" -H 'X-Forwarded-For: 10.0.0.2' "https://$host$path"
    done
done
source=10.0.0.2
expect_body "$source|https|$host|443||" 'client forwarding headers' -H 'X-Forwarded-For: 203.0.113.9' -H 'X-Forwarded-Proto: http' \
    -H 'X-Forwarded-Host: evil.example' -H 'X-Forwarded-Port: 80' -H 'X-Forwarded-Prefix: /evil' \
    -H 'Forwarded: for=203.0.113.9;host=evil.example' "https://$host/auth/forwarded"
# The policy of the client admits Spotify's player; the edge adds none that would narrow it.
headers=$(request -D - -o /dev/null "https://$host/") || fail "$host: header request failed"
[ "$(printf '%s\n' "$headers" | grep -ci '^content-security-policy:' || true)" = 1 ] || fail "$host sent no single policy"
if printf '%s\n' "$headers" | grep -qi '^permissions-policy:'; then fail "$host: the edge sent a Permissions-Policy"; fi

source=10.0.0.2
for host in cast.uye.rocks cat.uye.rocks grafana.uye.rocks filebrowser.uye.rocks portainer.uye.rocks shm.uye.rocks \
    proxy.uye.rocks lexikon.uye.rocks plex.uye.rocks navidrome.uye.rocks "$APP_UYEPRESS_DOMAIN"; do
    headers=$(request -D - -o /dev/null "https://$host/") || fail "$host: header request failed"
    for header in Strict-Transport-Security X-Request-ID; do
        count=$(printf '%s\n' "$headers" | grep -ci "^$header:" || true)
        [ "$count" = 1 ] || fail "$host sent $header $count times, expected once"
    done
done

# 11 MiB is over the global 10m body limit.
head -c 11534336 /dev/zero >/tmp/upload
for service in filebrowser:200 portainer:200 navidrome:413; do
    host="${service%:*}.uye.rocks"
    expected=${service#*:}
    status=$(request -o /dev/null -w '%{http_code}' --data-binary @/tmp/upload "https://$host/") ||
        fail "$host: upload request failed"
    [ "$status" = "$expected" ] || fail "$host returned $status to an 11 MiB POST, expected $expected"
done

# The API of Lexikon accepts 1 MiB on both routes.
host=lexikon.uye.rocks
for size in 1048576:200 1048577:413; do
    head -c "${size%:*}" /dev/zero >/tmp/upload
    for auth in 'X-None: 1' 'Authorization: Bearer lx_abc'; do
        status=$(request -o /dev/null -w '%{http_code}' -H "$auth" --data-binary @/tmp/upload "https://$host/api/x") ||
            fail "$host: upload request failed"
        [ "$status" = "${size#*:}" ] || fail "$host returned $status to ${size%:*} bytes with '$auth'"
    done
done

# Covers for uyepress have up to 25 MiB; the same limit holds on both routes. A login has no body.
host=$APP_UYEPRESS_DOMAIN
for size in 31457280:200 31457281:413; do
    head -c "${size%:*}" /dev/zero >/tmp/upload
    for path in /api/v1/reviews/1/covers /x; do
        expect_status "${size#*:}" "${size%:*} bytes to $path" --data-binary @/tmp/upload "https://$host$path"
    done
done
for size in 131072:200 131073:413; do
    head -c "${size%:*}" /dev/zero >/tmp/upload
    expect_status "${size#*:}" "${size%:*} bytes to /auth/" --data-binary @/tmp/upload "https://$host/auth/logout"
done

host=filebrowser.uye.rocks
request -o /dev/null "https://$host/?auth=secret" || fail "$host: request with auth= failed"
request -o /dev/null -H "Referer: https://$host/?token=secret" "https://$host/" || fail "$host: request with Referer failed"
request -o /dev/null "https://$host/?page=visible" || fail "$host: request with page= failed"

# Keycloak trusts forwarding headers, so the client's own values must not get through.
host=auth.uye.rocks
source=198.51.100.20
body=$(request -H 'X-Forwarded-For: 10.0.0.2' -H 'X-Forwarded-Proto: http' -H 'X-Forwarded-Host: evil.example' \
    -H 'X-Forwarded-Port: 80' -H 'X-Forwarded-Prefix: /evil' -H 'Forwarded: for=203.0.113.9;host=evil.example' \
    "https://$host/realms/uye/account/forwarded") || fail "$host: request with forwarding headers failed"
[ "$body" = "$source|https|$host|443||" ] || fail "$host passed client forwarding headers on: '$body'"
source=10.0.0.3
status=$(request -D /tmp/headers -o /dev/null -w '%{http_code}' "https://$host/large-headers") || fail "$host: large headers failed"
size=$(wc -c </tmp/headers)
if [ "$status" != 200 ] || [ "$size" -lt 28000 ]; then
    fail "$host does not pass large response headers (HTTP $status, $size bytes)"
fi

# Browsers outside get the pages of realm uye and what these load, and nothing else.
source=198.51.100.20
realm=/realms/uye
oidc=$realm/protocol/openid-connect
for path in $oidc/auth $oidc/token $oidc/logout $oidc/logout/logout-confirm \
    $oidc/login-status-iframe.html $oidc/login-status-iframe.html/init $oidc/3p-cookies/step1.html $oidc/3p-cookies/step2.html \
    $realm/login-actions/authenticate $realm/login-actions/registration $realm/login-actions/reset-credentials \
    $realm/login-actions/required-action $realm/login-actions/first-broker-login $realm/login-actions/post-broker-login \
    $realm/login-actions/action-token $realm/login-actions/consent $realm/login-actions/detached-info $realm/login-actions/restart \
    $realm/broker/google/login $realm/broker/google/endpoint $realm/broker/after-first-broker-login $realm/broker/after-post-broker-login \
    $realm/account $realm/account/ $realm/account/account-security/signing-in $realm/account/credentials \
    /resources/ab12c/login/uye/dist/assets/a_b-C1.2.js /resources/ab12c/common/keycloak/x.js /resources/ab12c/account/uye/x.css \
    /resources/uye/account/en; do
    expect_status 200 "$path" "https://$host$path?code=x%2F"
done
for path in / /admin /admin/ /admin/master/console/ /admin/realms/uye/users /realms /realms/ $realm $realm/ /realms/uyex/account/ \
    /realms/master /realms/master/account/ /realms/master/protocol/openid-connect/auth /realms/master/protocol/openid-connect/token \
    /realms/uye-internal/account/ /realms/uye-internal/protocol/openid-connect/auth /realms/uye-internal/login-actions/authenticate \
    /metrics /health /health/ready /lb-check /robots.txt /js/keycloak.js /management/ /q/dev-ui \
    /.well-known/openid-configuration /.well-known/oauth-authorization-server$realm $realm/.well-known/openid-configuration \
    $realm/clients-registrations/default $realm/clients-registrations/openid-connect $realm/clients-managements/register-node \
    $oidc $oidc/certs $oidc/userinfo $oidc/revoke $oidc/token/introspect $oidc/registrations $oidc/forgot-credentials \
    $oidc/auth/device $oidc/ext/ciba/auth $oidc/ext/par/request $oidc/logout/backchannel-logout $oidc/login-status-iframe.htmlx \
    $realm/device $realm/protocol/saml $realm/authz/protection/resource_set $realm/clients/account/redirect \
    $realm/broker/google/token $realm/broker/google/link $realm/broker/other/login $realm/login-actions/ $realm/login-actions/other \
    $realm/accounts /resources/ab12c/admin/keycloak.v2/x.js /resources/ab12c/welcome/x.css /resources/master/account/en \
    /resources/uye-internal/account/en /resources/uye; do
    expect_status 403 "$path" "https://$host$path"
done

# nginx picks the location by the decoded path, Keycloak reads the original one.
refused() {
    status=$(request --path-as-is --globoff -o /dev/null -w '%{http_code}' "$@") || fail "$host: request failed: $*"
    case $status in 400 | 403) ;; *) fail "$host: HTTP $status for $*" ;; esac
}
# shellcheck disable=SC1003 # a backslash in the path
for path in /realms/master/account/..%2f..%2fuye/account/ /realms/master/account/%2e%2e/%2e%2e/uye/account/ \
    /realms/master/../uye/account/ $realm/account/../../master/account/ $realm/account/..%2f..%2f..%2fadmin/ \
    $realm/account/%2e%2e/%2e%2e/%2e%2e/admin/ $realm/account/%252e%252e/ '/realms/uye/account/..;/..;/master/account/' \
    '/realms/uye/account/;a=b' '/realms/uye;a=b/account/' '/realms/master;/../uye/account/' //realms/uye/account/ /realms//uye/account/ \
    $realm//account/ $realm/account//x /realms/UYE/account/ /Realms/uye/account/ /REALMS/MASTER/account/ /ADMIN/ /realms/uye%2faccount/ \
    /realms%2Fuye/account/ /%72ealms/uye/account/ $realm/account/%00 $realm/account/x%0ay $realm/account/./ $realm/account/.git/config \
    '/realms/uye/account/\..\..\admin' /resources/../admin/ /resources/ab12c/login/../../../admin/ /resources/ab12c/login/..%2f..%2f..%2fadmin/ \
    '/realms/uye/account/%23/../x' '/realms/master/account/%3f/../../../uye/account/'; do
    refused "https://$host$path"
done
for target in "https://$host/admin/" "https://$host/realms/master/account/..%2f..%2fuye/account/" "https://$host$realm/account/../../../admin/" \
    "/realms/master/account/#/../../../uye/account/"; do
    refused --http1.1 --request-target "$target" "https://$host/"
done
expect_status 200 'absolute form' --http1.1 --request-target "https://$host$realm/account/" "https://$host/"
for arguments in "-H Host:evil.example" "--http1.1 --request-target https://evil.example$realm/account/"; do
    # shellcheck disable=SC2086 # several arguments
    if body=$(request $arguments "https://$host$realm/account/" 2>/dev/null); then fail "$host answered for another host: '$body'"; fi
done
host=evil.example
refused -H 'Host: auth.uye.rocks' "https://$host/admin/"
refused -H 'Host: AUTH.uye.rocks.' "https://$host/realms/master/account/"
host=auth.uye.rocks

# Keycloak speaks h2c; such a connection would be out of reach of these rules.
body=$(request --http1.1 -H 'Upgrade: h2c' -H 'Connection: Upgrade, HTTP2-Settings' -H 'HTTP2-Settings: AAMAAABkAAQAAP__' \
    "https://$host$realm/account/upgrade") || fail "$host: h2c request failed"
[ "$body" = ':' ] || fail "$host passed an upgrade to HTTP/2 on: '$body'"

for size in 131072:200 131073:413; do
    head -c "${size%:*}" /dev/zero >/tmp/upload
    expect_status "${size#*:}" "${size%:*} bytes" --data-binary @/tmp/upload "https://$host$realm/account/"
done

# LAN and WireGuard keep the rest, with every path the admin console uses.
source=10.0.0.3
for path in /admin/ /admin/realms/uye/roles/a%20b%2Fc /realms/master/account/ /realms/uye-internal/login-actions/authenticate \
    $realm/.well-known/openid-configuration /resources/ab12c/admin/x.js; do
    expect_status 200 "$path" "https://$host$path"
done

# expect_limit <lowest> <highest number of requests that pass> <what> <curl arguments, URL with a range>...
expect_limit() {
    lowest=$1 highest=$2 what=$3
    shift 3
    codes=$(request -w '\n%{http_code}\n' "$@") || fail "$host: $what: request failed"
    codes=$(printf '%s\n' "$codes" | grep -E '^[0-9]{3}$')
    passed=$(printf '%s\n' "$codes" | grep -c '^200$' || true)
    if [ "$passed" -lt "$lowest" ] || [ "$passed" -gt "$highest" ] || printf '%s\n' "$codes" | grep -qvE '^(200|429)$'; then
        fail "$host: $what: $passed requests passed, expected $lowest to $highest"
    fi
}
source=198.51.100.21
expect_limit 21 23 'passwords' "https://$host$realm/login-actions/authenticate?n=[1-30]"
headers=$(request -D - "https://$host$realm/login-actions/authenticate") || fail "$host: limited request failed"
for expected in ' 429' 'content-type: text/html' 'retry-after: 60' 'strict-transport-security:' 'Wait a minute'; do
    printf '%s\n' "$headers" | grep -qi "$expected" || fail "$host: the limit answers without '$expected'"
done
expect_status 200 'other pages of a client that is out of passwords' "https://$host$realm/account/"
source=198.51.100.22
expect_status 200 'passwords of another client' "https://$host$realm/login-actions/authenticate"
expect_limit 40 40 'actions without a mail' "https://$host$realm/login-actions/required-action?session_code=a-b_c&execution=UPDATE_PASSWORD&n=[1-20]" \
    "https://$host$realm/login-actions/required-action?execution=TERMS_AND_CONDITIONS&n=[1-20]"
expect_limit 15 15 'actions with a mail' "https://$host$realm/login-actions/{registration,reset-credentials,first-broker-login}?n=[1-3]" \
    "https://$host$realm/login-actions/required-action?execution=VERIFY_EMAIL&n=[1-6]"
expect_limit 0 2 'hidden actions with a mail' "https://$host$realm/login-actions/required-action?%65xecution=VERIFY_EMAIL&execution=UPDATE_PASSWORD&n=[1-3]" \
    "https://$host$realm/login-actions/required-action?EXECUTION=UPDATE_PASSWORD&execution=VERIFY_EMAIL&n=[1-3]" \
    "https://$host$realm/login-actions/required-action?execution=UPDATE_PASSWORD%26execution=VERIFY_EMAIL&n=[1-3]" \
    "https://$host$realm/login-actions/reset-credentials?execution=UPDATE_PASSWORD&n=[1-3]"
source=198.51.100.23
expect_limit 101 125 'pages' "https://$host$realm/account/?n=[1-160]"
expect_limit 201 230 'files' "https://$host/resources/ab12c/login/uye/x.js?n=[1-260]"

# One customer has a whole /64 of IPv6 addresses.
request() {
    curl -ksS --max-time 5 --interface "$source" --resolve "$host:443:[::1]" "$@"
}
source=2001:db8:0:1::1
expect_limit 21 23 'passwords over IPv6' "https://$host$realm/login-actions/authenticate?n=[1-30]"
source=2001:db8:0:1:ffff::2
expect_limit 0 1 'passwords from the same IPv6 network' "https://$host$realm/login-actions/authenticate?n=[1-5]"
source=2001:db8:0:2::1
expect_status 200 'passwords from another IPv6 network' "https://$host$realm/login-actions/authenticate"
expect_status 403 'the admin console over IPv6' "https://$host/admin/"
request() {
    curl -ksS --max-time 5 --interface "$source" --resolve "$host:443:127.0.0.1" "$@"
}

host=lexikon.uye.rocks
source=198.51.100.24
expect_limit 61 65 'API tokens' -H 'Authorization: Bearer lx_abc' "https://$host/api/v1/words?n=[1-80]"
headers=$(request -D - -H 'Authorization: Bearer lx_abc' "https://$host/api/v1/words") || fail "$host: limited request failed"
for expected in ' 429' 'content-type: application/problem+json' 'retry-after: 60' '"detail":"Too many requests'; do
    printf '%s\n' "$headers" | grep -qi "$expected" || fail "$host: the limit of the API answers without '$expected'"
done
expect_status 200 'the browser of a client that is out of API tokens' "https://$host/api/v1/words"
source=198.51.100.25
expect_limit 21 24 'logins' "https://$host/auth/login?n=[1-30]"
source=198.51.100.26
expect_limit 201 240 'pages and API' "https://$host/{x,api/v1/words}?n=[1-140]"
source=198.51.100.27
expect_status 403 'no User-Agent' -A '' "https://$host/"
expect_status 404 'a dotfile' "https://$host/.env"
expect_status 403 'metrics' "https://$host/metrics"
host=$APP_UYEPRESS_DOMAIN
source=198.51.100.30
expect_limit 21 24 'logins' "https://$host/auth/login?n=[1-30]"
expect_status 200 'the site of a client that is out of logins' "https://$host/api/v1/auth/me"
source=198.51.100.31
expect_limit 6 7 'passwords' "https://$host/api/v1/auth/login?n=[1-12]"
source=198.51.100.32
expect_limit 101 125 'pages, public API and admin API together' "https://$host/{x,api/v1/public/x,api/v1/reviews}?n=[1-50]"
host=auth.uye.rocks
source=10.0.0.3

# Login codes and tokens must stay out of both logs, also when the upstream fails, when access is
# denied, on plain HTTP and with a percent-encoded parameter name.
request -o /dev/null "https://$host/realms/uye-internal/login-actions/action-token?key=hidden-value" || fail "$host: request failed"
request -o /dev/null "https://$host/broken?session_code=hidden-value" || fail "$host: broken upstream request failed"
request -o /dev/null -H "Referer: https://$host/realms/x?id_token_hint=hidden-value" "https://$host/" || fail "$host: Referer request failed"
curl -s -o /dev/null -H "Host: $host" 'http://127.0.0.1/realms/x?code=hidden-value' || fail "$host: HTTP request failed"
source=198.51.100.20
request -o /dev/null "https://$host/realms/x?code=hidden-value" || fail "$host: denied request failed"
host=grafana.uye.rocks
request -o /dev/null "https://$host/login/generic_oauth?code=hidden-value" || fail "$host: denied callback failed"
source=10.0.0.3
request -o /dev/null "https://$host/login/generic_oauth?state=x&%63ode=hidden-value" || fail "$host: callback failed"
request -o /dev/null "https://$host//login/generic_oauth?code=hidden-value" || fail "$host: callback failed"
request -o /dev/null -H "Referer: https://$host/login/generic_oauth?code=hidden-value" "https://$host/" || fail "$host: Referer request failed"
request -o /dev/null "https://$host/d/uye-home?from=visible-value" || fail "$host: dashboard request failed"

# The callback of uye-gate, also while the gate is down. API tokens and the pages do not need it.
host=lexikon.uye.rocks
callback() {
    request -o /dev/null "https://$host/auth/callback?state=x&code=hidden-value" || fail "$host: callback failed"
    request -o /dev/null "https://$host//auth/%63allback?st%61te=x&%63ode=hidden-value" || fail "$host: callback failed"
}
callback
request -o /dev/null -H "Referer: https://$host/auth/callback?code=hidden-value" "https://$host/" || fail "$host: Referer request failed"
curl -s -o /dev/null -H "Host: $host" 'http://127.0.0.1/auth/callback?code=hidden-value' || fail "$host: HTTP request failed"
source=198.51.100.20
callback
host=$APP_UYEPRESS_DOMAIN
source=198.51.100.33
callback
request -o /dev/null -H "Referer: https://$host/auth/callback?%63ode=hidden-value" "https://$host/" || fail "$host: Referer request failed"
curl -s -o /dev/null -H "Host: $host" 'http://127.0.0.1/auth/callback?code=hidden-value' || fail "$host: HTTP request failed"
host=cast.uye.rocks
source=10.0.0.2
callback
request -o /dev/null -H "Referer: https://$host/auth/callback?%63ode=hidden-value" "https://$host/" || fail "$host: Referer request failed"
curl -s -o /dev/null -H "Host: $host" 'http://127.0.0.1/auth/callback?code=hidden-value' || fail "$host: HTTP request failed"
source=198.51.100.20
callback
host=cat.uye.rocks
# The code of a Spotify login, on a page of the client.
spotify_callback() {
    request -o /dev/null "https://$host/spotify/callback?state=x&code=hidden-value" || fail "$host: Spotify callback failed"
    request -o /dev/null "https://$host//spotify/%63allback?state=x&%63ode=hidden-value" || fail "$host: Spotify callback failed"
}
source=10.0.0.2
callback
spotify_callback
request -o /dev/null "https://$host/spotify/callback?state=broken&code=hidden-value" || fail "$host: broken Spotify callback failed"
request -o /dev/null -H "Referer: https://$host/auth/callback?%63ode=hidden-value" "https://$host/" || fail "$host: Referer request failed"
request -o /dev/null -H "Referer: https://$host/spotify/callback?%63ode=hidden-value" "https://$host/" || fail "$host: Referer request failed"
curl -s -o /dev/null -H "Host: $host" 'http://127.0.0.1/auth/callback?code=hidden-value' || fail "$host: HTTP request failed"
curl -s -o /dev/null -H "Host: $host" 'http://127.0.0.1/spotify/callback?%63ode=hidden-value' || fail "$host: HTTP request failed"
source=198.51.100.20
callback
spotify_callback
host=lexikon.uye.rocks
source=10.0.0.3
rm /etc/nginx/local-sites/private-test-gate.conf
nginx -s reload
tries=0
until [ "$(request -o /dev/null -w '%{http_code}' "$api")" = 502 ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 50 ] || fail "$host: the gate is down, but the API still answers without a token"
    sleep 0.1
done
callback
expect_body "$direct" 'API token without the gate' -H 'Authorization: Bearer lx_abc' "$api"
expect_body "lexikon:$host" 'web client without the gate' "https://$host/"

# Without the gate only the admin area of uyepress fails.
host=$APP_UYEPRESS_DOMAIN
source=198.51.100.33
callback
expect_status 502 'admin area without the gate' "https://$host/api/v1/reviews"
expect_status 502 'the old password form without the gate' -d x=1 "https://$host/api/v1/auth/login"
for path in / /admin/login /api/v1/public/reviews /api/v1/public/covers/x/image; do
    expect_body "uyepress:$host:$path" "$path without the gate" "https://$host$path"
done

# The pages of uyecast load without the gate, and a failed callback is still not logged.
host=cast.uye.rocks
source=10.0.0.2
callback
expect_status 502 'API without the gate' "https://$host/api/v1/me"
expect_body "uyecast:$host:/" 'web client without the gate' "https://$host/"

host=cat.uye.rocks
callback
expect_status 502 'API without the gate' "https://$host/api/v1/me"
expect_body "uyecat:$host:/" 'web client without the gate' "https://$host/"

# Quitting flushes the buffered access log.
nginx -s quit
wait "$nginx_pid" || fail 'nginx did not quit cleanly'
grep -q '"args":"from=visible-value"' "$log" || fail 'an ordinary query string is missing from the access log'
[ "$(grep -c '"args":"\[redacted\]"' "$log")" -ge 18 ] || fail 'login requests are missing from the access log'
[ "$(grep -c '"uri":"/auth/callback","args":"\[redacted\]"' "$log")" -ge 12 ] || fail 'login callbacks are missing from the access log'
grep '"uri":"/auth/callback"' "$log" | grep -q '"status":502' || fail 'a failed login callback is not in the access log'
grep '"uri":"/spotify/callback","args":"\[redacted\]"' "$log" | grep -q '"status":502' ||
    fail 'a failed Spotify callback is not in the access log'
grep '"uri":"/broken"' "$log" | grep -q '"status":502' || fail 'a failed Keycloak request is not in the access log'
grep -q '"args":"page=visible"' "$log" || fail 'an ordinary query parameter is missing from the access log'
if grep -qE '(auth|token)=secret' "$log"; then
    fail 'credentials from the query string or Referer reached the access log'
fi
if grep -F 'hidden-value' "$log" >&2; then fail 'a login code or token reached the log'; fi

echo 'production site routing, restrictions, headers, body limits and log redaction: OK'
