# Derived From

This directory contains a trimmed copy of the OpenStack liberasurecode
project with local modifications to embed Jerasure and build directly into
udpcast.

Sources:
- liberasurecode (OpenStack) upstream
- Jerasure (James S. Plank, et al.)

Local changes:
- Keep only the core API and jerasure backends used by udpcast.
- Remove dynamic loading in favor of direct jerasure calls.
- Raise EC_MAX_FRAGMENTS and relax fragment count checks for w-based limits.
- Use a built-in CRC32 implementation to avoid zlib.
- Build sources directly into the udpcast binary (no shared library).

See AUTHORS/COPYING in this tree and Jerasure's License.txt for licensing.
