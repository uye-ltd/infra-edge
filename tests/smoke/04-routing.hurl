# Each site proxies to its own upstream; X-Request-ID reaches the upstream.
GET https://demo.localhost/api/v1/public/users
HTTP 200
[Captures]
request_id: header "X-Request-ID"
[Asserts]
jsonpath "$.service" == "demo-stub"
jsonpath "$.host" == "demo.localhost"
jsonpath "$.path" == "/api/v1/public/users"
jsonpath "$.request_id" == "{{request_id}}"

# The same path on press.localhost reaches its own upstream.
GET https://press.localhost/api/v1/public/users
HTTP 200
[Asserts]
jsonpath "$.service" == "uyepress-stub"
jsonpath "$.host" == "press.localhost"
jsonpath "$.path" == "/api/v1/public/users"
