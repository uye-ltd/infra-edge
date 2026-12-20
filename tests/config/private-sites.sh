#!/bin/sh
# Exercise production site templates inside an isolated container network namespace.
set -eu

for address in 192.168.1.15 192.168.1.20 192.168.1.1 10.0.0.2 10.0.0.3 10.0.0.4 10.0.1.4 198.51.100.20; do
    ip addr add "$address/32" dev lo
done

cat > /etc/nginx/local-sites/private-test-backends.conf <<'NGINX'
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
nginx

request() {
    curl -ksS --max-time 5 --interface "$source" --resolve "$host:443:127.0.0.1" "$@"
}

for service in grafana filebrowser portainer shm proxy lexikon; do
    host="$service.uye.rocks"
    for source in 192.168.1.20 192.168.1.1 10.0.0.2 10.0.0.3 10.0.0.4; do
        body=$(request "https://$host/")
        [ "$body" = "$service:$host" ] || {
            echo "FAIL: $host did not route $source to $service" >&2
            exit 1
        }
    done
    for source in 127.0.0.1 10.0.1.4 198.51.100.20; do
        status=$(request -H 'X-Forwarded-For: 10.0.0.2' -o /dev/null -w '%{http_code}' "https://$host/")
        [ "$status" = 403 ] || {
            echo "FAIL: $host returned $status to $source" >&2
            exit 1
        }
    done
done

host=proxy.uye.rocks
source=192.168.1.20
status=$(request -o /dev/null -w '%{http_code}' "https://$host/metrics")
[ "$status" = 403 ] || {
    echo "FAIL: $host exposes /metrics (HTTP $status)" >&2
    exit 1
}

host=grafana.uye.rocks
source=192.168.1.20
headers=$(request --http1.1 -H 'Upgrade: websocket' -H 'Connection: Upgrade' "https://$host/api/live/ws")
[ "$headers" = "$host:websocket:upgrade" ] || {
    echo 'FAIL: Grafana Live did not forward Host, Upgrade and Connection' >&2
    exit 1
}

host=lexikon.uye.rocks
source=10.0.0.4
body=$(request -H "Host: $host:443" "https://$host/api/v1/words?limit=1")
[ "$body" = "$host:443:https:/api/v1/words?limit=1" ]
status=$(request -o /dev/null -w '%{http_code}' "https://$host/metrics")
[ "$status" = 403 ]

echo 'private site routing and source restrictions: OK'
