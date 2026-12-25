#!/usr/bin/env bash
# nginx-t.sh — render every template with each env file and validate the result.
#
# For .env.example (production shape) and a freshly generated local env:
#   1. run the image's envsubst step with that env;
#   2. `nginx -t` (dummy certs are mounted at the paths from the env file, the
#      upstream hosts are pointed at 127.0.0.1 so they resolve);
#   3. run gixy (static security analysis) on the rendered config.
#
# Needs only Docker. Usage: tests/config/nginx-t.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

# Accepted gixy findings — every skip needs a reason:
#   add_header_redefinition  named error locations (@rate_limited, …) add their
#                         own headers and intentionally drop security headers
#   hsts_header           reported for the :80 / :443 default servers, which
#                         never serve a site; sites get HSTS from
#                         snippets/common-headers.conf (checked for every
#                         production site by private-sites.sh)
#   return_bypasses_allow_deny  the only `return`s next to an access list are
#                         refusals (guard-rails.conf, auth-public.conf); that
#                         outside clients are denied is checked by private-sites.sh
GIXY_SKIPS=add_header_redefinition,hsts_header,return_bypasses_allow_deny

IMAGE=uye-edge:test
GIXY_IMAGE=uye-edge-gixy:test
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "==> building $IMAGE and $GIXY_IMAGE"
docker build -q -t "$IMAGE" . > /dev/null
docker build -q -t "$GIXY_IMAGE" -f tests/config/gixy.Dockerfile tests/config > /dev/null

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=nginx-t" \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2> /dev/null

LOCAL_ENV_FILE="$WORK/env.local" scripts/init-local-env.sh > /dev/null

env_value() { grep -E "^$2=" "$1" | tail -1 | cut -d= -f2-; }

check() {
    local name="$1" env_file="$2"; shift 2
    local out="$WORK/rendered-$name"
    mkdir -p "$out"
    echo "==> [$name] nginx -t"

    docker run --rm --env-file "$env_file" \
        -v "$WORK/cert.pem:$(env_value "$env_file" NGINX_SSL_CERT_PATH):ro" \
        -v "$WORK/key.pem:$(env_value "$env_file" NGINX_SSL_KEY_PATH):ro" \
        "$@" \
        --entrypoint sh "$IMAGE" -c '
            /docker-entrypoint.d/20-envsubst-on-templates.sh > /dev/null &&
            nginx -t -q &&
            tar -C /etc/nginx -cf - .' | tar -C "$out" -xf -

    echo "==> [$name] gixy"
    docker run --rm -v "$out:/etc/nginx:ro" "$GIXY_IMAGE" --skips "$GIXY_SKIPS" /etc/nginx/nginx.conf
}

check production .env.example
check local "$WORK/env.local" \
    --add-host demo-stub:127.0.0.1 \
    --add-host uyepress-stub:127.0.0.1 \
    -v "$ROOT/local/sites:/etc/nginx/local-sites:ro"

# Run a test script inside an isolated container with the production templates.
behaviour() {
    docker run --rm --network none --cap-add NET_ADMIN --sysctl net.ipv6.conf.all.disable_ipv6=0 --env-file .env.example \
        -v "$WORK/cert.pem:$(env_value .env.example NGINX_SSL_CERT_PATH):ro" \
        -v "$WORK/key.pem:$(env_value .env.example NGINX_SSL_KEY_PATH):ro" \
        -v "$ROOT/tests/config/$1:/$1:ro" \
        --entrypoint sh "$IMAGE" "/$1"
}

echo "==> TLS for the mail program"
behaviour mail.sh

echo "==> private site routing and source restrictions"
behaviour private-sites.sh

echo "nginx config: OK"
