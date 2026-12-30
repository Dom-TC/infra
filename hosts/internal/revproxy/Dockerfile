# Caddy with the Cloudflare DNS plugin, so it can get certificates for
# *.djtc.me without being reachable from the internet.
ARG CADDY_VERSION=2.11.9

FROM caddy:${CADDY_VERSION}-builder AS builder
RUN xcaddy build --with github.com/caddy-dns/cloudflare@v0.2.4

FROM caddy:${CADDY_VERSION}
COPY --from=builder /usr/bin/caddy /usr/bin/caddy

# Repeated as user: in compose.yaml. It can still listen on 80 and 443,
# because Docker lets any user bind low ports inside a container.
USER 10001:10001
