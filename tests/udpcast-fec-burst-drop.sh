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

DATA_SIZE_MB="${DATA_SIZE_MB:-256}"
SEND_RATE="${SEND_RATE:-800m}"
BLOCK_SIZE="${BLOCK_SIZE:-1024}"
MCAST_DATA_ADDR="${MCAST_DATA_ADDR:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-16000}"
RECV_PORT="${RECV_PORT:-17000}"
RECEIVE_TIMEOUT="${RECEIVE_TIMEOUT:-45}"
START_TIMEOUT="${START_TIMEOUT:-5}"
DROP_AFTER_MS="${DROP_AFTER_MS:-2000}"
DROP_DURATION_MS="${DROP_DURATION_MS:-150}"
DROP_DURATION_FAIL_MS="${DROP_DURATION_FAIL_MS:-300}"
FEC_BACKEND="${FEC_BACKEND:-jerasure}"
FEC_ARGS_PASS="${FEC_ARGS_PASS:---fec 128x124/128}"
FEC_ARGS_FAIL="${FEC_ARGS_FAIL:---fec 128x64/128}"
KEEP_TMP="${KEEP_TMP:-0}"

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

run_case() {
  local name="$1"
  local fec_args="$2"
  local expect_match="$3"
  local proxy_port="$4"
  local recv_port="$5"
  local output_file="$TMPDIR/${name}.out"
  local sender_log="$TMPDIR/${name}.sender.log"
  local receiver_log="$TMPDIR/${name}.receiver.log"
  local proxy_log="$TMPDIR/${name}.proxy.log"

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
    --drop-duration-ms "$DROP_DURATION_MS" \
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

run_case "burst_drop_pass" "$FEC_ARGS_PASS" "yes" "$PROXY_PORT" "$RECV_PORT"
DROP_DURATION_MS="$DROP_DURATION_FAIL_MS" \
  run_case "burst_drop_fail" "$FEC_ARGS_FAIL" "no" "$((PROXY_PORT + 2))" "$((RECV_PORT + 2))"

exit "$fail"
