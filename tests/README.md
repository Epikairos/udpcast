Rate-limit tests for udpcast

Prereqs:
- Build udpcast in the repo root with ./configure && make
- Ensure socat and pv are installed

Run:
  ./tests/udpcast-rate-tests.sh

Optional env vars:
  DATA_SIZE_MB (default: auto-sized to exceed the FIFO buffer)
  DATA_SIZE_CAP_MB (default 32, cap for auto-sized DATA_SIZE_MB)
  SEND_RATE (default 40m, bits/sec)
  LOW_RECV_RATE (default 200k, bytes/sec for pv)
  HIGH_RECV_RATE (default 10m, bytes/sec for pv)
  BASE_PORT (default 9000, must be even)
  START_TIMEOUT (default 5 seconds)
  RECEIVE_TIMEOUT (default 15 seconds)
  BLOCK_SIZE (default 512)
  FIFO_SLICES (default 4, used to size the FIFO buffer estimate)
  FEC_ARGS (default builtin "--fec 8x8/128", jerasure "--fec 4x8/16")
  FEC_BACKEND (default "builtin")
  RECV_FEC_ARGS (default FEC_ARGS)
  KEEP_TMP (default 0)

Notes:
- Receiver runs with --passive and UDPC_NO_DISCONNECT=1 for a no-return-channel setup.
- UDPC_ACCEPT_ANY_PORT=1 is used in the proxy tests to ignore source port checks.
- DATA_SIZE_MB defaults to a value derived from MAX_SLICE_SIZE in udpcast.h and
  is capped by DATA_SIZE_CAP_MB to keep runtimes predictable with large slice
  limits. Override DATA_SIZE_MB to force larger transfers.
- Use FEC_BACKEND=jerasure with the embedded libudpcasterasurecode build.
- Jerasure backend requires FEC_ARGS with stripesize + redundancy <= 2^w
  (w defaults to 8, so k+m <= 255). Scripts default to --fec 4x8/16.
- The udpcast binaries embed libudpcasterasurecode + jerasure sources and only
  link dynamically to libgf-complete, so LD_LIBRARY_PATH is not required.

Impairment tool

tests/udpcast-impair reads stdin and writes stdout while injecting delays and
single-byte corruption.

New options:
- --drop-after-ms / --drop-duration-ms to drop all data for a time window.

FEC corruption tests for udpcast

Prereqs:
- Build udpcast in the repo root with ./configure && make

Run:
  ./tests/udpcast-fec-corruption-tests.sh

Optional env vars:
  DATA_SIZE_MB (default 16)
  SEND_RATE (default 20m, bits/sec)
  BLOCK_SIZE (default 512)
  FEC_ARGS (default builtin "--fec 8x16/128", jerasure "--fec 4x8/16")
  FEC_BACKEND (default "builtin")
  RECV_FEC_ARGS (default FEC_ARGS)
  MCAST_DATA_ADDR (default 127.0.0.1)
  PROXY_PORT (default 10000, must be even)
  RECV_PORT (default 11000, must be even)
  START_TIMEOUT (default 5 seconds)
  RECEIVE_TIMEOUT (default 20 seconds)
  CORRUPT_MASK (default 0x80)
  CORRUPT_OFFSET (default 0)
  SKIP_BYTES (default 4096)
  LOW_CORRUPT_EVERY (default packet_size*509)
  HIGH_CORRUPT_EVERY (default packet_size*4)
  KEEP_TMP (default 0)

Notes:
- Receiver runs with --passive and UDPC_NO_DISCONNECT=1 for a no-return-channel setup.
- UDPC_ACCEPT_ANY_PORT=1 is used in the proxy tests to ignore source port checks.
- The proxy uses udpcast-impair to flip a byte in some packets, which simulates
  packet loss that FEC can recover from up to its redundancy.
- Use FEC_BACKEND=jerasure with the embedded libudpcasterasurecode build.
- Jerasure backend requires FEC_ARGS with stripesize + redundancy <= 2^w
  (w defaults to 8, so k+m <= 255). Scripts default to --fec 4x8/16.
- The udpcast binaries embed libudpcasterasurecode + jerasure sources and only
  link dynamically to libgf-complete, so LD_LIBRARY_PATH is not required.

FEC backend showcase (jerasure vs builtin defaults)

This script demonstrates a corruption rate where the builtin default FEC
settings lose data while a higher-redundancy jerasure configuration succeeds.
The builtin path can also be tuned to match by shrinking stripesize and
raising redundancy; the goal here is to show off the jerasure backend with
aggressive settings.

Run:
  ./tests/udpcast-fec-backend-showcase.sh

Optional env vars:
  DATA_SIZE_MB (default 8)
  SEND_RATE (default 20m, bits/sec)
  BLOCK_SIZE (default 512)
  PROXY_PORT_BASE (default 12000)
  RECV_PORT_BASE (default 13000)
  START_TIMEOUT (default 5 seconds)
  RECEIVE_TIMEOUT (default 20 seconds)
  CORRUPT_EVERY (default 1536 bytes)
  CORRUPT_MASK (default 0x80)
  CORRUPT_OFFSET (default 0)
  SKIP_BYTES (default 4096)
  BUILTIN_FEC_ARGS (default "--fec 8x16/128")
  JERASURE_FEC_ARGS (default "--fec 8x28/4")
  KEEP_TMP (default 0)

Notes:
- Requires the embedded libudpcasterasurecode + jerasure build.
- The udpcast binaries embed libudpcasterasurecode + jerasure sources and only
  link dynamically to libgf-complete, so LD_LIBRARY_PATH is not required.

Expanded fragments test (k + m > 32)

This test exercises jerasure with k + m beyond the historical 32 fragment cap
and validates both a pass and a failure corruption scenario.

Run:
  ./tests/udpcast-fec-expanded-fragments.sh

Optional env vars:
  DATA_SIZE_MB (default 12)
  SEND_RATE (default 20m, bits/sec)
  BLOCK_SIZE (default 512)
  FEC_ARGS (default "--fec 4x28/40")
  FEC_BACKEND (default "jerasure")
  MCAST_DATA_ADDR (default 127.0.0.1)
  PROXY_PORT_BASE (default 14000)
  RECV_PORT_BASE (default 15000)
  START_TIMEOUT (default 5 seconds)
  RECEIVE_TIMEOUT (default 20 seconds)
  CORRUPT_MASK (default 0x80)
  CORRUPT_OFFSET (default 0)
  SKIP_BYTES (default 4096)
  CORRUPT_EVERY_PASS (default packet_size*5)
  CORRUPT_EVERY_FAIL (default packet_size*2)
  KEEP_TMP (default 0)

Burst drop test (100 MB/s with a 150ms blackout)

This test sends ~100 MB/s, drops all packets for 150ms after a delay, and
verifies FEC keeps the output intact. It also includes a fail case with
lower redundancy to show the threshold.

Run:
  ./tests/udpcast-fec-burst-drop.sh

Optional env vars:
  DATA_SIZE_MB (default 96)
  SEND_RATE (default 800m, bits/sec = 100 MB/s)
  BLOCK_SIZE (default 1024)
  FEC_ARGS_PASS (default "--fec 128x124/128")
  FEC_ARGS_FAIL (default "--fec 128x64/128")
  FEC_BACKEND (default "jerasure")
  MCAST_DATA_ADDR (default 127.0.0.1)
  PROXY_PORT (default 16000)
  RECV_PORT (default 17000)
  START_TIMEOUT (default 5 seconds)
  RECEIVE_TIMEOUT (default 45 seconds)
  DROP_AFTER_MS (default 2000)
  DROP_DURATION_MS (default 150)
  DROP_DURATION_FAIL_MS (default 300)
  KEEP_TMP (default 0)

Burst drop sweep (map recovery envelope)

This sweep varies redundancy and drop duration to map success/failure.

Run:
  ./tests/udpcast-fec-burst-drop-sweep.sh

Optional env vars:
  DATA_SIZE_MB (default 256)
  SEND_RATE (default 800m, bits/sec = 100 MB/s)
  BLOCK_SIZE (default 1024)
  STRIPES (default 128)
  STRIPESIZE (default 128)
  REDUNDANCIES (default "80,100,120")
  DROP_DURATIONS_MS (default "100,150")
  DROP_AFTER_MS (default 800)
  FEC_BACKEND (default "jerasure")
  BASE_PORT (default 18000)
  START_TIMEOUT (default 5 seconds)
  RECEIVE_TIMEOUT (default 10 seconds)
  KEEP_TMP (default 0)
