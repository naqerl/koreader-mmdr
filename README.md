# koreader-mmdr — Mermaid diagrams on a Kindle, rendered on the device

KOReader draws Markdown natively (crengine + MD4C) and renders SVG through
lunasvg, but it does not understand ```mermaid fences. This project closes that
gap **on the device**: a small KOReader plugin rewrites each Mermaid fence into
an SVG rendered by [`mmdr`](https://github.com/1jehuang/mermaid-rs-renderer)
(`mermaid-rs-renderer`, pure Rust, no browser, no Node) cross-compiled for
`armv7-unknown-linux-gnueabihf`.

No server. No network at read time. Nothing about the document leaves the Kindle.

| classDiagram | sequenceDiagram |
| --- | --- |
| ![class](docs/assets/classDiagram.png) | ![sequence](docs/assets/sequenceDiagram.png) |

Measured on a Kindle PW Signature Edition (1872×2480 panel, 1236×1904 px in
KOReader), KOReader v2026.07.2:

| what | measured |
| --- | --- |
| `mmdr`, 3-node flowchart | 55–65 ms |
| `mmdr`, 50-node flowchart | 203 ms warm, 908 ms cold |
| `mmdr`, 23-type kitchen-sink file | 181 ms |
| pre-pass, 2 fences, cold | 596–635 ms (warm boot); 2.7–5.8 s first run after boot |
| pre-pass, 2 fences, cached | 6–7 ms |
| binary | 4.5 MB stripped, ELF 32-bit ARM EABI5, hard-float |

## Install

Grab `mmdr-armv7hf-svg` from [Releases](https://github.com/naqerl/koreader-mmdr/releases) (or build it, below).

```sh
# 1. renderer
ssh root@kindle 'mkdir -p /mnt/us/mmdr'
scp mmdr-armv7hf-svg root@kindle:/mnt/us/mmdr/mmdr
ssh root@kindle 'chmod 755 /mnt/us/mmdr/mmdr'

# 2. plugin
scp -r mmdr.koplugin root@kindle:/mnt/us/koreader/plugins/

# 3. early hook (see "Why a patch" — a plugin alone is too late)
scp patches/2-mmdr-early.lua root@kindle:/mnt/us/koreader/patches/
```

Restart KOReader and open any `.md` containing a ```mermaid fence. The first
open renders (sub-second for a couple of diagrams); later opens are cached.

## Uninstall

```sh
rm -rf /mnt/us/koreader/plugins/mmdr.koplugin     # plugin
rm -f  /mnt/us/koreader/patches/2-mmdr-early.lua  # early hook
rm -rf /mnt/us/mmdr                               # binary + cache (~10 MB)
```

No stock KOReader file is modified — `frontend/**` is untouched. An existing
`patches/2-*.lua` of your own keeps working; they do not conflict.

## Build

`build/build-armv7.sh` is the exact recipe used for the released binary: Debian
armhf cross gcc + rustup target, two builds (SVG-only `--features cli` for the
small binary, default features for the resvg/PNG variant), then
`arm-linux-gnueabihf-strip`.

```sh
# on any Debian/Ubuntu box (or a throwaway cloud VM, see build/cloud-init.yaml)
sudo apt install build-essential pkg-config curl git file \
     gcc-arm-linux-gnueabihf libc6-dev-armhf-cross
curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
./build/build-armv7.sh /tmp/out
```

Reference timings from the build VM (2 vCPU cx23): **191 s** for the SVG-only
build, **+217 s** for the full build on top.

The result is dynamically linked against glibc 2.17 (rustc's baseline), so it
runs on the Kindle's glibc 2.35; `file` reports
`ELF 32-bit LSB pie executable, ARM, EABI5 version 1 (SYSV), dynamically linked,
interpreter /lib/ld-linux-armhf.so.3, stripped`.

## How it works

1. `patch` → `mmdr_core.inject(file)` runs before `DocumentRegistry:openDocument`.
2. Every ```mermaid fence is extracted; each one is rendered by
   `/mnt/us/mmdr/mmdr -i <fence>.md -e svg -o <tmp>` into
   `/mnt/us/mmdr/cache/img/<sha1>.svg`, keyed on
   `sha1(fence source + target box + pipeline version)`.
3. The fence is replaced with `![](img/<sha1>.svg)` and the rewritten document
   is written to `/mnt/us/mmdr/cache/doc/<sha1>.md`, which is what crengine
   opens. Widths come from the live screen size at runtime (no hardcoded DPI).
4. Images are capped at 80 % of the content width and 55 % of the screen height;
   the SVG keeps its `viewBox`, so it stays sharp when zoomed.

### Why a patch and not only a plugin

A plugin's `DocumentRegistry:openDocument` override runs *after* KOReader has
classified the file, so the rewrite lands too late for the first parse and the
reader shows raw fences. The patch injects the same callable *before*
`openDocument`; the plugin keeps its own hook for hot reloads.

### Guards (they matter more than speed on a 1 GB device)

* `MemAvailable < 200 MB` → the pre-pass is skipped, a WARN goes to `crash.log`,
  and the document opens with its fences as code.
* `mmdr` runs through `mmdr-limited.sh` (`ulimit -v 262144`), so a runaway render
  dies by SIGSEGV instead of letting the kernel OOM killer pick `reader.lua`.
  Both outcomes were observed on real hardware.
* Nothing is written to `/tmp` — on a Kindle that is a 64 MB tmpfs; filling it
  breaks KOReader. Scratch lives under `/mnt/us/mmdr/cache/scratch`.
* Binary missing, cache unwritable, unparsable fence, non-Markdown file → the
  original document is opened untouched. One bad fence never blocks the others.

## Known limits (measured, not assumed)

* `flowchart` with the new `@{ shape: … }` syntax is refused by mmdr 0.3.1
  (exit 101); that fence stays as source. Plain `A[Label]` flowcharts are fine.
* Edge labels in `classDiagram` / `stateDiagram` / `erDiagram` are dark text on a
  dark label box — legible only when zoomed. Fix belongs upstream (label fill).
* `requirementDiagram` boxes overlap their own text (`<<Requirement>>` with the
  border, `ID:` with the divider).
* A document whose single figure dominates the page can be laid out by crengine
  at a smaller zoom than the reader's own default (observed: 67 % → 20 %). The
  diagram itself is crisp and correct, and the body text stays legible; the
  trigger is not image size (capping height and width did not change it) and is
  still an open question.
* Documents where a figure sits among prose, bullets and tables render at the
  reader's normal zoom — verified with a mixed doc, see `docs/evidence.md`.

## Tested against

KOReader v2026.07.2, `Linux 4.9.77-lab126 armv7l`, hard-float, glibc 2.35.
KOReader 2024.03+ should work (the patch API is stable); other wallabag-class
armv7 readers are untested.

## Licence

MIT — see [LICENSE](LICENSE). `mmdr` itself is MIT/Apache-2.0, by
[@1jehuang](https://github.com/1jehuang/mermaid-rs-renderer); this repo ships no
copy of its source, only a build script and a compiled binary.
