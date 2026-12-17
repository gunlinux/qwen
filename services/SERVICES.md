# gunlinux.ru — deployed services

Last checked: 2026-12-17 (SSH `loki@gunlinux.ru:187`, `n01.gunlinux.ru:22`, `time.gunlinux.ru:22`).

`gunlinux.ru`, `n01.gunlinux.ru`, and `time.gunlinux.ru` are separate hosts — each has its own table below.

## GitHub-deployed projects WITHOUT Sentry

None. As of 2026-12-16 all GitHub-deployed services on gunlinux.ru have a `bugs.gunlinux.ru` DSN configured
and working (including `bot_redonats`, rebuilt with `sentry-sdk==3.1.0`).

## All deployed services

| Service | URL / port | Source | Deploy | Sentry (`bugs.gunlinux.ru`) |
|---|---|---|---|---|
| gunlinux.ru (site + blog) | `gunlinux.ru`, backend :5000 | GitHub `gunlinux/gunlinux.ru` | GitHub Actions → Docker `gunlinuxloki/gunlinux.ru:61ba097`, `gunlinux-ru.service` | DSN `/1` |
| beerstat (consumer) | — | GitHub `gunlinux/beerstat` | GitHub Actions → Docker `gunlinuxloki/beerstat:9a222c9`, `beerstat.service` | DSN `/2` |
| chores (family) | `family.gunlinux.ru` :9080 | GitHub `gunlinux/chores` | GitHub Actions → Docker Compose (`chores-backend-1`, `chores-frontend-1`, `chores-db-1`) | DSN `/3` |
| clock_trainer | `clock.gunlinux.ru`, `numbers.gunlinux.ru`, API :6021 | GitHub `gunlinux/clock_trainer` | GitHub Actions → Docker `gunlinuxloki/clock_trainer_api:5a62cb0`, `clock-trainer-api.service` + static checkout | DSN `/4` (backend `.env` + frontend `sentry-init.js`) |
| twitch_consumer | `twitch.gunlinux.ru` :17563 | GitHub `gunlinux/twitch_consumer` | GitHub Actions → Docker `gunlinuxloki/twitch_consumer:1b37879`, `twitch_consumer.service` | DSN `/5` |
| bugs (error tracker) | `bugs.gunlinux.ru` :9000 | GitHub `edde746/bugs` | Docker `ghcr.io/edde746/bugs:latest` | is the Sentry-compatible tracker itself |
| beerstat_api | `bs.gunlinux.ru` :6016 | GitHub `gunlinux/beerstat_api` | GitHub Actions → Docker `gunlinuxloki/beerstat_api:ccedf53`, `bs.gunlinux.ru.service` | DSN `/7` (`.env`) |
| stream_stats | `stats.gunlinux.ru` :8001 | GitHub `gunlinux/stream_stats` | GitHub Actions → Docker `gunlinuxloki/stream_stats:7ee533b`, `stream_stats.service` | DSN `/8` (`.env`) |
| stream_stats_consumer | — | GitHub `gunlinux/stream_stats_consumer` | GitHub Actions → Docker `gunlinuxloki/stream_stats_consumer:f2bd54a`, `stream_stats_consumer.service` | DSN `/9` (`.env`) |
| dummy_callback | `gunlinux.ru/callback` :6019 | GitHub `gunlinux/dummy_callback` | GitHub Actions → Docker `gunlinuxloki/dummy_callback:2cdfbb0`, `dummy_callback.service` | DSN `/10` (`.env`) |
| bot_redonats | — | GitHub `gunlinux/bot_redonats` | GitHub Actions → Docker `gunlinuxloki/bot_redonats:3003cca`, `bot@donats_worker.service` | DSN `/11` (`.env`, `sentry-sdk==3.1.0`) |
| bot_twitch (retwitch) | — | GitHub `gunlinux/bot_twitch` | GitHub Actions → Docker Hub `gunlinuxloki/bot_twitch:c001c5a`, `bot@twitch_*` container units (getter/sender/worker) | DSN `/12` (`.env`, init in `retwitch/utils.py`) |
| photo.gunlinux.ru | `photo.gunlinux.ru` :7000 | `/home/leha/leha/photo-competition` (non-git) | systemd `photo.gunlinux.ru.service` (auto-restart) | none |
| ts.gunlinux.ru | `ts.gunlinux.ru` :5003 | Bitbucket `gunlinux/tsender` | systemd `ts.gunlinux.ru.service` (failed) | n/a |
| gate | `gate.gunlinux.ru`, `gatedev.gunlinux.ru` | Bitbucket `gunlinux/gate` | legacy (not in systemd list) | n/a |
| www/beerstat | — | GitHub `Cher-Cash/beerstat` | legacy static dir (unused) | n/a |

## n01.gunlinux.ru

GitHub-deployed projects without Sentry: **none** (only GitHub project on this host has Sentry).

| Service | URL / port | Source | Deploy | Sentry (`bugs.gunlinux.ru`) |
|---|---|---|---|---|
| donation_alerts | — (listener, `--network host`) | GitHub `gunlinux/donation_alerts` (`https://github.com/gunlinux/donation_alerts.git`) | GitHub Actions → Docker `gunlinuxloki/donation-alerts:596981c`, `donation-alerts.service`; checkout at `/home/loki/www/donation_alerts` bind-mounted at `/data` | DSN `/6` |

## time.gunlinux.ru (kvn)

GitHub-deployed projects without Sentry: **none** (`youtube_consumer` got Sentry DSN `/13` on 2026-12-16).

| Service | URL / port | Source | Deploy | Sentry (`bugs.gunlinux.ru`) |
|---|---|---|---|---|
| youtube_consumer | — (publishes to NATS JetStream on gunlinux.ru:4222) | GitHub `gunlinux/youtube_consumer` | GitHub Actions → Docker `gunlinuxloki/youtube_consumer:ea90a68`, `youtube_consumer.service`, env `/home/loki/youtube_consumer/.env` | DSN `/13` (`.env`, init in `src/__main__.py`) |
| zabbix-agent | — | system package | systemd | n/a |

## Infrastructure containers

- `nats` (nats:2.11-alpine, :4222 JetStream, 127.0.0.1:8222 monitoring; volume `natsdata`)
- `valkey` (valkey/valkey:8.1.9, 127.0.0.1:6380)
- `db` (postgres:18.4, 127.0.0.1:5433) — used by chores
- system `postgresql@16-main`, `redis-server` (127.0.0.1:6379/6380)

## Notes

- Async messaging runs on NATS JetStream (`CHAT_MESSAGES`, `DONATIONS`, `TWITCH_EVENTS`, `TWITCH_OUT`); RabbitMQ was decommissioned 2026-12-17. See `ASYNC_SERVICES.md` for the producer/consumer map and `services/nats/` for provisioning.
- Sentry endpoint is the self-hosted `bugs.gunlinux.ru` (see `USAGE.md` for DSN/API details and IP allowlist).
- `beerstat_api` (7), `stream_stats` (8), `stream_stats_consumer` (9), `dummy_callback` (10), `bot_redonats` (11), `bot_twitch` (12), `youtube_consumer` (13) got Sentry on 2026-12-16; DSNs are in systemd drop-ins (`bs.gunlinux.ru`, `dummy_callback`) or `.env` (the rest). `bot_twitch` init added to `retwitch/utils.py`; `youtube_consumer` init added to `src/__main__.py`; `bot_redonats` upgraded to `sentry-sdk==3.1.0` and redeployed (`4c80d57`), ingest verified.
- `donation_alerts` is deployed only on n01 (Sentry DSN `/6`); the old checkout on gunlinux.ru was removed 2026-12-16.
- `bot_twitch` switched to Docker on 2026-12-16 (`8f4eb33`): one image `gunlinuxloki/bot_twitch:<sha>` runs as three `bot@twitch_{getter,sender,worker}` container units; token state moved to `/home/loki/projects/bot/bot_twitch/data` (mounted `/data`), `commands/` mounted read-only, logs go to journald (`FILE_LOG=`).
- All active GitHub app services now have CI + deploy workflows pushing Docker images to Docker Hub and deploying over SSH (`beerstat_api`, `stream_stats`, `stream_stats_consumer`, `dummy_callback`, `clock_trainer` added 2026-12-16). GitHub repo secrets used: `DEPLOY_HOST`, `DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN`, `PRIVATE_KEY_SSH`; Docker Hub login configured on gunlinux.ru and time.gunlinux.ru.
- `twitch_tester` (GitHub) and `currency_helper` (GitHub) are not deployed services.
- Not deployed via GitHub: `photo.gunlinux.ru` (non-git), `gate*` and `ts.gunlinux.ru` (Bitbucket).
