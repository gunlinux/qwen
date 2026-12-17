# NATS JetStream Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move all RabbitMQ contours (`chat`, `donations`, `twitch events`, `twitch out`, `local events`) to NATS JetStream on gunlinux.ru and remove the RabbitMQ broker.

**Architecture:** One NATS JetStream container on gunlinux.ru with four streams (`CHAT_MESSAGES`, `DONATIONS`, `TWITCH_EVENTS`, `TWITCH_OUT`) and durable pull consumers. Roll out contour-by-contour: producers switch first so JetStream buffers, consumers switch later with `DeliverAll`. No service speaks to both brokers at once; no dual-publish.

**Tech Stack:** NATS JetStream, FastStream `faststream[nats]` (Python), `async-nats` (Rust), Docker/systemd on gunlinux.ru/n01/time, Mac local client.

**Spec:** `/Users/loki/plain/services/docs/superpowers/specs/2026-12-17-nats-jetstream-migration-design.md`

## Global Constraints

- Broker: single container `nats` on gunlinux.ru, AMQP-replacement port `4222`, monitoring `127.0.0.1:8222`, JetStream storage `/data` (named volume `natsdata`).
- Streams: `CHAT_MESSAGES` (`chat.messages.>`, max_age 7d, max_bytes 1GB), `DONATIONS` (`donations.events`, 7d/256MB), `TWITCH_EVENTS` (`twitch.events`, 1d/128MB), `TWITCH_OUT` (`twitch.out`, 1d/128MB). All `limits` retention, `discard: old`, `duplicate_window: 2m`.
- Durable pull consumers (explicit ack, `DeliverPolicy.All`, `max_deliver=10`): `CHAT_MESSAGES/stream_stats_consumer`; `DONATIONS/beerstat`, `DONATIONS/donats-worker`; `TWITCH_EVENTS/twitch-worker`, `TWITCH_EVENTS/local-client`; `TWITCH_OUT/twitch-sender`.
- Message JSON contracts are unchanged (`MessageCreate`, `DonationPayload`, `FQueueMessage`, `AlertEvent`).
- Ack mapping: success `ack()`; transient `nack()` (bounded by max_deliver); permanent `term()`.
- Env var names: `NATS_URL` replaces `RABBIT_URL`/`RABBIT_MQ_DSN`/`RABBIT_ALERTS`/`amqp_dsn` everywhere; Rabbit-specific vars (`RABBIT_VHOST`, `RABBIT_EXCHANGE`, `BEER_STAT`, `BEER_DLQ`, `amqp_queue`, `amqp_exchange`) are removed.
- Subject names: `chat.messages.twitch`, `chat.messages.youtube`, `donations.events`, `twitch.events`, `twitch.out`.
- Library deps: Python services use `faststream[nats]>=0.7.4`; Rust services use `async-nats` (installed via `cargo add async-nats`, `lapin` removed).
- Every task ends with the repo's standard checks: Python `uv run pytest` + `uv run ruff check` (+ `uv run mypy src/` where configured); Rust `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test`.

## Review Focus

- Malformed JSON or unknown `source` in a chat message reaches `stream_stats_consumer`: expect permanent drop (`term`), not a redelivery loop.
- `stream_stats` returns 5xx or is unreachable: expect `nak` retries capped by `max_deliver=10`, not `term` and not infinite redelivery.
- Broker is down at producer startup (`donation_alerts`, chat producers, `beerstat`): expect reconnect/logging without process crash and without losing the live event loop.
- Duplicate `message_id` from a producer: expect JetStream `Nats-Msg-Id` deduplication within `duplicate_window` on `CHAT_MESSAGES`.
- Two consumers on one fanout contour (`DONATIONS`: `beerstat` + `donats-worker`; `TWITCH_EVENTS`: `twitch-worker` + `local-client`): expect each durable consumer to receive every message independently.

---

### Task 1: NATS JetStream server and topology

**Files:**
- Create on gunlinux.ru: `/home/loki/nats/nats.conf`
- Create locally: `/Users/loki/plain/services/nats/provision.sh`, `/Users/loki/plain/services/nats/README.md`

**Interfaces:**
- Consumes: nothing
- Produces: reachable `nats://app:<password>@gunlinux.ru:4222`, four streams and six durable consumers matching Global Constraints

- [ ] **Step 1: Create NATS config and container**

On gunlinux.ru (`ssh -p 187 gunlinux.ru`):

```bash
mkdir -p /home/loki/nats
# nats.conf with:
#   port: 4222
#   http_port: 8222
#   authorization { users: [ { user: app, password: "<generated>" } ] }
#   jetstream { store_dir: "/data" }
docker run -d --name nats --restart unless-stopped \
  -p 4222:4222 -p 127.0.0.1:8222:8222 \
  -v natsdata:/data \
  -v /home/loki/nats/nats.conf:/etc/nats/nats.conf:ro \
  <pinned nats:2.x-alpine image> -c /etc/nats/nats.conf -js -sd /data -m 8222
```

- [ ] **Step 2: Open UFW 4222 for peers**

Allow TCP 4222 from `72.56.74.60` (time), from `88.201.246.167` (Mac/OneXray), and from n01's public IP (read with `ssh n01.gunlinux.ru curl -s ifconfig.me`). Verify with `ufw status numbered`.

- [ ] **Step 3: Provision streams and consumers**

Create `services/nats/provision.sh` running `nats` CLI from `natsio/nats-box` (`--network host`) against `nats://app:$NATS_PASSWORD@127.0.0.1:4222`:

- `stream add CHAT_MESSAGES --subjects 'chat.messages.>' --retention limits --discard old --max-bytes 1073741824 --max-age 168h --duplicate-window 2m --storage file`
- `stream add DONATIONS --subjects 'donations.events' --retention limits --discard old --max-bytes 268435456 --max-age 168h --duplicate-window 2m --storage file`
- `stream add TWITCH_EVENTS --subjects 'twitch.events' --retention limits --discard old --max-bytes 134217728 --max-age 24h --duplicate-window 2m --storage file`
- `stream add TWITCH_OUT --subjects 'twitch.out' --retention limits --discard old --max-bytes 134217728 --max-age 24h --duplicate-window 2m --storage file`
- `consumer add <STREAM> <CONSUMER> --pull --filter '<subject>' --ack explicit --deliver all --max-deliver 10 --replay instant` for all six consumers from Global Constraints.

- [ ] **Step 4: Verify topology**

Run: `curl -fsS http://127.0.0.1:8222/healthz && nats stream ls && nats consumer ls CHAT_MESSAGES` (inside nats-box).
Expected: `ok`, four streams `CHAT_MESSAGES DONATIONS TWITCH_EVENTS TWITCH_OUT`, consumers list with six durable names.

- [ ] **Step 5: Commit provisioning files**

```bash
git add services/nats
git commit -m "infra: add NATS JetStream topology provisioning"
```

---

### Task 2: `requeue` library NATS consumer/publisher/sender

**Files:**
- Clone `https://github.com/gunlinux/requeue` to `/Users/loki/plain/services/repos/requeue`
- Modify: `requeue/fstream/consumer.py`, `requeue/fstream/publisher.py`, `requeue/sender/sender.py`, `requeue/pyproject.toml`
- Test: create `tests/test_nats.py`

**Interfaces:**
- Consumes: FastStream `NatsBroker`, `JStream`, `AckPolicy`
- Produces:
  - `NatsConsumer(broker: NatsBroker, worker: Callable[[FQueueMessage], Awaitable[None]], stream: str, consumer: str, subject: str, logger: logging.Logger | None = None)` with `async def consume() -> None`
  - `NatsPublisher(broker: NatsBroker, subject: str)` with `async def publish(message: FQueueMessage) -> None`
  - `NatsSender(subject_name: str, broker: NatsBroker | None, source: str = '')` implementing `SenderABC` (`async def send_message(message: str, source: str = '') -> None`)

- [ ] **Step 1: Write failing tests in `tests/test_nats.py`**

Tests use duck-typed FakeNatsBroker recording `subscriber` decorator calls and `publish` calls:
- `test_nats_consumer_subscribes_with_durable_js_stream`: `NatsConsumer(...).consume()` registers subscriber with `subject`, `durable == "twitch-worker"`, `stream.name == "TWITCH_EVENTS"`, `ack_policy == AckPolicy.MANUAL`; worker success calls `msg.ack()`, worker exception calls `msg.nack()`.
- `test_nats_publisher_publishes_to_subject`: `NatsPublisher.publish(msg)` sends payload to `"twitch.out"` and connects if needed.
- `test_nats_sender_builds_fqueue_message`: `NatsSender.send_message("hi")` publishes `FQueueMessage(event="mssg", data=FQueueEvent(event_type="mssg", message="hi"))` to configured subject.

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd /Users/loki/plain/services/repos/requeue && uv run pytest tests/test_nats.py -v`
Expected: FAIL `ImportError: cannot import name 'NatsConsumer'`.

- [ ] **Step 3: Implement NATS classes**

In `requeue/fstream/consumer.py` add `NatsConsumer` using `FastStream(broker)`, `@broker.subscriber(subject, stream=JStream(stream, subjects=[subject]), durable=consumer, pull_sub=True, ack_policy=AckPolicy.MANUAL)`, `msg: NatsMessage`; worker success `msg.ack()`, failure log + `msg.nack()`. In `publisher.py` add `NatsPublisher` with lazy `broker.connect()` and `broker.publish(message, subject=subject)`. In `sender/sender.py` add `NatsSender` mirroring `Sender` but using `NatsPublisher`. Add `faststream[nats]>=0.7.4` to `pyproject.toml` (keep rabbit extra for existing classes until bot repos switch).

- [ ] **Step 4: Verify**

Run: `uv run pytest -v && uv run ruff check`
Expected: PASS, no lint errors.

- [ ] **Step 5: Commit and push**

```bash
git add requeue pyproject.toml tests/test_nats.py
git commit -m "feat: add NATS JetStream consumer, publisher and sender"
git push
```

---

### Task 3: `twitch_consumer` → `chat.messages.twitch`

**Files:**
- Modify: `src/infrastructure/config.py`, `src/publisher.py`, `src/__main__.py`, `pyproject.toml`
- Test: `test/test_publish.py` (update), `test/test_main.py` (update mocks if needed)

**Interfaces:**
- Consumes: `Settings.nats_url: str`, `Settings.nats_subject: str = "chat.messages.twitch"`, `Settings.nats_stream: str = "CHAT_MESSAGES"`
- Produces: `make_broker(settings) -> NatsBroker`; `ensure_topology(broker, settings) -> None`; `publish_message(broker, message, settings) -> None`; `to_message_create(message, channel_id) -> MessageCreate` unchanged

- [ ] **Step 1: Update failing tests in `test/test_publish.py`**

Replace Rabbit fakes/assertions with NATS:
- `test_ensure_topology_declares_stream`: calls `ensure_topology`; asserts stream name `"CHAT_MESSAGES"`, subjects contain `"chat.messages.>"`, `max_bytes == 1_073_741_824`, `max_age == 7 * 24 * 3600`, `duplicate_window == 120`.
- `test_publish_message_publishes_to_subject`: asserts publish called with subject `"chat.messages.twitch"` and `headers["Nats-Msg-Id"] == "TWITCH:tw-1"` (source lowercased or uppercase — pick `f"{payload.source.name}:{payload.message_id}"`).
- Keep `test_publish_message_payload_is_unchanged`, `test_publish_message_uses_message_stream_id_as_channel`, and `to_message_create` tests unchanged.

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd /Users/loki/plain/services/repos/twitch_consumer && uv run pytest test/test_publish.py -v`
Expected: FAIL importing `ExchangeType`/asserting Rabbit exchange.

- [ ] **Step 3: Implement NATS publisher**

`config.py`: remove `AmqpDsn`/`amqp_*`; add `nats_url: str = "nats://app:password@localhost:4222"`, `nats_stream: str = "CHAT_MESSAGES"`, `nats_subject: str = "chat.messages.twitch"`. `publisher.py`: use `NatsBroker(url=settings.nats_url)`; `ensure_topology` declares `JStream(settings.nats_stream, subjects=["chat.messages.>"], max_bytes=1_073_741_824, max_age=7*24*3600, duplicate_window=120, declare=True)` via `broker.stream`/declare API; `publish_message` calls `broker.publish(payload.model_dump(mode="json"), subject=settings.nats_subject, stream=settings.nats_stream, headers={"Nats-Msg-Id": f"{payload.source.name}:{payload.message_id}"})`. Update `pyproject.toml` extra to `faststream[cli,nats]>=0.7.4`. Update `src/__main__.py` only if `make_broker`/`ensure_topology` signatures changed (keep same names).

- [ ] **Step 4: Verify**

Run: `uv run pytest -v && uv run ruff check . && uv run mypy src/`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add src test pyproject.toml uv.lock
git commit -m "feat: publish Twitch chat messages to NATS JetStream"
```

---

### Task 4: `youtube_consumer` → `chat.messages.youtube`

**Files (time.gunlinux.ru checkout `/home/loki/youtube_consumer` or local copy):**
- Modify: `src/config.py`, `src/publisher.py`, `pyproject.toml`
- Test: `test/test_publish.py`, `test/test_main.py`

**Interfaces:**
- Produces: `Settings.nats_url: str`, `Settings.nats_subject: str = "chat.messages.youtube"`, `Settings.nats_stream: str = "CHAT_MESSAGES"`; `make_broker`, `ensure_exchange(broker, settings)`, `publish_message` keep names

- [ ] **Step 1: Update `test/test_publish.py` first**

- `test_ensure_exchange_declares_stream`: stream `"CHAT_MESSAGES"`, subjects include `"chat.messages.>"`, limits identical to Task 3.
- `test_publish_message_publishes_to_subject`: subject `"chat.messages.youtube"`, header `Nats-Msg-Id == "YOUTUBE:yt-1"`.
- Keep payload tests unchanged (`source == 1`, channel `"channel"`).

- [ ] **Step 2: Run tests and see them fail**

Run: `uv run pytest test/test_publish.py -v`
Expected: FAIL on Rabbit imports/assertions.

- [ ] **Step 3: Implement**

Replace config Rabbit fields with NATS fields; publisher uses `NatsBroker`, `JStream` same parameters as Task 3; `publish_message` publishes JSON to `chat.messages.youtube` with `Nats-Msg-Id`. Update `pyproject.toml` to `faststream[cli,nats]>=0.7.4`. Adjust `test/test_main.py` mock broker method names if it stubs Rabbit methods.

- [ ] **Step 4: Verify**

Run: `uv run pytest -v && uv run ruff check . && uv run mypy src/`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add src test pyproject.toml uv.lock
git commit -m "feat: publish YouTube chat messages to NATS JetStream"
```

---

### Task 5: `stream_stats_consumer` → durable `CHAT_MESSAGES/stream_stats_consumer`

**Files (server checkout `/home/loki/projects/stream_stats_consumer` or local copy):**
- Modify: `src/config.py`, `src/consumer.py`, `pyproject.toml`, `env.example`, `test/test_consumer.py`

**Interfaces:**
- Consumes: `Settings.nats_url: str`, `Settings.nats_stream = "CHAT_MESSAGES"`, `Settings.nats_consumer = "stream_stats_consumer"`, `Settings.nats_subject = "chat.messages.>"`
- Produces: `handle_message(body: bytes, client, api)` unchanged; `on_message(msg: NatsMessage, client)` settles via `ack`/`nack`/`term`
- Produces: subscriber bound to subject `chat.messages.>`, stream `CHAT_MESSAGES`, durable `stream_stats_consumer`, explicit ack

- [ ] **Step 1: Update `test/test_consumer.py`**

Replace `test_subscriber_binds_queue_to_fanout_exchange` with:
- `test_subscriber_uses_jetstream_durable`: `[subscriber] = broker.subscribers`; asserts `subscriber.subject == "chat.messages.>"` (or stream name `"CHAT_MESSAGES"`), `subscriber.durable == "stream_stats_consumer"`, `subscriber.stream.name == "CHAT_MESSAGES"`, `subscriber.ack_policy == AckPolicy.MANUAL`.
- Add `test_permanent_error_terms_message` and `test_transient_error_nacks_message`: call `on_message(fake_msg, client)` where `fake_msg.body` is invalid/500 payload and assert `fake_msg.term`/`fake_msg.nack` awaited.
Keep all `handle_message` tests (success/full payload/4xx/5xx/network/malformed) unchanged.

- [ ] **Step 2: Run tests to verify they fail**

Run: `uv run pytest test/test_consumer.py -v`
Expected: FAIL importing `ExchangeType` / Rabbit subscriber shape.

- [ ] **Step 3: Implement NATS consumer**

`config.py`: replace amqp fields with `nats_url: str`, `nats_stream`, `nats_consumer`, `nats_subject`. `consumer.py`: `NatsBroker(url=settings.nats_url)`; decorate `on_message` with `@broker.subscriber(settings.nats_subject, stream=JStream(settings.nats_stream, subjects=["chat.messages.>"], max_bytes=1_073_741_824, max_age=7*24*3600, duplicate_window=120), durable=settings.nats_consumer, pull_sub=True, ack_policy=AckPolicy.MANUAL)`; use `NatsMessage`; on `RejectedError` → `await msg.term()`, `DeliveryError`/unexpected → `await msg.nack()`, success → `await msg.ack()`. `pyproject.toml` extra `faststream[cli,nats]>=0.7.4`; `env.example` replace amqp lines with `nats_url=...`.

- [ ] **Step 4: Verify**

Run: `uv run pytest -v && uv run ruff check . && uv run mypy src/`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add src test pyproject.toml uv.lock env.example
git commit -m "feat: consume chat messages from NATS JetStream"
```

---

### Task 6: `beerstat` (Rust) → `DONATIONS/beerstat` + publish `twitch.out`

**Files:**
- Modify: `Cargo.toml` (`cargo remove lapin`, `cargo add async-nats`), `src/config.rs`, `src/main.rs`
- Tests: `src/config.rs` mod tests, `src/message.rs` mod tests unchanged, add config tests

**Interfaces:**
- Consumes: `Config { nats_url: String, donate_url: String, twitch_subject: Option<String>, twitch_admin: String }`; env `NATS_URL`, `BEER_URL`, `TWITCH_OUT`, `TWITCH_ADMIN`
- Produces: `consume(config, http)` uses durable pull consumer `DONATIONS/beerstat` filtered on `donations.events`; `announce(config, nats, payload, subject)` publishes to `config.twitch_subject`

- [ ] **Step 1: Write failing config tests in `src/config.rs`**

Replace DLQ/queue tests with:
- `twitch_subject_defaults_to_twitch_out`: `Config::from_env()` with no `TWITCH_OUT` gives `Some("twitch.out")`.
- `empty_or_off_disables_twitch_announcements`: same loop over `["", " ", "-", "off", "NONE"]` gives `None`.
- `nats_url_reads_env`: `NATS_URL=nats://test:4222` yields `nats_url == "nats://test:4222"`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd /Users/loki/plain/services/repos/beerstat && cargo test config::tests -v`
Expected: FAIL compile: `Config` has no field `twitch_subject`/`nats_url`.

- [ ] **Step 3: Implement**

`Cargo.toml`: remove `lapin`, add `async-nats` (via `cargo add async-nats`). `config.rs`: constants `DEFAULT_NATS_URL = "nats://app:password@localhost:4222"`, `DEFAULT_TWITCH_SUBJECT = "twitch.out"`, `DONATIONS_STREAM = "DONATIONS"`, `DONATIONS_CONSUMER = "beerstat"`, `DONATIONS_SUBJECT = "donations.events"`; remove `DEFAULT_QUEUE`, `DEFAULT_RABBIT_URL`, `DLQ_SUFFIX`, `dlq_routing_key`; keep `optional_name` for `TWITCH_OUT`. `main.rs`: remove lapin imports/DLQ code/queue declare; `consume` connects `async_nats::connect(&config.nats_url)`, creates JetStream context, `get_or_create_consumer(DONATIONS_STREAM, ConsumerConfig { durable_name: Some(DONATIONS_CONSUMER.into()), filter_subject: DONATIONS_SUBJECT.into(), ack_policy: AckPolicy::Explicit, deliver_policy: DeliverPolicy::All, max_deliver: 10, ..Default::default() })`, loops pull messages; success `msg.ack().await`, failure `msg.ack_with(AckKind::Nak(None)).await` (permanent parse failures may use `AckKind::Term`); `handle` takes `&async_nats::Client`; `announce` uses `nats.publish(subject, body).await` + `nats.flush().await` (no `mandatory`/confirm; failures logged and swallowed).

- [ ] **Step 4: Verify**

Run: `cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Cargo.toml Cargo.lock src
git commit -m "feat: consume donations and publish announcements via NATS JetStream"
```

---

### Task 7: `donation_alerts` (Rust) → publish `donations.events`

**Files:**
- Modify: `Cargo.toml` (`cargo remove lapin`, `cargo add async-nats`), `src/config.rs`, `src/publish.rs`, `src/stream.rs`
- Tests: `src/publish.rs`, `src/config.rs` mod tests

**Interfaces:**
- Consumes: `Config { nats_url: String, ... }` with env `NATS_URL`
- Produces: `publish::SUBJECT: &str = "donations.events"`, `publish::STREAM: &str = "DONATIONS"`, `publish::NatsPublisher::new(dsn)` implementing `Publisher` (`publish(&mut self, body: &[u8]) -> Result<()>`), `publish_with_retry` unchanged

- [ ] **Step 1: Update failing tests**

`publish.rs`:
- `test_subject_is_donations_events`: assert `SUBJECT == "donations.events"` and `STREAM == "DONATIONS"`.
- Keep `publish_with_retry` tests using `FakePublisher` unchanged. Remove `fanout_name_and_empty_routing_key` and `published_messages_are_persistent`.
`config.rs`: replace Rabbit DSN precedence/unset tests with `nats_url_follows_env_precedence` (env vs `.env` file, `NATS_URL`) and `nats_url_unset_is_none`.

- [ ] **Step 2: Run tests and see them fail**

Run: `cd /Users/loki/plain/services/repos/donation_alerts && cargo test`
Expected: FAIL compile referencing missing `SUBJECT`/`nats_url`.

- [ ] **Step 3: Implement**

`Cargo.toml`: swap `lapin` for `async-nats`. `config.rs`: `rabbit_mq_dsn` → `nats_url`, env `NATS_URL`; `require_dsn` unchanged behavior. `publish.rs`: remove `lapin` imports, `EXCHANGE`/`ROUTING_KEY`/`publish_properties`; add `pub const STREAM: &str = "DONATIONS"; pub const SUBJECT: &str = "donations.events";`; replace `RabbitPublisher` with `NatsPublisher { dsn, client: Option<async_nats::Client> }`: `preflight()` connects; `publish()` lazily connects, `client.publish(SUBJECT, Bytes::from(body.to_vec())).await`, then `client.flush().await`; error drops client for reconnect. `stream.rs`: `config::require_dsn(config.nats_url.clone())`, `publish::NatsPublisher::new(dsn)`.

- [ ] **Step 4: Verify**

Run: `cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Cargo.toml Cargo.lock src
git commit -m "feat: publish donations to NATS JetStream"
```

---

### Task 8: `bot_redonats` → `DONATIONS/donats-worker` + publish `twitch.out`

**Files (checkout `/home/loki/projects/bot/bot_redonats`):**
- Modify: `donats/settings.py`, `donats/consumer.py`, `donats/publisher.py`, `donats/sender.py`, `donats_worker.py`, `pyproject.toml`
- Test: `tests/units/test_consumer.py`, add `tests/units/test_publisher.py`

**Interfaces:**
- Consumes: `settings.nats_url`; constants `DONATIONS_STREAM="DONATIONS"`, `DONATIONS_SUBJECT="donations.events"`, `DONATIONS_CONSUMER="donats-worker"`, `TWITCH_OUT_SUBJECT="twitch.out"`
- Produces: `NatsConsumer(broker: NatsBroker, worker: Callable[[dict[str, Any]], Awaitable[None]], stream: str, durable: str, subject: str, logger=None)`; `Publisher(subject: str, broker: NatsBroker)`; `Sender(subject_name: str, broker: NatsBroker | None, source: str = '')`

- [ ] **Step 1: Update failing tests**

`test_consumer.py`: rename imports to `NatsConsumer`; `make_consumer` passes `broker=Mock()`, `worker=AsyncMock()`, `stream="DONATIONS"`, `durable="donats-worker"`, `subject="donations.events"`; keep stop-on-exit/cancellation tests. Add `test_worker_exception_nacks`: worker raises, `NatsMessage.nack` awaited, not `ack`.
`test_publisher.py`: `Publisher(subject="twitch.out", broker=fake_broker)` publishes `FQueueMessage` to `"twitch.out"` and connects lazily.

- [ ] **Step 2: Run tests and see them fail**

Run: `uv run pytest tests/units -v`
Expected: FAIL import `NatsConsumer` / `faststream.rabbit` traces.

- [ ] **Step 3: Implement**

`settings.py`: remove `rabbit_url`, `rabbit_vhost`, `rabbit_alerts`; add `nats_url: str = os.environ.get('NATS_URL', '')`; add the four constants; keep `TWITCH_OUT` removed (callers use `TWITCH_OUT_SUBJECT`). `consumer.py`: `NatsConsumer` using `NatsBroker`, `@broker.subscriber(subject, stream=JStream(stream, subjects=[subject], max_bytes=268_435_456, max_age=7*24*3600, duplicate_window=120), durable=durable, pull_sub=True, ack_policy=AckPolicy.MANUAL)`, `NatsMessage`; success `ack()`, exception log + `nack()`. `publisher.py`: `@dataclass class Publisher { subject: str; broker: NatsBroker; connected: bool = False }` publishing via `broker.publish(message=message, subject=self.subject)`. `sender.py`: `Sender` takes `subject_name` and `NatsBroker`, constructs `Publisher(subject=subject_name, broker=broker)`. `donats_worker.py`: one `NatsBroker(settings.nats_url)` for both consume and publish; `Sender(subject_name=settings.TWITCH_OUT_SUBJECT, broker=broker)`; `NatsConsumer(broker=broker, worker=donat_handler.on_message, stream=settings.DONATIONS_STREAM, durable=settings.DONATIONS_CONSUMER, subject=settings.DONATIONS_SUBJECT).consume()`. `pyproject.toml`: `faststream[nats]>=0.7.4`.

- [ ] **Step 4: Verify**

Run: `uv run pytest -v && uv run ruff check && uv run pyright`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add donats donats_worker.py pyproject.toml uv.lock tests
git commit -m "feat: consume donations and publish alerts via NATS JetStream"
```

---

### Task 9: `bot_twitch` → `TWITCH_EVENTS` / `TWITCH_OUT`

**Files (checkout `/Users/loki/plain/services/repos/bot_twitch`):**
- Modify: `retwitch/settings.py`, `retwitch_getter.py`, `retwitch_worker.py`, `retwitch_sender.py`, `twitch_mssg.py`, `pyproject.toml`
- Tests: add `tests/test_nats_wiring.py` (unit tests for wiring/config)

**Interfaces:**
- Consumes: `settings.NATS_URL`; constants `TWITCH_EVENTS_STREAM="TWITCH_EVENTS"`, `TWITCH_EVENTS_SUBJECT="twitch.events"`, `TWITCH_EVENTS_CONSUMER="twitch-worker"`, `TWITCH_OUT_STREAM="TWITCH_OUT"`, `TWITCH_OUT_SUBJECT="twitch.out"`, `TWITCH_OUT_CONSUMER="twitch-sender"`, `LOCAL_EVENTS_CONSUMER="local-client"`
- Consumes from Task 2: `NatsConsumer`, `NatsPublisher`, `NatsSender`

- [ ] **Step 1: Write failing tests in `tests/test_nats_wiring.py`**

- `test_settings_required_nats_url`: with `NATS_URL` set, `settings.NATS_URL == value`; with it unset, import/settings raises the configured error (use `importlib.reload` in test).
- `test_getter_publishes_to_twitch_events`: with fake `NatsBroker`, `NatsPublisher` gets subject `"twitch.events"`.
- `test_worker_consumes_twitch_events_and_publishes_twitch_out`: fake broker records subscriber subject `"twitch.events"`, durable `"twitch-worker"`; sender subject `"twitch.out"`.
- `test_sender_consumes_twitch_out`: subscriber durable `"twitch-sender"`, subject `"twitch.out"`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `uv run pytest tests/test_nats_wiring.py -v`
Expected: FAIL importing `requeue` NATS names / Rabbit settings.

- [ ] **Step 3: Implement wiring**

`retwitch/settings.py`: remove `RABBIT_URL`/`RABBIT_VHOST`/`RABBIT_EXCHANGE`; add `NATS_URL` with same fail-fast error style (`_NatsURLNotConfiguredError`); replace queue constants with new constants above. `retwitch_getter.py`: `NatsBroker(settings.NATS_URL)`; `NatsPublisher(broker=broker, subject=settings.TWITCH_EVENTS_SUBJECT)`. `retwitch_worker.py`: `NatsBroker`; `NatsSender(subject_name=settings.TWITCH_OUT_SUBJECT, broker=broker)`; `NatsConsumer(broker=broker, worker=retwitch_handler.on_message, stream=settings.TWITCH_EVENTS_STREAM, consumer=settings.TWITCH_EVENTS_CONSUMER, subject=settings.TWITCH_EVENTS_SUBJECT)`. `retwitch_sender.py`: `NatsBroker`; `NatsConsumer(... stream=settings.TWITCH_OUT_STREAM, consumer=settings.TWITCH_OUT_CONSUMER, subject=settings.TWITCH_OUT_SUBJECT)`. `twitch_mssg.py`: `NatsBroker`; `NatsSender(subject_name=settings.TWITCH_OUT_SUBJECT, broker=broker)`. `pyproject.toml`: `faststream[nats]>=0.7.4`; keep `requeue` git dep (now with NATS classes).

- [ ] **Step 4: Verify**

Run: `uv run pytest -v && uv run ruff check && uv run pyright`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add retwitch retwitch_getter.py retwitch_worker.py retwitch_sender.py twitch_mssg.py pyproject.toml uv.lock tests
git commit -m "feat: run Twitch getter, worker and sender on NATS JetStream"
```

---

### Task 10: Mac `local_events` client → `TWITCH_EVENTS/local-client`

**Files (Mac `/Users/loki/projects/bot/local_events`):**
- Modify: `pyproject.toml`, `local_events.py` (or add `local_events_nats.py` entrypoint), `gunlinuxbot/settings.py`
- Test: add `test/test_local_nats.py`

**Interfaces:**
- Consumes: env `NATS_URL`; subject `twitch.events`, stream `TWITCH_EVENTS`, durable `local-client`
- Produces: entrypoint `python local_events.py` connects to NATS, on each `FQueueMessage` maps `data` to `RetwitchEvent`/`AlertEvent` and runs the existing `CommandConfig.find` + `CommandProcessor.execute` path; ack on handled/ignored, nak on handler error

- [ ] **Step 1: Write failing test `test/test_local_nats.py`**

- `test_on_message_twitch_event_runs_matching_command`: monkeypatch `CommandProcessor.execute` with AsyncMock; feed an `FQueueMessage` payload whose `data.message` matches a `pay_commands` entry (e.g. `!pay ...` from `local_events/commands.py.example` or a minimal injected `CommandConfig`); assert `execute` awaited once and `msg.ack` awaited.
- `test_chat_message_is_ignored_and_acked`: `event_type == "channel.chat.message"` → `execute` not called, `msg.ack()` awaited.
- `test_handler_error_nacks`: `execute` raises → `msg.nack()` awaited.

- [ ] **Step 2: Run test to verify it fails**

Run: `cd /Users/loki/projects/bot/local_events && uv run pytest test/test_local_nats.py -v`
Expected: FAIL import/entrypoint missing.

- [ ] **Step 3: Implement**

`pyproject.toml`: add `faststream[nats]>=0.7.4`. `gunlinuxbot/settings.py`: add `nats_url = os.environ.get('NATS_URL', '')`; keep existing command paths. Replace `local_events.py` `main()` Redis queue loop with `NatsBroker(settings.nats_url)` subscriber on `twitch.events`, stream `JStream("TWITCH_EVENTS", subjects=["twitch.events"], max_bytes=134_217_728, max_age=24*3600, duplicate_window=120)`, durable `"local-client"`, `pull_sub=True`, `ack_policy=AckPolicy.MANUAL`; decode incoming payload into `FQueueMessage` (from `requeue.fstream.models`) and adapt `data` to the existing `RetwitchEvent`/`AlertEvent` handling (`QueueConsumer.on_message` logic); use `msg.ack()`/`msg.nack()`. Point `.env` on the Mac to `NATS_URL=nats://app:<password>@gunlinux.ru:4222`.

- [ ] **Step 4: Verify**

Run: `uv run pytest -v && uv run ruff check`
Expected: PASS. Stop old PID 994 only when Phase 3 deploy window begins (see Task 13).

- [ ] **Step 5: Commit**

```bash
git add local_events.py gunlinuxbot pyproject.toml uv.lock test
git commit -m "feat: consume local Twitch events from NATS JetStream"
```

---

### Task 11: Deploy Phase 0 + 1 (NATS + chat trio)

**Files:**
- Server env on gunlinux.ru: `/home/loki/projects/twitch_consumer/.env`, `/home/loki/projects/stream_stats_consumer/.env`
- Server env on time.gunlinux.ru: `/home/loki/youtube_consumer/.env`
- Docs: `/Users/loki/plain/services/ASYNC_SERVICES.md`

**Interfaces:**
- Consumes: Tasks 1, 3, 4, 5 images pushed by GitHub Actions

- [ ] **Step 1: Update chat env files**

Replace AMQP vars with `NATS_URL=nats://app:<password>@gunlinux.ru:4222` in all three `.env` files (keep `stream_stats_host`, token, Sentry, Twitch/YouTube creds). No Rabbit vars remain in these files.

- [ ] **Step 2: Deploy producers first**

Deploy `twitch_consumer` and `youtube_consumer` new images/units; verify with `nats stream info CHAT_MESSAGES` that messages are arriving (`messages` counter increases) while `stream_stats_consumer` is still on Rabbit.

- [ ] **Step 3: Deploy consumer**

Deploy `stream_stats_consumer` new image; watch `nats consumer info CHAT_MESSAGES stream_stats_consumer` (`num_ack_pending` drops toward 0) and check `stream_stats` DB/logs for new rows; check Rabbit `messages` queue stops growing.

- [ ] **Step 4: Verify no Rabbit chat traffic**

On gunlinux.ru: `docker exec rabbit rabbitmqctl list_queues -p prod name messages consumers` shows `messages` no new deliveries; service logs show only NATS.

- [ ] **Step 5: Commit doc update**

Update `ASYNC_SERVICES.md` chat rows to NATS and commit.

---

### Task 12: Deploy Phase 2 (donations + `twitch.out` producers)

**Files:**
- Server env on n01: `/home/loki/www/donation_alerts/.env`
- Server env on gunlinux.ru: `/home/loki/projects/bot/beerstat/.env`, `/home/loki/projects/bot/bot_redonats/.env`

**Interfaces:**
- Consumes: Tasks 6, 7, 8 images

- [ ] **Step 1: Update env files**

Replace `RABBIT_MQ_DSN` / `RABBIT_URL` / `RABBIT_ALERTS` / `RABBIT_VHOST` / `BEER_STAT` / `BEER_DLQ` with `NATS_URL=nats://app:<password>@gunlinux.ru:4222` (keep `BEER_URL`, `TWITCH_ADMIN`, tokens, Sentry). On n01 Docker uses `--network host`, so gunlinux.ru:4222 must be reachable.

- [ ] **Step 2: Switch `donation_alerts` producer**

Deploy new `donation-alerts` image (brief restart window accepted). Confirm `nats stream info DONATIONS` message count grows on the next alert or via `nats pub donations.events '{}'` test? Use a real test donation or publish a sample payload; do not leave bogus test data in production consumers — prefer verifying with a valid payload from `payload.json` only in a staging/controlled moment.

- [ ] **Step 3: Switch consumers**

Deploy new `beerstat` and `bot_redonats` containers. Verify `nats consumer info DONATIONS beerstat` and `DONATIONS donats-worker` both ack; beerstat API receives a donation (`/donate` logs); `nats stream info TWITCH_OUT` shows buffered announcements from `beerstat`/`donats-worker` (sender still on Rabbit consumes `twitch-worker` announcements).

- [ ] **Step 4: Verify Rabbit donations idle**

`rabbitmqctl list_queues -p prod` shows `donations` / `donations_alerts` not growing.

---

### Task 13: Deploy Phase 3 (Twitch bot + local client)

**Files:**
- Server env gunlinux.ru: `/home/loki/projects/bot/bot_twitch/.env`
- Mac env: `/Users/loki/projects/bot/local_events/.env` (or environment of the launch command)
- New systemd/launch for Mac client if it is not managed by launchd

**Interfaces:**
- Consumes: Tasks 2, 9, 10 images/builds

- [ ] **Step 1: Update env files**

Replace `RABBIT_URL`/`RABBIT_VHOST` in bot_twitch `.env` with `NATS_URL=nats://app:<password>@gunlinux.ru:4222`. Set the Mac client `NATS_URL` likewise.

- [ ] **Step 2: Deploy bot_twitch**

Deploy new `bot_twitch` image (all three units `bot@twitch_getter`, `bot@twitch_worker`, `bot@twitch_sender`). Verify:
- getter publish → `nats stream info TWITCH_EVENTS` increments;
- worker consumes `TWITCH_EVENTS/twitch-worker` and publishes `TWITCH_OUT`;
- drain Rabbit `twitch_out` (`rabbitmqctl list_queues -p prod name messages`) before sender flips, then switch sender; `nats consumer info TWITCH_OUT twitch-sender` pending drains;
- send a chat command (e.g. `!auf` from admin) and confirm Twitch chat reply.

- [ ] **Step 3: Switch Mac `local_events`**

Stop old PID 994 (`kill 994`) and start the new NATS client (`local_events.py`). Verify `nats consumer info TWITCH_EVENTS local-client` acks and a matching event triggers a local command.

- [ ] **Step 4: Verify Rabbit queues empty**

Run `docker exec rabbit rabbitmqctl list_queues -p prod name messages consumers`: all queues have 0 messages and only possibly stale connections during rollout; after all restarts, `rabbitmqctl list_connections -p prod` has no app connections.

---

### Task 14: Deploy Phase 4 (decommission RabbitMQ and docs)

**Files:**
- Server: remove `rabbit` container and `rabbitdata` volume; remove UFW 5674 rule; clean Rabbit vars from all `.env` files (`/home/loki/projects/**/.env`, `/home/loki/www/**/.env`)
- Docs: `ASYNC_SERVICES.md`, `SERVICES.md`, design/plan status

**Interfaces:**
- Consumes: Tasks 1, 11, 12, 13 successful

- [ ] **Step 1: Confirm no live Rabbit clients**

On gunlinux.ru: `docker exec rabbit rabbitmqctl list_connections` and `list_queues -p prod` show no app connections and zero pending messages. Grep deployed `.env` files for `amqp://`, `RABBIT_`, `amqp_dsn` and fix any leftovers.

- [ ] **Step 2: Remove RabbitMQ**

```bash
docker stop rabbit && docker rm rabbit
docker volume rm rabbitdata
ufw delete allow 5674/tcp   # remove the matching rule(s)
docker rmi rabbitmq:4.3.5-management
```

- [ ] **Step 3: Restart all migrated services and verify health**

Restart `twitch_consumer`, `stream_stats_consumer`, `stream_stats`, `beerstat`, `bot@donats_worker`, `bot@twitch_getter`, `bot@twitch_worker`, `bot@twitch_sender`; on n01 restart `donation-alerts`; on time restart `youtube_consumer`; on Mac ensure local client is running. Check `systemctl --failed`, container `Up` status, Sentry, and `nats stream ls` / `nats consumer ls` pending counts stable.

- [ ] **Step 4: Update docs and commit**

Rewrite `ASYNC_SERVICES.md` (NATS topology, streams/consumers/producers, Mac client), update `SERVICES.md` infra note (replace rabbit container with nats container, remove RabbitMQ from descriptions), commit:

```bash
git add services/ASYNC_SERVICES.md services/SERVICES.md services/docs
git commit -m "docs: update async services map for NATS JetStream"
```
