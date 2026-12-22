#!/bin/sh
# Exercise all production site templates inside an isolated container network
# namespace: routing, private-site source restrictions, the public Navidrome
# site, common headers, request body limits and credential redaction in the
# access log. Run by nginx-t.sh.
set -eu

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

for address in 192.168.1.15 192.168.1.20 192.168.1.1 10.0.0.2 10.0.0.3 10.0.0.4 10.0.1.4 198.51.100.20; do
    ip addr add "$address/32" dev lo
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
    return 200 "uyepress:$http_host";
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

    location = /forwarded {
        return 200 "$http_x_forwarded_for|$http_x_forwarded_proto|$http_x_forwarded_host|$http_x_forwarded_port|$http_x_forwarded_prefix|$http_forwarded";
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
# uye-gate has its own file, so that it can be stopped below.
cat > /etc/nginx/local-sites/private-test-gate.conf <<'NGINX'
server {
    listen 127.0.0.1:8017;

    location / {
        return 200 "gate:$http_host:$request_uri";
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

for service in grafana filebrowser portainer shm proxy lexikon auth; do
    host="$service.uye.rocks"
    for source in 192.168.1.20 192.168.1.1 10.0.0.2 10.0.0.3 10.0.0.4; do
        body=$(request "https://$host/") || fail "$host: request from $source failed"
        [ "$body" = "$service:$host" ] || {
            echo "FAIL: $host did not route $source to $service" >&2
            exit 1
        }
    done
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
source=198.51.100.20
for path in /api/v1/words /auth/callback; do
    status=$(request -H 'Authorization: Bearer lx_abc' -o /dev/null -w '%{http_code}' "https://$host$path") || fail "$host: $path request failed"
    [ "$status" = 403 ] || fail "$host$path returned $status to $source"
done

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

source=10.0.0.2
for host in grafana.uye.rocks filebrowser.uye.rocks portainer.uye.rocks shm.uye.rocks \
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

host=filebrowser.uye.rocks
request -o /dev/null "https://$host/?auth=secret" || fail "$host: request with auth= failed"
request -o /dev/null -H "Referer: https://$host/?token=secret" "https://$host/" || fail "$host: request with Referer failed"
request -o /dev/null "https://$host/?page=visible" || fail "$host: request with page= failed"

# Keycloak trusts forwarding headers, so the client's own values must not get through.
host=auth.uye.rocks
source=10.0.0.3
body=$(request -H 'X-Forwarded-For: 203.0.113.9' -H 'X-Forwarded-Proto: http' -H 'X-Forwarded-Host: evil.example' \
    -H 'X-Forwarded-Port: 80' -H 'X-Forwarded-Prefix: /evil' -H 'Forwarded: for=203.0.113.9;host=evil.example' \
    "https://$host/forwarded") || fail "$host: request with forwarding headers failed"
[ "$body" = "$source|https|$host|443||" ] || fail "$host passed client forwarding headers on: '$body'"
status=$(request -D /tmp/headers -o /dev/null -w '%{http_code}' "https://$host/large-headers") || fail "$host: large headers failed"
size=$(wc -c </tmp/headers)
if [ "$status" != 200 ] || [ "$size" -lt 28000 ]; then
    fail "$host does not pass large response headers (HTTP $status, $size bytes)"
fi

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

# Quitting flushes the buffered access log.
nginx -s quit
wait "$nginx_pid" || fail 'nginx did not quit cleanly'
grep -q '"args":"from=visible-value"' "$log" || fail 'an ordinary query string is missing from the access log'
[ "$(grep -c '"args":"\[redacted\]"' "$log")" -ge 13 ] || fail 'login requests are missing from the access log'
[ "$(grep -c '"uri":"/auth/callback","args":"\[redacted\]"' "$log")" -ge 7 ] || fail 'login callbacks are missing from the access log'
grep '"uri":"/auth/callback"' "$log" | grep -q '"status":502' || fail 'a failed login callback is not in the access log'
grep '"uri":"/broken"' "$log" | grep -q '"status":502' || fail 'a failed Keycloak request is not in the access log'
grep -q '"args":"page=visible"' "$log" || fail 'an ordinary query parameter is missing from the access log'
if grep -qE '(auth|token)=secret' "$log"; then
    fail 'credentials from the query string or Referer reached the access log'
fi
if grep -F 'hidden-value' "$log" >&2; then fail 'a login code or token reached the log'; fi

echo 'production site routing, restrictions, headers, body limits and log redaction: OK'
