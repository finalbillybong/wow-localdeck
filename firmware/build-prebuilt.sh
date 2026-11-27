#!/usr/bin/env bash
# Rebuild firmware/prebuilt/localdeck-firmware.bin (one image, flashed at 0x0 by install.sh).
# Needs PlatformIO (pio) on PATH or PIO=/path/to/pio.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
PIO="${PIO:-pio}"
"$PIO" run -e localdeck
B=.pio/build/localdeck
PKG="${PLATFORMIO_CORE_DIR:-$HOME/.platformio}/packages"
"$PKG/tool-esptool/esptool" --chip esp32c3 merge-bin -o prebuilt/localdeck-firmware.bin \
    --flash-mode keep --flash-freq keep --flash-size 4MB \
    0x0 "$B/bootloader.bin" 0x8000 "$B/partitions.bin" \
    0xe000 "$PKG/framework-arduinoespressif32/tools/partitions/boot_app0.bin" 0x10000 "$B/firmware.bin"
sed -n 's/^#define FW_VERSION "\(.*\)"/\1/p' src/main.cpp > prebuilt/VERSION
(cd prebuilt && sha256sum localdeck-firmware.bin > localdeck-firmware.bin.sha256)
echo "Built prebuilt/localdeck-firmware.bin, version $(cat prebuilt/VERSION)"
