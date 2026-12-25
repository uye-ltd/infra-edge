#!/bin/sh
# Exercise the TLS listeners for the mail program (993, 465) inside an isolated
# container network namespace, against a stand-in for the mail server: start
# without the mail server, source restrictions, PROXY header, TLS policy,
# limits and the access log.
# Run by nginx-t.sh.
set -eu

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

for address in 192.168.1.20 192.168.1.1 10.0.0.2 10.0.0.3 10.0.0.4 10.0.1.4 198.51.100.20; do
    ip addr add "$address/32" dev lo
done
ip addr add 2001:db8:0:1::1/128 dev lo

# The stand-in sends back the PROXY line and the first line of the client, as an
# HTTP answer, so that curl can be the client.
cat > /tmp/stand-in <<'SH'
#!/bin/sh
echo "$1" >>/tmp/connections
IFS= read -r proxy
IFS= read -r request
while IFS= read -r line && [ "${#line}" -gt 1 ]; do :; done
case $request in *hold*) sleep 3 ;; esac
printf 'HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n'
printf '%s|%s|%s' "$1" "$proxy" "$request" | tr -d '\r'
SH
chmod +x /tmp/stand-in
: >/tmp/connections

/docker-entrypoint.d/20-envsubst-on-templates.sh >/dev/null
log=/tmp/nginx.log
nginx -g 'daemon off;' >"$log" 2>&1 &
nginx_pid=$!
tries=0
until curl -sf -o /dev/null http://127.0.0.1/healthz; do
    tries=$((tries + 1))
    if [ "$tries" -ge 50 ] || ! kill -0 "$nginx_pid" 2>/dev/null; then
        cat "$log" >&2
        fail 'nginx did not start without the mail server'
    fi
    sleep 0.1
done

server=127.0.0.1
request() {
    curl -ksS --max-time 10 --interface "$source" --resolve "mail.uye.rocks:$port:$server" "$@"
}

# A client that connects and stays silent; the log is checked at the end.
tail -f /dev/null | nc -s 10.0.0.3 127.0.0.1 993 >/dev/null 2>&1 &

source=10.0.0.2
for port in 993 465; do
    if request "https://mail.uye.rocks:$port/" >/dev/null 2>&1; then fail "port $port answered without the mail server"; fi
done

nc -lk -s 127.0.0.1 -p 10993 -e /tmp/stand-in imap &
nc -lk -s 127.0.0.1 -p 10465 -e /tmp/stand-in submission &
for port in 993 465; do
    tries=0
    until request -o /dev/null "https://mail.uye.rocks:$port/" 2>/dev/null; do
        tries=$((tries + 1))
        [ "$tries" -lt 50 ] || fail "port $port does not reach the stand-in"
        sleep 0.1
    done
done

for service in imap:993 submission:465; do
    port=${service#*:}
    for source in 192.168.1.20 192.168.1.1 10.0.0.2 10.0.0.4; do
        body=$(request "https://mail.uye.rocks:$port/hidden-value") || fail "port $port: request from $source failed"
        printf '%s\n' "$body" |
            grep -qE "^${service%:*}\|PROXY TCP4 $source 127\.0\.0\.1 [0-9]+ $port\|GET /hidden-value HTTP/1\.1\$" ||
            fail "port $port: the mail server received '$body' for $source"
    done
done

# Everyone else is closed out before anything reaches the mail server. 10.0.1.4 is the guest VPN.
before=$(wc -l </tmp/connections)
for port in 993 465; do
    for source in 10.0.1.4 198.51.100.20 127.0.0.1 2001:db8:0:1::1; do
        case $source in *:*) server='[::1]' ;; *) server=127.0.0.1 ;; esac
        if request "https://mail.uye.rocks:$port/" >/dev/null 2>&1; then fail "port $port is open to $source"; fi
    done
done
server=127.0.0.1
[ "$(wc -l </tmp/connections)" = "$before" ] || fail 'a refused client reached the mail server'

# The TLS policy of the sites: AES128-GCM-SHA256 has no forward secrecy and is not in ssl-params.conf.
source=10.0.0.2
for port in 993 465; do
    request -o /dev/null --tls-max 1.2 --ciphers ECDHE-RSA-AES128-GCM-SHA256 "https://mail.uye.rocks:$port/" ||
        fail "port $port refuses TLS 1.2"
    if request -o /dev/null --tls-max 1.2 --ciphers AES128-GCM-SHA256 "https://mail.uye.rocks:$port/" 2>/dev/null; then
        fail "port $port accepts a cipher that the sites refuse"
    fi
done

# 30 connections at a time for one address. The upper bound leaves room for a slow machine.
port=993
source=10.0.0.4
passed=$(request -Z --parallel-immediate --parallel-max 60 -o /dev/null -w '%{exitcode}\n' \
    "https://mail.uye.rocks:$port/hold?n=[1-60]" 2>/dev/null | grep -c '^0$' || true)
if [ "$passed" -lt 30 ] || [ "$passed" -gt 40 ]; then fail "$passed connections at a time passed, expected 30"; fi

# Waits for the silent client.
nginx -s quit
wait "$nginx_pid" || fail 'nginx did not quit cleanly'

# expect_log <what> <remote_addr> <port> <status> [<regex for the rest of the line>]
expect_log() {
    grep -qE "^\{\"time\":\"[^\"]+\",\"remote_addr\":\"$2\",\"server_port\":$3,\"status\":$4,${5:-.*}\}\$" "$log" || {
        grep '"server_port"' "$log" >&2
        fail "the access log has no line for $1"
    }
}
for port in 993 465; do
    expect_log 'a finished connection' 192.168.1.20 "$port" 200 \
        "\"bytes_received\":[0-9]+,\"bytes_sent\":[0-9]+,\"session_time\":[0-9.]+,\"upstream_addr\":\"127\.0\.0\.1:10$port\",\"upstream_connect_time\":\"[0-9.]+\",\"ssl_protocol\":\"TLSv1\.3\",\"ssl_cipher\":\"[A-Z0-9_]+\""
    expect_log 'a refused client' 10.0.1.4 "$port" 403 '.*"upstream_addr":"".*'
    expect_log 'a stopped mail server' 10.0.0.2 "$port" 502
done
expect_log 'too many connections' 10.0.0.4 993 503
expect_log 'a silent client, closed after 10 seconds' 10.0.0.3 993 500 '.*"session_time":(9|1[0-9])\..*'
if grep -F 'hidden-value' "$log" >&2; then fail 'content of a connection reached the log'; fi

echo 'mail listeners, restrictions, PROXY header, TLS policy, limits and log: OK'
