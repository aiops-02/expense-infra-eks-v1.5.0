# T10: Connection reuse (keepalive)

**Owner:** expense (their nginx config)

## Do

```bash
kubectl -n expense edit configmap frontend-nginx
#  upstream backend_api { ... }:  uncomment   keepalive 16;
#  location /api/:  add   proxy_http_version 1.1;   proxy_set_header Connection "";
kubectl -n expense rollout restart deploy/frontend
k6 run -e DOMAIN=$DOMAIN load/journey.js
```

## Watch

| Look at | Expected |
| --- | --- |
| `upstream_connect_time` in the nginx lines | `0.000` for most requests (connection reused) |
| nginx -> backend segment | smaller |

## Explain

Without keepalive every proxied request opens a new TCP connection to the backend. Small inside a VPC, but it adds up (and with T6 delay it is very visible).

## Undo

`terraform apply` restores the ConfigMap; restart the frontend.
