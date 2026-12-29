#!/bin/bash
# Build native helpers for comicassistant: armv7_hardfp (Kobo), armv7_softfp (Kindle), x86_64 (simulator).
# Usage (WSL/Debian): bash build_native.sh
set -euo pipefail
REPO="$(cd "$(dirname "$0")" && pwd)"
cd "$REPO"
SRC="src/comicassist.c"
NEON="src/comicassist_neon.c"
mkdir -p lib/armv7_hardfp lib/armv7_softfp lib/x86_64

# armv7 hardfp (Kobo 186): base code vfpv3-d16 (no NEON assumptions); NEON kernel in
# a separate TU + runtime HWCAP_NEON check in comicassist.c.
arm-linux-gnueabihf-gcc -march=armv7-a -mtune=cortex-a9 -mfpu=vfpv3-d16 -mfloat-abi=hard \
    -O3 -fPIC -shared -std=c99 -Wall -DHAVE_NEON "$SRC" -o /tmp/comicassist_hf.o -c
arm-linux-gnueabihf-gcc -march=armv7-a -mtune=cortex-a9 -mfpu=neon -mfloat-abi=hard \
    -O3 -fPIC -std=c99 -Wall -c "$NEON" -o /tmp/comicassist_neon_hf.o
arm-linux-gnueabihf-gcc -shared /tmp/comicassist_hf.o /tmp/comicassist_neon_hf.o \
    -o lib/armv7_hardfp/libcomicassist.so
arm-linux-gnueabihf-strip --strip-unneeded lib/armv7_hardfp/libcomicassist.so

# armv7 softfp (Kindle)
arm-linux-gnueabi-gcc -march=armv7-a -mtune=cortex-a9 -mfpu=vfpv3-d16 -mfloat-abi=softfp \
    -O3 -fPIC -std=c99 -Wall -DHAVE_NEON -c "$SRC" -o /tmp/comicassist_sf.o
arm-linux-gnueabi-gcc -march=armv7-a -mtune=cortex-a9 -mfpu=neon -mfloat-abi=softfp \
    -O3 -fPIC -std=c99 -Wall -c "$NEON" -o /tmp/comicassist_neon_sf.o
arm-linux-gnueabi-gcc -shared /tmp/comicassist_sf.o /tmp/comicassist_neon_sf.o \
    -o lib/armv7_softfp/libcomicassist.so
arm-linux-gnueabi-strip --strip-unneeded lib/armv7_softfp/libcomicassist.so

# x86_64 (WSL simulator / tests)
gcc -O3 -fPIC -shared -std=c99 -Wall "$SRC" -o lib/x86_64/libcomicassist.so
strip --strip-unneeded lib/x86_64/libcomicassist.so
rm -f /tmp/comicassist_*.o

echo "=== build done ==="
ls -l lib/*/libcomicassist.so
readelf -A lib/armv7_hardfp/libcomicassist.so | grep -E "Tag_ABI_VFP_args|Tag_FP_arch|Tag_CPU_name" || true
