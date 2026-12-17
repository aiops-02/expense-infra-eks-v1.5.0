# T9: Internet vs cluster

**Owner:** -

## Do

```bash
# 1. workstation (inside AWS)
k6 run -e DOMAIN=$DOMAIN load/journey.js | tee /tmp/journey-workstation.txt
# 2. laptop (install k6: README)
k6 run -e DOMAIN=<domain> load/journey.js | tee journey-laptop.txt
```

## Watch

| Trend | Workstation | Laptop |
| --- | --- | --- |
| server_app_ms | same | same |
| http_req_connecting, http_req_tls_handshaking | small | much larger |
| internet_and_alb_ms (waiting - app) | small | larger |

## Explain

Where the time really goes for a user is mostly outside our pods. And: p99(total) - p99(app) is NOT the p99 of anything; compare averages.

## Undo

-
