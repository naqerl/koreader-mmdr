#!/bin/sh
# Open DOC in exactly one KOReader instance and capture the screen.
#
# Kindle's reader process is "./luajit ./reader.lua", so the only reliable
# pattern is that literal string; matching a path such as koreader/koreader
# silently leaves the previous instance alive and starts a second one. Two
# readers (~250 MB VM each) plus a render child is enough for the kernel OOM
# killer to take the reader, so this script asserts the instance count both
# before and after, and exits non-zero instead of guessing.
#
# Framebuffer dumps never go to /tmp: that is the 64 MB /var tmpfs, and filling
# it is a brick risk. They go to /mnt/us/mmdr/cache/scratch and the caller
# deletes them after pulling them off the device.
set -u
DOC="${1:?usage: opencheck.sh DOC [RAW]}"
RAW="${2:-}"
PAT='luajit ./reader.lua'
SCRATCH=/mnt/us/mmdr/cache/scratch
LOG=/mnt/us/koreader/crash.log

mkdir -p "$SCRATCH" || exit 3
find "$SCRATCH" -name '*.raw' -size +0 2>/dev/null | head -n -2 | while read -r f; do rm -f "$f"; done

count() { pgrep -f "$PAT" 2>/dev/null | wc -l; }

i=0
while [ "$i" -lt 15 ]; do
    pkill -f "$PAT" 2>/dev/null
    sleep 2
    [ "$(count)" -eq 0 ] && break
    i=$((i + 1))
done
if [ "$(count)" -ne 0 ]; then
    echo "FATAL: reader still alive after kill: $(pgrep -f "$PAT" | tr '\n' ' ')"
    exit 2
fi

cd /mnt/us/koreader || exit 1
setsid ./koreader.sh "$DOC" > "$SCRATCH/launch.log" 2>&1 &
sleep 45

pids=$(pgrep -f "$PAT" 2>/dev/null | tr '\n' ' ')
n=$(count)
echo "=== instance pids: ${pids:-none} (${n} pids; one instance = 3)"
if [ "$n" -ne 3 ]; then
    echo "FATAL: expected exactly one instance (3 pids), got $n"
    exit 4
fi
grep -a "opening file\|mmdr:" "$LOG" | tail -3

if [ -n "$RAW" ]; then
    dd if=/dev/fb0 of="$RAW" bs=1872 count=2480 2>/dev/null
    echo "raw: $RAW ($(wc -c < "$RAW") bytes)"
fi
