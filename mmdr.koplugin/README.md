# mmdr.koplugin — Mermaid diagrams in KOReader, rendered on the device

Rewrites ```mermaid fences in a Markdown document into SVG images rendered by the
pure-Rust `mmdr` binary (mermaid-rs-renderer 0.3.1), built on-device for
`armv7-unknown-linux-gnueabihf`, and lets KOReader's own crengine + lunasvg show
them. Nothing leaves the Kindle; no server, no browser, no network.

Measured on a Kindle PW Signature Edition (1872×2480, 1236×1904 px in KOReader):

| what | measured |
| --- | --- |
| mmdr, 3-node flowchart | 55–65 ms |
| mmdr, 50-node flowchart | 203 ms |
| mmdr, vendored kitchen-sink file (23 types) | 181 ms |
| pre-pass, 2 fences, cold | 0.6 s warm boot; 2.7–5.8 s on the first run after boot |
| pre-pass, 2 fences, cached | 6–7 ms |

## Install

```sh
# 1. binary (4.5 MB, static-enough gnu build; musl-shape next to it is unused)
scp mmdr root@kindle:/mnt/us/mmdr/
# 2. plugin
scp -r mmdr.koplugin root@kindle:/mnt/us/koreader/plugins/
# 3. the early patch is required: it injects the rewrite before
#    DocumentRegistry:openDocument, see "Why a patch" below
scp 2-mmdr-early.lua root@kindle:/mnt/us/koreader/patches/
```

Restart KOReader, then open any `.md` that contains a ```mermaid fence.

## Uninstall (exact, complete)

```sh
rm -rf /mnt/us/koreader/plugins/mmdr.koplugin     # plugin
rm -f  /mnt/us/koreader/patches/2-mmdr-early.lua  # early hook
rm -rf /mnt/us/mmdr                               # binary + cache (~10 MB now)
```

No stock KOReader file is modified — `frontend/**` is untouched. The only
pre-existing file this interacts with is the owner's own
`patches/2-filemanager-auto-refresh.lua`, which keeps working unchanged.

## Why a patch and not only a plugin

A plugin's `DocumentRegistry:openDocument` override runs *after* KOReader has
already classified the file, so the rewrite lands too late for the first parse
and the reader shows the raw fences. The patch injects the same callable before
`openDocument` (and the plugin keeps its own hook for hot reloads). If the
binary is missing, `inject()` returns nil and the document opens untouched —
verified with the binary renamed away: the fence renders as a normal code block.

## Behaviour

* Each fence is keyed by sha1(fence source + target box size + pipeline version)
  in `/mnt/us/mmdr/cache`. The generated Markdown goes to
  `/mnt/us/mmdr/cache/doc/<sha1>.md`, images to `/mnt/us/mmdr/cache/img/`.
* Diagrams are size-capped at 80 % of the content width and 55 % of the screen
  height, and the SVG keeps its `viewBox`, so the vectors stay sharp at any zoom.
* A fence that mmdr cannot parse is left as a code block; one failed fence does
  not stop the others. Unwritable cache, missing binary, non-`.md` file → the
  original document is returned unchanged.

## Safety guards (they matter more than speed on a 1 GB device)

* `MemAvailable < 200 MB` → the pre-pass is skipped entirely, a WARN goes to
  `crash.log`, and the document opens with its fences as plain code.
* `mmdr` runs through `/mnt/us/mmdr/mmdr-limited.sh`, a one-line wrapper that
  sets `ulimit -v` to 256 MB: a runaway render dies (exit 139) instead of the
  kernel OOM killer choosing `reader.lua`. Both behaviours were observed for
  real on this device, see below.
* Nothing is ever written to `/tmp`: that is Kindle's 64 MB `/var` tmpfs, and
  filling it breaks KOReader and can brick the UI. Scratch and test dumps live
  under `/mnt/us/mmdr/cache/scratch` and are deleted after being pulled.

### Crash post-mortem (2026-12-11, this device)

Two faults, both from test tooling rather than the plugin:

1. The test launcher killed KOReader with `pkill -f 'koreader/koreader'`, which
   never matches Kindle's real `./luajit ./reader.lua`. Every run therefore left
   the previous instance alive and started another; with two readers (~250 MB
   VM each) `dmesg` recorded `Out of memory: Kill process … (reader.lua)`.
   `opencheck.sh` now matches `luajit ./reader.lua` and asserts exactly one
   instance (3 pids) before and after.
2. Framebuffer dumps were written to `/tmp`, filling the 64 MB `/var` tmpfs to
   100 % (`dd` wrote 0 bytes, screen stale). Dumps moved to `/mnt/us`.

## Known limits (measured, not guessed)

* `mmdr` refuses `flowchart` with the new `@{ shape: ... }` syntax (exit 101,
  "parse error"); that fence stays as source.
* Edge labels in class/state/ER diagrams are drawn as dark text on a dark label
  box — legible only when zoomed. Fix would be upstream (label fill colour).
* `requirementDiagram` boxes overlap their own text (`<<Requirement>>` collides
  with the border, `ID:` with the divider).
* A document whose figure dominates the page is laid out by crengine at 20 %
  instead of the owner's 67 %, i.e. body text comes out ~1.2× his normal size.
  Capping image height to 55 % of the screen does not change this; the figure
  itself is still crisp and correct.
* First open of a document pays the whole pre-pass (seconds); subsequent opens
  read the cache (3 ms).
