#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SENDER_BIN="$ROOT_DIR/udp-sender"
RECEIVER_BIN="$ROOT_DIR/udp-receiver"
PIPE_HELPER="$ROOT_DIR/tests/udpcast-rate-pipe.sh"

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
if [[ ! -x "$PIPE_HELPER" ]]; then
  echo "Pipe helper not found; expected $PIPE_HELPER" >&2
  exit 1
fi

require_cmd socat
require_cmd pv
require_cmd sha256sum
require_cmd dd

BLOCK_SIZE="${BLOCK_SIZE:-512}"
FIFO_SLICES="${FIFO_SLICES:-4}"
DATA_SIZE_CAP_MB="${DATA_SIZE_CAP_MB:-32}"
if [[ -z "${DATA_SIZE_MB:-}" ]]; then
  max_slice_size="$(awk '/^#define MAX_SLICE_SIZE/ {print $3; exit}' "$ROOT_DIR/udpcast.h")"
  if [[ -z "$max_slice_size" ]]; then
    max_slice_size=1024
  fi
  fifo_bytes=$((BLOCK_SIZE * max_slice_size * FIFO_SLICES))
  DATA_SIZE_MB=$((fifo_bytes / 1024 / 1024 + 8))
  if (( DATA_SIZE_MB < 16 )); then
    DATA_SIZE_MB=16
  fi
  if (( DATA_SIZE_MB > DATA_SIZE_CAP_MB )); then
    DATA_SIZE_MB=$DATA_SIZE_CAP_MB
  fi
fi
SEND_RATE="${SEND_RATE:-40m}"
LOW_RECV_RATE="${LOW_RECV_RATE:-200k}"
HIGH_RECV_RATE="${HIGH_RECV_RATE:-10m}"
BASE_PORT="${BASE_PORT:-9000}"
RECEIVE_TIMEOUT="${RECEIVE_TIMEOUT:-15}"
START_TIMEOUT="${START_TIMEOUT:-5}"
KEEP_TMP="${KEEP_TMP:-0}"
FEC_BACKEND="${FEC_BACKEND:-builtin}"
if [[ -z "${FEC_ARGS:-}" ]]; then
  if [[ "$FEC_BACKEND" == "jerasure" ]]; then
    FEC_ARGS="--fec 4x8/16"
  else
    FEC_ARGS="--fec 8x8/128"
  fi
fi
RECV_FEC_ARGS="${RECV_FEC_ARGS:-$FEC_ARGS}"
FEC_BACKEND_ARGS="--fec-backend $FEC_BACKEND"

TMPDIR="$(mktemp -d)"
rcv_pid=""
fail=0

cleanup() {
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
  local recv_rate="$2"
  local expect_match="$3"
  local portbase="$4"

  local output_file="$TMPDIR/${name}.out"
  local sender_log="$TMPDIR/${name}.sender.log"
  local receiver_log="$TMPDIR/${name}.receiver.log"
  local pipe_cmd="$PIPE_HELPER ${recv_rate}"

  UDPC_NO_DISCONNECT=1 "$RECEIVER_BIN" \
    --interface lo \
    --portbase "$portbase" \
    --file "$output_file" \
    --pipe "$pipe_cmd" \
    --nokbd \
    --passive \
    --start-timeout "$START_TIMEOUT" \
    --receive-timeout "$RECEIVE_TIMEOUT" \
    $RECV_FEC_ARGS \
    $FEC_BACKEND_ARGS \
    >"$receiver_log" 2>&1 &
  rcv_pid=$!

  sleep 1

  set +e
  "$SENDER_BIN" \
    --interface lo \
    --portbase "$portbase" \
    --file "$INPUT_FILE" \
    --blocksize "$BLOCK_SIZE" \
    --max-bitrate "$SEND_RATE" \
    --async \
    $FEC_ARGS \
    $FEC_BACKEND_ARGS \
    --autostart 1 \
    --min-receivers 0 \
    --min-wait 1 \
    --max-wait 2 \
    >"$sender_log" 2>&1
  sender_rc=$?
  wait "$rcv_pid"
  receiver_rc=$?
  set -e
  rcv_pid=""

  output_hash=""
  if [[ -s "$output_file" ]]; then
    output_hash="$(sha256sum "$output_file" | awk '{print $1}')"
  fi

  if [[ "$expect_match" == "yes" ]]; then
    if [[ $sender_rc -ne 0 || $receiver_rc -ne 0 || "$output_hash" != "$INPUT_HASH" ]]; then
      echo "FAIL: $name (expected data match)"
      echo "  sender_rc=$sender_rc receiver_rc=$receiver_rc output_hash=$output_hash"
      echo "  logs: $sender_log $receiver_log"
      fail=1
    else
      echo "PASS: $name"
    fi
  else
    if [[ $receiver_rc -eq 0 && "$output_hash" == "$INPUT_HASH" ]]; then
      echo "FAIL: $name (expected loss but data matched)"
      echo "  sender_rc=$sender_rc receiver_rc=$receiver_rc output_hash=$output_hash"
      echo "  logs: $sender_log $receiver_log"
      fail=1
    else
      echo "PASS: $name (loss observed)"
    fi
  fi
}

run_case "recv_rate_below_send" "$LOW_RECV_RATE" "no" "$BASE_PORT"
run_case "recv_rate_above_send" "$HIGH_RECV_RATE" "yes" "$((BASE_PORT + 2))"

exit "$fail"
