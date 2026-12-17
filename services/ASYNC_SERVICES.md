# Async services map (NATS JetStream)

Last checked: 2026-12-17 via SSH to `gunlinux.ru:187`, `n01.gunlinux.ru`, `time.gunlinux.ru`.

## Broker

- Single NATS JetStream server: Docker container `nats` (`nats:2.11-alpine`) on **gunlinux.ru**.
- Client port: `gunlinux.ru:4222` (UFW allows `72.56.74.60` time, `5.44.41.2` n01, `88.201.246.167` home/Mac).
- Monitoring: `127.0.0.1:8222`.
- Config: `/home/loki/nats/nats.conf`; credentials: `/home/loki/nats/.env` (`NATS_URL=nats://app:<password>@...`).
- Storage: named Docker volume `natsdata` mounted at `/data`.

## Streams

All streams: `limits` retention, `discard: old`, `duplicate_window: 2m`, file storage.

| Stream | Subjects | Retention | Producers | Durable pull consumers |
|---|---|---|---|---|
| `CHAT_MESSAGES` | `chat.messages.>` | 7d / 1 GB | `twitch_consumer` (`chat.messages.twitch`), `youtube_consumer` (`chat.messages.youtube`) | `stream_stats_consumer` |
| `DONATIONS` | `donations.events` | 7d / 256 MB | `donation_alerts` (n01) | `beerstat`, `donats-worker` (both get every event) |
| `TWITCH_EVENTS` | `twitch.events` | 1d / 128 MB | `bot_twitch` getter | `twitch-worker`, `local-client` (Mac; both get every event) |
| `TWITCH_OUT` | `twitch.out` | 1d / 128 MB | `donats-worker`, `twitch-worker`, `twitch_mssg.py` CLI | `twitch-sender` |

All consumers use explicit ack, `DeliverPolicy.All`, `max_deliver=10`. Topology is owned by `/home/loki/nats/provision.sh` (also in `services/nats/provision.sh`); services do not redeclare streams.

## Producer / consumer map

| Service | Host | Role |
|---|---|---|
| `twitch_consumer` | gunlinux.ru | consumes Twitch EventSub chat; publishes `chat.messages.twitch` (`Nats-Msg-Id = TWITCH:<message_id>`) |
| `youtube_consumer` | time.gunlinux.ru | polls YouTube live chat; publishes `chat.messages.youtube` (`Nats-Msg-Id = YOUTUBE:<message_id>`) |
| `stream_stats_consumer` | gunlinux.ru | consumes `CHAT_MESSAGES/stream_stats_consumer`; POSTs to `stream_stats` API |
| `donation_alerts` | n01.gunlinux.ru | DonationAlerts gateway listener; publishes `donations.events` |
| `beerstat` | gunlinux.ru | consumes `DONATIONS/beerstat`; POSTs to beerstat API (Twitch announcements disabled via `TWITCH_OUT=-`) |
| `bot_redonats` (`donats-worker`) | gunlinux.ru | consumes `DONATIONS/donats-worker`; publishes announcements to `twitch.out` |
| `bot_twitch` getter | gunlinux.ru | consumes Twitch EventSub; publishes `twitch.events` |
| `bot_twitch` worker | gunlinux.ru | consumes `TWITCH_EVENTS/twitch-worker`; handles commands; publishes replies to `twitch.out` |
| `bot_twitch` sender | gunlinux.ru | consumes `TWITCH_OUT/twitch-sender`; posts to Twitch chat |
| `local_events` | Mac | consumes `TWITCH_EVENTS/local-client`; runs local pay/command tasks |

## Flow overview

```
Twitch EventSub ─► twitch_consumer ─┐
                                    ├─► CHAT_MESSAGES ─► stream_stats_consumer ─► stream_stats API
YouTube live chat ─► youtube_consumer ─┘

DonationAlerts ─► donation_alerts (n01) ─► DONATIONS ─┬─► beerstat ─► beerstat API
                                                      └─► donats-worker ─┐
                                                                         ▼
Twitch EventSub ─► bot_twitch getter ─► TWITCH_EVENTS ─┬─► twitch-worker ┤
                                                       └─► local-client   │
                                                                          ▼
                                                        TWITCH_OUT ─► twitch-sender ─► Twitch chat
```

## Ack mapping

- success → `ack()`
- transient error (network / 5xx from stream_stats) → `nack()`, bounded by `max_deliver=10`
- permanent drop (invalid JSON / 4xx / unknown source) → `reject()`/`term()` (`NatsMessage.reject()` calls JetStream term)

RabbitMQ DLQs were empty; no replacement DLQ stream is used. Failures are logged (and reported to Sentry where configured).

## Deployment notes

- Env var `NATS_URL` replaces all `RABBIT_*` / `amqp_dsn` variables; `.env` files on servers are mode 600.
- `bot_twitch`, `twitch_consumer`, `stream_stats_consumer`, `beerstat`, `bot_redonats` use `127.0.0.1:4222` (host network); `youtube_consumer`, `donation_alerts`, and the Mac client use `gunlinux.ru:4222`.
- `services/nats/provision.sh` and `services/nats/README.md` document topology provisioning.
- Legacy RabbitMQ vhost `/` and all `prod` queues were retired with the `rabbit` container on 2026-12-17.
