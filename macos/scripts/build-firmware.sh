#!/bin/bash
# Builds the display firmware and merges it into a single image at macos/Resources/firmware.bin,
# which the app bundles and flashes over USB. Checks that the firmware's FW_VERSION matches
# MeterVersion.firmware so the two never drift. Requires PlatformIO (pio) on PATH.
set -euo pipefail
cd "$(dirname "$0")/.."          # -> macos
ROOT="$(cd .. && pwd)"
FW="$ROOT/firmware"
OUT="Resources/firmware.bin"

FW_VER=$(sed -n 's/^#define FW_VERSION "\(.*\)".*/\1/p' "$FW/src/main.cpp")
APP_FW_VER=$(sed -n 's/.*firmware = "\(.*\)".*/\1/p' Sources/MeterCore/Version.swift)
[ -n "$FW_VER" ] || { echo "FW_VERSION non trovata in firmware/src/main.cpp" >&2; exit 1; }
[ "$FW_VER" = "$APP_FW_VER" ] || {
    echo "Versione firmware disallineata: main.cpp=$FW_VER, Version.swift(firmware)=$APP_FW_VER" >&2
    exit 1
}

ESPTOOL="$HOME/.platformio/packages/tool-esptoolpy/esptool.py"
PY="$HOME/.platformio/penv/bin/python"
BOOTAPP="$HOME/.platformio/packages/framework-arduinoespressif32/tools/partitions/boot_app0.bin"

( cd "$FW" && pio run )

mkdir -p Resources
# merge_bin produces one image to flash at 0x0 (same layout as the PlatformIO upload); see CLAUDE.md.
"$PY" "$ESPTOOL" --chip esp32 merge_bin -o "$OUT" \
    --flash_mode dio --flash_freq 40m --flash_size 4MB \
    0x1000 "$FW/.pio/build/cyd/bootloader.bin" \
    0x8000 "$FW/.pio/build/cyd/partitions.bin" \
    0xe000 "$BOOTAPP" \
    0x10000 "$FW/.pio/build/cyd/firmware.bin"

echo "Firmware $FW_VER -> macos/$OUT ($(stat -f%z "$OUT") byte)"
