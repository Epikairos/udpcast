#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SENDER_BIN="$ROOT_DIR/udp-sender"
RECEIVER_BIN="$ROOT_DIR/udp-receiver"
IMPAIR_BIN="$ROOT_DIR/tests/udpcast-impair"

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    exit 1
  fi
}

if [[ ! -x "$SENDER_BIN" || ! -x "$RECEIVER_BIN" ]]; then
  echo "udpcast binaries not found; run ./configure && make in $ROOT_DIR" >&2
  exit 1
fi
if [[ ! -x "$IMPAIR_BIN" ]]; then
  echo "impair tool not found; run make in $ROOT_DIR" >&2
  exit 1
fi

require_cmd sha256sum
require_cmd dd

DATA_SIZE_MB="${DATA_SIZE_MB:-96}"
SEND_RATE="${SEND_RATE:-800m}"
BLOCK_SIZE="${BLOCK_SIZE:-1024}"
MCAST_DATA_ADDR="${MCAST_DATA_ADDR:-127.0.0.1}"
BASE_PORT="${BASE_PORT:-18000}"
START_TIMEOUT="${START_TIMEOUT:-5}"
RECEIVE_TIMEOUT="${RECEIVE_TIMEOUT:-10}"
DROP_AFTER_MS="${DROP_AFTER_MS:-800}"
KEEP_TMP="${KEEP_TMP:-0}"

STRIPES="${STRIPES:-128}"
STRIPESIZE="${STRIPESIZE:-128}"
REDUNDANCIES="${REDUNDANCIES:-80,100,120}"
DROP_DURATIONS_MS="${DROP_DURATIONS_MS:-100,150}"
FEC_BACKEND="${FEC_BACKEND:-jerasure}"

PACKET_SIZE=$((BLOCK_SIZE + 16))

TMPDIR="$(mktemp -d)"
proxy_pid=""
rcv_pid=""
fail=0

cleanup() {
  if [[ -n "$proxy_pid" ]] && kill -0 "$proxy_pid" >/dev/null 2>&1; then
    kill "$proxy_pid" >/dev/null 2>&1 || true
    wait "$proxy_pid" >/dev/null 2>&1 || true
  fi
  if [[ -n "$rcv_pid" ]] && kill -0 "$rcv_pid" >/dev/null 2>&1; then
    kill "$rcv_pid" >/dev/null 2>&1 || true
    wait "$rcv_pid" >/dev/null 2>&1 || true
  fi
  if [[ "$KEEP_TMP" == "1" || "$fail" -ne 0 ]]; then
    echo "Preserving temp dir: $TMPDIR" >&2
  else
    rm -rf "$TMPDIR"
  fi
}
trap cleanup EXIT

INPUT_FILE="$TMPDIR/input.bin"
dd if=/dev/urandom of="$INPUT_FILE" bs=1M count="$DATA_SIZE_MB" status=none
INPUT_HASH="$(sha256sum "$INPUT_FILE" | awk '{print $1}')"

run_once() {
  local redundancy="$1"
  local drop_duration_ms="$2"
  local proxy_port="$3"
  local recv_port="$4"
  local name="r${redundancy}_d${drop_duration_ms}"
  local output_file="$TMPDIR/${name}.out"
  local sender_log="$TMPDIR/${name}.sender.log"
  local receiver_log="$TMPDIR/${name}.receiver.log"
  local proxy_log="$TMPDIR/${name}.proxy.log"
  local fec_args="--fec ${STRIPES}x${redundancy}/${STRIPESIZE}"

  UDPC_NO_DISCONNECT=1 UDPC_ACCEPT_ANY_PORT=1 "$RECEIVER_BIN" \
    --interface lo \
    --portbase "$recv_port" \
    --file "$output_file" \
    --nokbd \
    --passive \
    --start-timeout "$START_TIMEOUT" \
    --receive-timeout "$RECEIVE_TIMEOUT" \
    $fec_args \
    --fec-backend "$FEC_BACKEND" \
    >"$receiver_log" 2>&1 &
  rcv_pid=$!

  "$IMPAIR_BIN" \
    --udp-listen "127.0.0.1:$proxy_port" \
    --udp-forward "127.0.0.1:$recv_port" \
    --udp-source "127.0.0.1:$((recv_port + 1))" \
    --chunk-size "$PACKET_SIZE" \
    --drop-after-ms "$DROP_AFTER_MS" \
    --drop-duration-ms "$drop_duration_ms" \
    >"$proxy_log" 2>&1 &
  proxy_pid=$!

  sleep 1

  set +e
  "$SENDER_BIN" \
    --interface lo \
    --portbase "$proxy_port" \
    --file "$INPUT_FILE" \
    --blocksize "$BLOCK_SIZE" \
    --mcast-data-address "$MCAST_DATA_ADDR" \
    --max-bitrate "$SEND_RATE" \
    --async \
    $fec_args \
    --fec-backend "$FEC_BACKEND" \
    --autostart 1 \
    --min-receivers 0 \
    --min-wait 0 \
    --max-wait 1 \
    >"$sender_log" 2>&1
  sender_rc=$?
  wait "$rcv_pid"
  receiver_rc=$?
  set -e
  rcv_pid=""

  if [[ -n "$proxy_pid" ]] && kill -0 "$proxy_pid" >/dev/null 2>&1; then
    kill "$proxy_pid" >/dev/null 2>&1 || true
    wait "$proxy_pid" >/dev/null 2>&1 || true
  fi
  proxy_pid=""

  output_hash=""
  if [[ -s "$output_file" ]]; then
    output_hash="$(sha256sum "$output_file" | awk '{print $1}')"
  fi

  if [[ $sender_rc -eq 0 && $receiver_rc -eq 0 && "$output_hash" == "$INPUT_HASH" ]]; then
    echo "PASS"
    return 0
  fi
  echo "FAIL"
  return 1
}

echo "burst_drop_sweep: data=${DATA_SIZE_MB}MB rate=${SEND_RATE} block=${BLOCK_SIZE}B drop_after=${DROP_AFTER_MS}ms"
echo "stripes=${STRIPES} stripesize=${STRIPESIZE} backend=${FEC_BACKEND}"

IFS=',' read -r -a redundancy_list <<< "$REDUNDANCIES"
IFS=',' read -r -a drop_list <<< "$DROP_DURATIONS_MS"

header="redundancy"
for d in "${drop_list[@]}"; do
  header+=",drop_${d}ms"
done
echo "$header"

port_offset=0
for r in "${redundancy_list[@]}"; do
  line="$r"
  for d in "${drop_list[@]}"; do
    proxy_port=$((BASE_PORT + port_offset))
    recv_port=$((BASE_PORT + port_offset + 1000))
    result="$(run_once "$r" "$d" "$proxy_port" "$recv_port" || true)"
    line+=",${result}"
    port_offset=$((port_offset + 2))
  done
  echo "$line"
done
