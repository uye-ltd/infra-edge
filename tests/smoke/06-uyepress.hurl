# press.localhost is routed to its own upstream.
GET https://press.localhost/reviews/some-slug
HTTP 200
[Captures]
request_id: header "X-Request-ID"
[Asserts]
jsonpath "$.service" == "uyepress-stub"
jsonpath "$.host" == "press.localhost"
jsonpath "$.path" == "/reviews/some-slug"
jsonpath "$.request_id" == "{{request_id}}"

GET https://press.localhost/api/v1/public/reviews
HTTP 200
[Asserts]
jsonpath "$.service" == "uyepress-stub"
jsonpath "$.path" == "/api/v1/public/reviews"

# The admin area goes through uye-gate.
GET https://press.localhost/api/v1/reviews
HTTP 200
[Asserts]
jsonpath "$.service" == "uye-gate-stub"
jsonpath "$.host" == "press.localhost"
jsonpath "$.path" == "/api/v1/reviews"
header "Content-Security-Policy" exists

GET https://press.localhost/auth/login?next=/admin
HTTP 200
[Asserts]
jsonpath "$.service" == "uye-gate-stub"
jsonpath "$.path" == "/auth/login?next=/admin"

POST https://press.localhost/api/v1/auth/login
{"password": "x"}
HTTP 200
[Asserts]
jsonpath "$.service" == "uye-gate-stub"
jsonpath "$.method" == "POST"

GET https://press.localhost/healthz
HTTP 200
[Asserts]
jsonpath "$.service" == "uye-edge"

# Shared headers plus the site's own CSP (Spotify SDK, Bandcamp audio) instead of the default one.
GET https://press.localhost/
HTTP 200
[Asserts]
header "Strict-Transport-Security" == "max-age=63072000; includeSubDomains; preload"
header "X-Frame-Options" == "DENY"
header "X-Content-Type-Options" == "nosniff"
header "Referrer-Policy" == "strict-origin-when-cross-origin"
header "X-Request-ID" matches /^[0-9a-f]{32}$/
header "Content-Security-Policy" contains "script-src 'self' https://sdk.scdn.co"
header "Content-Security-Policy" contains "frame-src https://sdk.scdn.co"
header "Content-Security-Policy" contains "media-src 'self' blob: https://*.bcbits.com"
header "Content-Security-Policy" contains "frame-ancestors 'none'"
header "Content-Security-Policy" matches /^default-src 'self'; script-src /

# Guard rails apply here too.
GET https://press.localhost/.env
HTTP 404
