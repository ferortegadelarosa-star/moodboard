#!/bin/bash
# optimize.sh — makes light web versions of everything in video-img/.
#
#   ./tools/optimize.sh          only new or changed files
#   ./tools/optimize.sh --all    redo everything
#
# The originals in video-img/ are never touched. For each file it writes:
#   media/grid/<name>     small version shown in the grid
#   media/full/<name>     sharper version shown when a piece is opened
#   media/poster/<name>.jpg   first frame of each video, shown while it loads
#   media/grid|full/<name>.hevc.mp4   same size in H.265: about 40% lighter,
#       used by browsers that play it (iPhone, Safari, most Chrome); if it
#       comes out no lighter, the H.264 file is used in its place
#
# Uses only tools that come with macOS (Swift and sips): nothing to install.

set -euo pipefail
cd "$(dirname "$0")/.."

SRC=video-img
BIN=tools/.bin/encode
mkdir -p media/grid media/full media/poster tools/.bin

# Build the encoder the first time, or after encode.swift changes
if [ ! -x "$BIN" ] || [ tools/encode.swift -nt "$BIN" ]; then
    echo "Building the encoder…"
    swiftc -O -swift-version 5 tools/encode.swift -o "$BIN" 2>/dev/null
fi

ALL=${1:-}
needs() { [ "$ALL" = "--all" ] || [ ! -f "$2" ] || [ "$1" -nt "$2" ]; }

shopt -s nullglob nocaseglob
count=0
for src in "$SRC"/*.{mp4,mov,m4v,webm,jpg,jpeg,png,webp}; do
    name=$(basename "$src")
    base="${name%.*}"
    case "${name##*.}" in
        mp4|MP4|mov|MOV|m4v|M4V|webm|WEBM)
            out="${base}.mp4"
            if needs "$src" "media/grid/$out"; then
                printf '%s\n  grid: ' "$name"
                # Grid: fits 720 × 960, about 0.05 bits per pixel, at most 1.1 Mbps
                "$BIN" "$src" "media/grid/$out" 720 960 0.05 1100000 "media/poster/$base.jpg"
                count=$((count + 1))
            fi
            if needs "$src" "media/full/$out"; then
                printf '  full: '
                # Opened view: fits 1920 × 1440, at most 4 Mbps
                "$BIN" "$src" "media/full/$out" 1920 1440 0.07 4000000
            fi
            # H.265 copies at the same sizes, at about 60% of the bitrate
            for size in grid full; do
                hevc="media/$size/${base}.hevc.mp4"
                if needs "$src" "$hevc"; then
                    printf '  %s hevc: ' "$size"
                    if [ "$size" = grid ]; then
                        CODEC=hevc "$BIN" "$src" "$hevc" 720 960 0.03 700000
                    else
                        CODEC=hevc "$BIN" "$src" "$hevc" 1920 1440 0.042 2500000
                    fi
                    h264="media/$size/$out"
                    if [ "$(stat -f%z "$hevc")" -ge "$(stat -f%z "$h264")" ]; then
                        cp "$h264" "$hevc"
                        echo "    (no lighter: using the H.264 file)"
                    fi
                fi
            done
            ;;
        *)
            out="${base}.jpg"
            if needs "$src" "media/grid/$out"; then
                echo "$name"
                # Images: 900px on the long side for the grid, 2048px when opened
                sips -s format jpeg -s formatOptions 76 -Z 900 "$src" --out "media/grid/$out" >/dev/null
                sips -s format jpeg -s formatOptions 82 -Z 2048 "$src" --out "media/full/$out" >/dev/null
                count=$((count + 1))
            fi
            ;;
    esac
done

# Some macOS setups leave "<name>.sb-…" copies behind when a file is overwritten
find media -name '*.sb-*' -delete 2>/dev/null || true

echo "Done: $count file(s) processed."
du -sh "$SRC" media/grid media/full media/poster 2>/dev/null | sed 's/^/  /'
