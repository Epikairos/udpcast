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

DATA_SIZE_MB="${DATA_SIZE_MB:-16}"
SEND_RATE="${SEND_RATE:-20m}"
BLOCK_SIZE="${BLOCK_SIZE:-512}"
FEC_BACKEND="${FEC_BACKEND:-builtin}"
if [[ -z "${FEC_ARGS:-}" ]]; then
  if [[ "$FEC_BACKEND" == "jerasure" ]]; then
    FEC_ARGS="--fec 4x8/16"
  else
    FEC_ARGS="--fec 8x16/128"
  fi
fi
RECV_FEC_ARGS="${RECV_FEC_ARGS:-$FEC_ARGS}"
FEC_BACKEND_ARGS="--fec-backend $FEC_BACKEND"
MCAST_DATA_ADDR="${MCAST_DATA_ADDR:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-10000}"
RECV_PORT="${RECV_PORT:-11000}"
RECEIVE_TIMEOUT="${RECEIVE_TIMEOUT:-20}"
START_TIMEOUT="${START_TIMEOUT:-5}"
CORRUPT_MASK="${CORRUPT_MASK:-0x80}"
CORRUPT_OFFSET="${CORRUPT_OFFSET:-0}"
SKIP_BYTES="${SKIP_BYTES:-4096}"
KEEP_TMP="${KEEP_TMP:-0}"

PACKET_SIZE=$((BLOCK_SIZE + 16))
LOW_CORRUPT_EVERY="${LOW_CORRUPT_EVERY:-$((PACKET_SIZE * 509))}"
HIGH_CORRUPT_EVERY="${HIGH_CORRUPT_EVERY:-$((PACKET_SIZE * 4))}"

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

start_proxy() {
  local corrupt_every="$1"
  local proxy_log="$2"

  "$IMPAIR_BIN" \
    --udp-listen "127.0.0.1:$PROXY_PORT" \
    --udp-forward "127.0.0.1:$RECV_PORT" \
    --udp-source "127.0.0.1:$((RECV_PORT + 1))" \
    --chunk-size "$PACKET_SIZE" \
    --skip-bytes "$SKIP_BYTES" \
    --xor-mask "$CORRUPT_MASK" \
    --corrupt-offset "$CORRUPT_OFFSET" \
    --corrupt-every-bytes "$corrupt_every" \
    >"$proxy_log" 2>&1 &
  proxy_pid=$!
}

run_case() {
  local name="$1"
  local corrupt_every="$2"
  local expect_match="$3"
  local sender_log="$TMPDIR/${name}.sender.log"
  local receiver_log="$TMPDIR/${name}.receiver.log"
  local proxy_log="$TMPDIR/${name}.proxy.log"
  local output_file="$TMPDIR/${name}.out"

  UDPC_NO_DISCONNECT=1 UDPC_ACCEPT_ANY_PORT=1 "$RECEIVER_BIN" \
    --interface lo \
    --portbase "$RECV_PORT" \
    --file "$output_file" \
    --nokbd \
    --passive \
    --start-timeout "$START_TIMEOUT" \
    --receive-timeout "$RECEIVE_TIMEOUT" \
    $RECV_FEC_ARGS \
    $FEC_BACKEND_ARGS \
    >"$receiver_log" 2>&1 &
  rcv_pid=$!

  start_proxy "$corrupt_every" "$proxy_log"

  sleep 1

  set +e
  "$SENDER_BIN" \
    --interface lo \
    --portbase "$PROXY_PORT" \
    --file "$INPUT_FILE" \
    --blocksize "$BLOCK_SIZE" \
    --mcast-data-address "$MCAST_DATA_ADDR" \
    --max-bitrate "$SEND_RATE" \
    --async \
    $FEC_ARGS \
    $FEC_BACKEND_ARGS \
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

  if [[ "$expect_match" == "yes" ]]; then
    if [[ $sender_rc -ne 0 || $receiver_rc -ne 0 || "$output_hash" != "$INPUT_HASH" ]]; then
      echo "FAIL: $name (expected data match)"
      echo "  sender_rc=$sender_rc receiver_rc=$receiver_rc output_hash=$output_hash"
      echo "  logs: $sender_log $receiver_log $proxy_log"
      fail=1
    else
      echo "PASS: $name"
    fi
  else
    if [[ $receiver_rc -eq 0 && "$output_hash" == "$INPUT_HASH" ]]; then
      echo "FAIL: $name (expected loss but data matched)"
      echo "  sender_rc=$sender_rc receiver_rc=$receiver_rc output_hash=$output_hash"
      echo "  logs: $sender_log $receiver_log $proxy_log"
      fail=1
    else
      echo "PASS: $name (loss observed)"
    fi
  fi
}

run_case "fec_corruption_low" "$LOW_CORRUPT_EVERY" "yes"
run_case "fec_corruption_high" "$HIGH_CORRUPT_EVERY" "no"

exit "$fail"
