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
    return 200 "navidrome:$http_host";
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
    return 200 "$http_host:$http_x_forwarded_proto:$request_uri";
}
server {
    listen 127.0.0.1:8015;
    return 200 "lexikon:$http_host";
}
NGINX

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

for service in grafana filebrowser portainer shm proxy lexikon; do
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
body=$(request "https://$host/api/v1/words?limit=1") || fail "$host: API request failed"
[ "$body" = "$host:https:/api/v1/words?limit=1" ] || fail "$host: API route returned '$body'"
status=$(request -o /dev/null -w '%{http_code}' "https://$host/metrics") || fail "$host: /metrics request failed"
[ "$status" = 403 ] || fail "$host exposes /metrics (HTTP $status)"

# Navidrome is public.
host=navidrome.uye.rocks
source=198.51.100.20
body=$(request "https://$host/") || fail "$host: request from $source failed"
[ "$body" = "navidrome:$host" ] || fail "$host did not serve $source: '$body'"

source=10.0.0.2
for host in grafana.uye.rocks filebrowser.uye.rocks portainer.uye.rocks shm.uye.rocks \
    proxy.uye.rocks lexikon.uye.rocks navidrome.uye.rocks "$APP_UYEPRESS_DOMAIN"; do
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

host=filebrowser.uye.rocks
request -o /dev/null "https://$host/?auth=secret" || fail "$host: request with auth= failed"
request -o /dev/null -H "Referer: https://$host/?token=secret" "https://$host/" || fail "$host: request with Referer failed"
request -o /dev/null "https://$host/?page=visible" || fail "$host: request with page= failed"

# Quitting flushes the buffered access log.
nginx -s quit
wait "$nginx_pid" || fail 'nginx did not quit cleanly'
grep -q '"args":"page=visible"' "$log" || fail 'an ordinary query parameter is missing from the access log'
if grep -qE '(auth|token)=secret' "$log"; then
    fail 'credentials from the query string or Referer reached the access log'
fi

echo 'production site routing, restrictions, headers, body limits and log redaction: OK'
