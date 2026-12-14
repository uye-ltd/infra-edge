# Runs last (name order). The login bucket is 5r/m with
# burst 5 (uyepress_auth, not overridden locally): the 6th-7th request in a row
# trips it, while the rest of the site (uyepress_general) stays open.
POST https://press.localhost/api/v1/auth/login
[Options]
repeat: 10
HTTP *

POST https://press.localhost/api/v1/auth/login
HTTP 429
[Asserts]
header "Retry-After" == "60"
header "Content-Type" == "application/json"
jsonpath "$.error" == "too_many_requests"

GET https://press.localhost/
HTTP 200
[Asserts]
jsonpath "$.service" == "uyepress-stub"
