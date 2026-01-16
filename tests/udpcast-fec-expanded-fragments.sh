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

DATA_SIZE_MB="${DATA_SIZE_MB:-12}"
SEND_RATE="${SEND_RATE:-20m}"
BLOCK_SIZE="${BLOCK_SIZE:-512}"
MCAST_DATA_ADDR="${MCAST_DATA_ADDR:-127.0.0.1}"
PROXY_PORT_BASE="${PROXY_PORT_BASE:-14000}"
RECV_PORT_BASE="${RECV_PORT_BASE:-15000}"
RECEIVE_TIMEOUT="${RECEIVE_TIMEOUT:-20}"
START_TIMEOUT="${START_TIMEOUT:-5}"
CORRUPT_MASK="${CORRUPT_MASK:-0x80}"
CORRUPT_OFFSET="${CORRUPT_OFFSET:-0}"
SKIP_BYTES="${SKIP_BYTES:-4096}"
KEEP_TMP="${KEEP_TMP:-0}"

FEC_BACKEND="${FEC_BACKEND:-jerasure}"
FEC_ARGS="${FEC_ARGS:---fec 4x28/40}"

PACKET_SIZE=$((BLOCK_SIZE + 16))
CORRUPT_EVERY_PASS="${CORRUPT_EVERY_PASS:-$((PACKET_SIZE * 5))}"
CORRUPT_EVERY_FAIL="${CORRUPT_EVERY_FAIL:-$((PACKET_SIZE * 2))}"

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
  local proxy_port="$1"
  local recv_port="$2"
  local corrupt_every="$3"
  local proxy_log="$4"

  "$IMPAIR_BIN" \
    --udp-listen "127.0.0.1:$proxy_port" \
    --udp-forward "127.0.0.1:$recv_port" \
    --udp-source "127.0.0.1:$((recv_port + 1))" \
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
  local proxy_port="$4"
  local recv_port="$5"
  local sender_log="$TMPDIR/${name}.sender.log"
  local receiver_log="$TMPDIR/${name}.receiver.log"
  local proxy_log="$TMPDIR/${name}.proxy.log"
  local output_file="$TMPDIR/${name}.out"

  UDPC_NO_DISCONNECT=1 UDPC_ACCEPT_ANY_PORT=1 "$RECEIVER_BIN" \
    --interface lo \
    --portbase "$recv_port" \
    --file "$output_file" \
    --nokbd \
    --passive \
    --start-timeout "$START_TIMEOUT" \
    --receive-timeout "$RECEIVE_TIMEOUT" \
    $FEC_ARGS \
    --fec-backend "$FEC_BACKEND" \
    >"$receiver_log" 2>&1 &
  rcv_pid=$!

  start_proxy "$proxy_port" "$recv_port" "$corrupt_every" "$proxy_log"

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
    $FEC_ARGS \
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

run_case "expanded_fragments_pass" "$CORRUPT_EVERY_PASS" "yes" \
  "$PROXY_PORT_BASE" "$RECV_PORT_BASE"
run_case "expanded_fragments_fail" "$CORRUPT_EVERY_FAIL" "no" \
  "$((PROXY_PORT_BASE + 2))" "$((RECV_PORT_BASE + 2))"

exit "$fail"
