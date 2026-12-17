#!/usr/bin/env bash
# Provision NATS JetStream streams and durable pull consumers for gunlinux.ru.
# Usage: NATS_URL=nats://app:<pass>@gunlinux.ru:4222 ./provision.sh
set -euo pipefail

: "${NATS_URL:?set NATS_URL}"
IMAGE="${NATS_BOX_IMAGE:-natsio/nats-box:latest}"

nats() {
  docker run --rm --network host "$IMAGE" nats --server "$NATS_URL" "$@"
}

ensure_stream() {
  local name=$1; shift
  if nats stream info "$name" >/dev/null 2>&1; then
    echo "stream $name exists"
  else
    nats stream add "$name" "$@" --defaults
  fi
}

ensure_consumer() {
  local stream=$1 name=$2 subject=$3
  if nats consumer info "$stream" "$name" >/dev/null 2>&1; then
    echo "consumer $stream/$name exists"
  else
    nats consumer add "$stream" "$name" --pull --filter "$subject" \
      --ack explicit --deliver all --max-deliver 10 --replay instant --defaults
  fi
}

ensure_stream CHAT_MESSAGES \
  --subjects 'chat.messages.>' --retention limits --discard old \
  --max-bytes 1073741824 --max-age 168h --dupe-window 2m --storage file
ensure_stream DONATIONS \
  --subjects 'donations.events' --retention limits --discard old \
  --max-bytes 268435456 --max-age 168h --dupe-window 2m --storage file
ensure_stream TWITCH_EVENTS \
  --subjects 'twitch.events' --retention limits --discard old \
  --max-bytes 134217728 --max-age 24h --dupe-window 2m --storage file
ensure_stream TWITCH_OUT \
  --subjects 'twitch.out' --retention limits --discard old \
  --max-bytes 134217728 --max-age 24h --dupe-window 2m --storage file

ensure_consumer CHAT_MESSAGES stream_stats_consumer 'chat.messages.>'
ensure_consumer DONATIONS beerstat 'donations.events'
ensure_consumer DONATIONS donats-worker 'donations.events'
ensure_consumer TWITCH_EVENTS twitch-worker 'twitch.events'
ensure_consumer TWITCH_EVENTS local-client 'twitch.events'
ensure_consumer TWITCH_OUT twitch-sender 'twitch.out'

nats stream ls
