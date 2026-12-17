# NATS JetStream on gunlinux.ru

Container `nats` (`nats:2.11-alpine`), config `/home/loki/nats/nats.conf`,
credentials `/home/loki/nats/.env` (`NATS_PASSWORD`), JetStream volume `natsdata`.

Ports: `4222` (clients; UFW whitelisted for time 72.56.74.60, n01 5.44.41.2,
home 88.201.246.167), `127.0.0.1:8222` (monitoring).

Provision/verify streams and consumers:

```bash
ssh -p 187 gunlinux.ru
. /home/loki/nats/.env
NATS_URL="nats://app:${NATS_PASSWORD}@127.0.0.1:4222" /home/loki/nats/provision.sh
```

Streams: `CHAT_MESSAGES`, `DONATIONS`, `TWITCH_EVENTS`, `TWITCH_OUT`.
