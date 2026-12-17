# NATS JetStream migration — design

Date: 2026-12-17
Status: awaiting approval

## Intent

Move all RabbitMQ traffic off gunlinux.ru onto NATS JetStream, then remove the RabbitMQ container and its data. RabbitMQ currently serves four independent async contours (chat pipeline, donations, Twitch bot events, Twitch outgoing chat). The migration is incremental, one contour at a time, with no dual-publish bridge; RabbitMQ stays running until the last contour moves.

## Goals

- All six async services and the local events consumer run against NATS JetStream with the same JSON payload contracts.
- RabbitMQ container, volume, network rules, and Rabbit-specific env vars are removed from gunlinux.ru.
- `ASYNC_SERVICES.md` and `SERVICES.md` reflect the new topology.

## Non-goals

- No NATS clustering, TLS, or multi-account isolation (single personal server, same trust boundary as today's Rabbit).
- No dual-write compatibility layer between RabbitMQ and NATS.
- No redesign of message payloads or business logic.
- No change to synchronous HTTP paths (`stream_stats` API, `beerstat_api`, Twitch/YouTube APIs).

## Anti-goals

- Losing donations or Twitch commands during cutover windows.
- Leaving a half-migrated queue reachable only from Rabbit so the broker cannot be deleted.
- Rewriting services in a different framework/language.

## Constraints

- Most clients are Python + FastStream (`twitch_consumer`, `youtube_consumer`, `stream_stats_consumer`, `bot_twitch`, `bot_redonats`). FastStream has a NATS JetStream backend.
- `bot_twitch` and `bot_redonats` depend on the shared `requeue` library (`github.com/gunlinux/requeue`), whose `fstream` consumer/publisher and `sender` are Rabbit-only today and must gain NATS support (or be replaced in-place).
- `beerstat` and `donation_alerts` are Rust + `lapin`; they move to `async-nats`.
- `local_events` is in scope and runs on the Mac (PID 994, connected to Rabbit via the OneXray tunnel, seen from the broker as `88.201.246.167`). Its working directory `/Users/loki/projects/gunlinuxbot_new/local_events` was deleted while running; the only source copy on disk is `/Users/loki/projects/bot/local_events` (older, Redis-queue based, no commits). The running code must be recovered/rebuilt for NATS, or the consumer retired, before Rabbit is removed.
- Remote producers on `time.gunlinux.ru` and `n01.gunlinux.ru` reach the broker over the public network; the Mac reaches it via the OneXray tunnel.

## Approaches

1. **Incremental contour-by-contour, no dual publish (chosen).** Deploy NATS, switch one contour at a time using JetStream's retention: producers switch first (messages accumulate in the stream), consumers switch later with `DeliverAll` and catch up. Zero bridge code and no service ever talks to both brokers at once. Short restart gaps of live producers are accepted.
2. Parallel publish to Rabbit + NATS, then switch consumers. Safer for at-most-once loss, but requires temporary dual-write code in every publisher; rejected as over-engineering for this topology.
3. Big-bang rewrite of all services in one release. Faster calendar-wise, higher combined risk; rejected.

## Decisions (2026-12-17)

- Approach 1 chosen, covering all RabbitMQ contours in one plan.
- Short message-loss windows while restarting live producers (`donation_alerts`, `bot_twitch` getter) are accepted; no gateway backfill/replay is built.
- `local_events` stays in scope: it becomes a durable consumer `local-client` on `TWITCH_EVENTS` running on the Mac; it is not retired.

## NATS deployment

- Docker container `nats` on gunlinux.ru (pin current stable `nats:2.x-alpine` tag at deploy time), command `-js -sd /data -m 8222`.
- Persistent named volume `natsdata` mounted at `/data`.
- Ports: `4222` published to host, UFW allows it from `time.gunlinux.ru` / `n01.gunlinux.ru` / home IP as needed. Monitoring `8222` bound to `127.0.0.1` only.
- Auth: one application user/password in `nats.conf` (or `--user/--pass`), URL kept in each service `.env` as `NATS_URL=nats://<user>:<pass>@gunlinux.ru:4222`. Per-service users are not needed initially.
- Single server, no clustering; equivalent failure domain to today's single Rabbit.

### Streams and consumers

All streams use `limits` retention, `discard: old`, `duplicate_window: 2m`. Publishers set `Nats-Msg-Id` where payload has an id (`chat`: `<source>:<message_id>`; others optional) for deduplication.

| Stream | Subjects | Publishers | Durable consumers | Retention |
|---|---|---|---|---|
| `CHAT_MESSAGES` | `chat.messages.>` | `twitch_consumer` → `chat.messages.twitch`; `youtube_consumer` → `chat.messages.youtube` | `stream_stats_consumer` (subject `chat.messages.>`) | 7 days / 1 GB |
| `DONATIONS` | `donations.events` | `donation_alerts` (n01) | `beerstat`, `donats-worker` — both receive every event | 7 days / 256 MB |
| `TWITCH_EVENTS` | `twitch.events` | `bot_twitch` getter | `twitch-worker`, `local-client` — both receive every event | 1 day / 128 MB |
| `TWITCH_OUT` | `twitch.out` | `beerstat`, `donats-worker`, `twitch-worker`, `twitch_mssg.py` CLI | `twitch-sender` (single consumer) | 1 day / 128 MB |

Notes:
- Fanout exchanges map to one subject with multiple durable consumers; JetStream replays the stream per consumer, preserving Rabbit fanout semantics for `donations` (beerstat + donats-worker) and `twitch_getter` (worker + local client).
- `twitch_out` with multiple producers remains a single stream; only one durable consumer drains it.
- `local_events` and `twitch_events` share the `twitch.events` subject; the local client gets its own durable consumer `local-client`.

### Ack semantics

| Rabbit behaviour | JetStream equivalent |
|---|---|
| `ack()` | `msg.ack()` |
| `nack()` / requeue | `msg.nack()` redelivery, bounded by `max_deliver` (e.g. 10) |
| `reject()` / drop | `msg.term()` |
| DLQ exchange + queues | None. Permanent failures are `term`-ed and logged/Sentry; repeated transient failures stop at `max_deliver`. Old Rabbit DLQs were empty. |

`stream_stats_consumer` keeps its current logic: invalid payload and 4xx from stream_stats → term; network/5xx → nak; success → ack.

### Subject/env configuration

Each service replaces its Rabbit env vars with `NATS_URL` plus optional defaults for stream/consumer/subject names:

- `twitch_consumer`: `amqp_dsn` → `NATS_URL`, subject `chat.messages.twitch`.
- `youtube_consumer`: `amqp_dsn` → `NATS_URL`, subject `chat.messages.youtube`.
- `stream_stats_consumer`: `amqp_dsn`/`amqp_queue`/`amqp_exchange` → `NATS_URL`, `NATS_STREAM=CHAT_MESSAGES`, `NATS_CONSUMER=stream_stats_consumer`, `NATS_SUBJECT=chat.messages.>`.
- `donation_alerts`: `RABBIT_MQ_DSN` → `NATS_URL`, publish subject `donations.events`.
- `beerstat`: `RABBIT_URL`/`BEER_STAT`/`TWITCH_OUT`/`BEER_DLQ` → `NATS_URL`; consume `DONATIONS`/`beerstat`, publish `twitch.out`; drop DLQ config. Keep `BEER_URL` HTTP call unchanged.
- `bot_redonats`: `RABBIT_URL`/`RABBIT_ALERTS`/`RABBIT_VHOST` → `NATS_URL`; consume `DONATIONS`/`donats-worker`, publish `twitch.out`.
- `bot_twitch`: `RABBIT_URL`/`RABBIT_VHOST`/`RABBIT_EXCHANGE` → `NATS_URL`; getter publishes `twitch.events`; worker consumes `TWITCH_EVENTS`/`twitch-worker` and publishes `twitch.out`; sender consumes `TWITCH_OUT`/`twitch-sender`.
- `local_events` consumer on Mac: point at `NATS_URL`, durable consumer `local-client` on `TWITCH_EVENTS` (or retire).

### Library changes

- Python services switch from `faststream.rabbit` to `faststream.nats` (`NatsBroker`, JetStream stream/consumer classes), keeping existing handlers and payload models. Dependency extra becomes `faststream[nats]`.
- `requeue` gains NATS equivalents (consumer/publisher/sender) or an adapter, and `bot_twitch` / `bot_redonats` switch to them; version pinned via existing git dependency.
- `beerstat` and `donation_alerts` replace `lapin` with `async-nats` JetStream publish/pull-consumer; existing retry/confirm logic is adapted to JetStream publish acks and `ack`/`nak`/`term`.

## Rollout phases

Each phase keeps a single broker per service: producers switch first into the new stream, then consumers switch and drain with `DeliverAll`.

Phase 0 — NATS up:
- Add `nats` container + volume + config; open UFW 4222 for the three producers/consumers and the Mac (or keep the Mac on the existing OneXray tunnel route); create the four streams and durable consumers; verify with `nats` CLI and restart policy. Rabbit untouched.

Phase 1 — Chat trio (pilot):
- Update `twitch_consumer`, `youtube_consumer`, `stream_stats_consumer` code/config. Switch publishers first (`chat.messages.twitch` / `chat.messages.youtube`) so the stream buffers; then switch `stream_stats_consumer` to durable consumer on `CHAT_MESSAGES` with `DeliverAll`.
- Verify: stream depth increases on publish, consumer acks to 0 pending, rows appear in `stream_stats`, no `messages` traffic on Rabbit.

Phase 2 — Donations contour + `twitch.out` publishers:
- Update `donation_alerts`, `beerstat`, `bot_redonats`. Switch `donation_alerts` publisher first so `DONATIONS` buffers; then switch `beerstat` and `bot_redonats` fully to NATS (consume `DONATIONS` with `DeliverAll`, publish announcements to `TWITCH_OUT` stream). Their `twitch.out` announcements buffer in the stream while `twitch-sender` still runs on Rabbit; `twitch-worker`'s announcements still go through Rabbit to `twitch-sender`.
- Verify: test donation payload reaches `DONATIONS`, both durable consumers ack, beerstat records it, announcements are queued in `TWITCH_OUT`.

Phase 3 — Twitch bot contour + local client:
- Update `bot_twitch` (getter, worker, sender), `twitch_mssg.py`, and the Mac `local_events` client.
- Switch getter publisher first so `TWITCH_EVENTS` buffers; switch `twitch-worker` (consume `TWITCH_EVENTS`, publish to `TWITCH_OUT`) and the Mac `local-client` consumer; drain Rabbit's `twitch_out`, then switch `twitch-sender` (delivers all buffered `TWITCH_OUT` messages).
- Verify: Twitch event → `twitch.events` → worker command handling → `twitch.out` → sender posts to Twitch; `local_events` received on Mac; Rabbit queues empty.

Phase 4 — Decommission Rabbit:
- Confirm `rabbitmqctl list_connections` has no app connections and queues are drained/not needed.
- Stop and remove `rabbit` container and `rabbitdata` volume; remove UFW 5674 rule; clean Rabbit env vars from `.env` files and systemd units; update `ASYNC_SERVICES.md` and `SERVICES.md`.
- Final check: all services healthy, logs/Sentry clean, restart of each service succeeds without Rabbit.

## Verification

- Per phase: `nats stream info`, `nats consumer info`, `nats stream view`, service logs, Sentry, and the existing functional check (chat row in stream_stats; beerstat donation; Twitch chat reply).
- Final: no `rabbit` container/image/volume, no references to `amqp://` or `RABBIT_` in deployed `.env` files, all units running.

## Risks and open items

- `requeue` is Rabbit-only; its NATS adaptation is the largest shared-code change.
- Exact FastStream NATS ack API (`nack`/`term`) and JetStream pull vs push subscriber API must be checked against the installed FastStream version during implementation.
- `local_events` running process (PID 994) was started from a deleted directory; its source differs from the Redis-based `/Users/loki/projects/bot/local_events`. Recover/rebuild the source for NATS consumption before Phase 3 (it is on the Mac and in scope).
- Restart gaps of live producers lose events that arrive while the service is down (accepted; no backfill).
- Stream retention/disk usage must be monitored (`nats server report jetstream`) to keep `/data` bounded.
