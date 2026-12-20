# Rust Rewrite Code Review Plan

Date: 2026-12-20. Scope: every deployed Rust service in `services/repos/`.

## Target inventory

| Repo | Crate | LOC | Visibility | Notes |
|---|---|---|---|---|
| stream_stats_consumer | root | 490 | PRIVATE | JetStream consumer, smallest — start here |
| telewebhook | root | 200 | PUBLIC | webhook receiver, security boundary |
| beerstat | root | 621 | PUBLIC | donations consumer |
| stream_stats | root | 1,210 | PUBLIC | axum + sqlx |
| clock_trainer | backend/ | 1,193 | PUBLIC | 1 giant main.rs, only 1 test file |
| youtube_consumer | root | 1,500 | PUBLIC | NATS producer |
| donation_alerts | root | 1,629 | PUBLIC | n01 only |
| twitch_consumer | root | 1,903 | PUBLIC | OAuth + EventSub WS + PG + NATS |
| beerstat_api | root | 2,292 | PUBLIC | axum + sqlx + minijinja |
| monitor | root | 3,015 | PRIVATE | newest, two binaries |
| bot_twitch | rust/ | 3,671 | PUBLIC | getter/worker/sender + PG |
| gunlinux.ru | rust/ | 10,257 | PUBLIC | site + blog |
| chores | backend-rs/ | 25,747 | PRIVATE | largest, cut over from FastAPI |

Non-Rust/other: `requeue` (no Rust crate), `dummy_callback` (still Python, 0 tests).

## Pass 1 — Automated checks (all repos)

For each repo, run in CI-equivalent mode and record output:
1. `cargo fmt --check`
2. `cargo clippy --all-targets -- -D warnings`
3. `cargo test`
4. `cargo audit` (or `cargo deny check advisories`) — dependency CVEs
5. `grep` for `unwrap()/expect()/panic!/todo!()` in request/message handlers (panic = dropped message / crashed service)
6. Secret-literal grep (DSNs, tokens, connection strings) on current tree

Gate: pass 1 result recorded per repo before any manual review; failing repo marked FAIL and triaged first.

### Pass 1 results (2026-12-20)

Tooling: rustc/cargo 1.100.0 on macOS. `cargo-audit`/`cargo-deny` not installed — dependency CVE check skipped.

| Repo | fmt | clippy | test | unwrap/expect/panic in src |
|---|---|---|---|---|
| beerstat | ok | ok | ok (16) | 7 |
| beerstat_api | ok | ok | ok (8) | 48 |
| bot_twitch | ok | ok | ok (79 across bins) | 0 |
| chores | ok | ok | ok (68 + suites) | 153 |
| clock_trainer | ok | ok | ok (1) | 19 |
| donation_alerts | ok | ok | ok (42) | 50 |
| gunlinux.ru | ok | ok* | ok* | 0 |
| monitor | ok | ok | ok (38) | 13 |
| stream_stats | ok | ok | ok (5) | 24 |
| stream_stats_consumer | ok | ok | ok (6) | 8 |
| telewebhook | ok | ok | ok (4) | 17 |
| twitch_consumer | ok | ok | ok (13) | 16 |
| youtube_consumer | ok | ok | ok (13) | 29 |

**gunlinux.ru (resolved 2026-12-20):**
- clippy: fixed unused variable `other` in `crates/application/tests/use_cases.rs`; also fixed `await_holding_lock` false-positives by scoping guards in `crates/web/tests/test_admin.rs` and `test_analytics.rs`.
- tests: run with Docker Desktop up + `make css-build` (generates gitignored `app/static/dist/css/bundle.css`); all suites pass.
- Secret-literal grep clean across all Rust src (only localhost defaults and the synthetic chores test JWT).

## Pass 2 — Security & boundary review (highest risk first)

Order: telewebhook → twitch_consumer → beerstat_api → gunlinux.ru → monitor → chores.

Per repo check:
- Auth: webhook project_id validation, OAuth token storage/refresh, admin endpoints, JWT verification.
- Input handling: SQL injection (sqlx query functions vs string building), path traversal, body-size limits.
- Secrets: logging of credentials (NATS_URL, DATABASE_URL, tokens), Sentry scrubbing, error responses leaking internals.
- Network: bind address (127.0.0.1 vs 0.0.0.0), TLS verification (`danger_accept_invalid_certs`), redirects.
- Message handling: JetStream ack/nak/term policy, duplicate delivery idempotency, poison-message handling.

## Pass 3 — Correctness & reliability review

Per repo check:
- NATS: reconnect/backpressure, consumer pending limits, ack-wait, duplicate window, graceful shutdown drain.
- DB: connection pool sizing, transaction boundaries, migration compatibility with deployed schema.
- Error handling: retries vs fail-fast, timeouts on every outbound call, no unbounded buffers/channels.
- Concurrency: lock-across-await, blocking calls on the tokio runtime (notably `std::process::Command`, sync fs in monitor/clock_trainer).
- Config: env parsing/validation (fail fast on missing required vars rather than silently connecting with default creds).

## Pass 4 — Test & ops review

- Test coverage of error paths, not just happy paths. Flag repos with <2 test files (clock_trainer, stream_stats_consumer, telewebhook, youtube_consumer).
- Health endpoints actually check dependencies (DB/NATS), no auth bypass.
- Graceful shutdown + systemd restart behaviour.
- Dockerfiles: non-root user, static musl, image size, build args not embedding secrets.

## Pass 5 — Report & fixes

- One findings file per repo: `REVIEW_<service>.md` with severity (critical/high/medium/low), file:line, repro/impact, suggested fix.
- Fix critical/high findings immediately in the same branch, re-run pass 1 checks; medium/low grouped by service.
- Track completion per repo in this checklist:
  - [ ] stream_stats_consumer
  - [ ] telewebhook
  - [ ] beerstat
  - [ ] stream_stats
  - [ ] clock_trainer
  - [ ] youtube_consumer
  - [ ] donation_alerts
  - [ ] twitch_consumer
  - [ ] beerstat_api
  - [ ] monitor
  - [ ] bot_twitch
  - [ ] gunlinux.ru
  - [ ] chores

## Secrets hygiene (prerequisite, outside service code)

- `/Users/loki/plain` is a PUBLIC repo (`gunlinux/qwen`) with no `.gitignore`. Untracked in worktree: `secrets/id_github`, `secrets/id_prod`, `secrets/n01.gunlinux.ru.docker.hub.token`, `keys/atlasian`, `services/auto_deploy_docker_token.md`. Never committed (verified), but `git add -A` would leak them. Add root `.gitignore` before any commit in that repo.
- Client Sentry DSNs are intentionally public in `clock_trainer/sentry-init.js` (PUBLIC repo) and `chores/frontend/src/main.tsx` (PRIVATE repo). Acceptable for a self-hosted Sentry; note ingest key spamming risk.
