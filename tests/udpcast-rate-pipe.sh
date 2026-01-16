#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <rate>" >&2
  exit 1
fi

rate="$1"

socat -u STDIN STDOUT | pv -q -L "$rate"
