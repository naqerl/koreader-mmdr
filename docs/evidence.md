# Evidence log — what was measured, on what hardware

All numbers below come from one device: Kindle PW Signature Edition,
`Linux 4.9.77-lab126 armv7l`, hard-float (`/lib/ld-linux-armhf.so.3`),
glibc 2.35, NEON/vfpv4, 964 MB RAM (~400 MB `MemAvailable` in KOReader),
KOReader **v2026.07.2** at `/mnt/us/koreader`.

## Renderer timings (binary on device, SVG mode)

| case | wall time | SVG size |
| --- | --- | --- |
| 3-node flowchart (stdin) | 66 ms — parse 29.6 / layout 35.6 / render 1 ms | 2,718 B |
| 50-node flowchart | 203 ms warm, 908 ms cold (port assignment 475 ms) | 41,373 B |
| 23-type kitchen-sink file | 181 ms | — |
| `sequenceDiagram` | 55 ms | 7,099 B |
| `stateDiagram-v2` | 65 ms | 4,717 B |
| `requirementDiagram` | 65 ms | 5,215 B |
| `classDiagram` | 79 ms | 4,255 B |
| `erDiagram` | 81 ms | 4,473 B |

Peak RSS of a 50-node render: ~5 MB (`VmHWM`) — memory is not the constraint;
the screen is.

## Full pre-pass through KOReader (binary + plugin + patch)

| case | wall time |
| --- | --- |
| 2 fences, cold (warm boot) | 596–635 ms |
| 2 fences, cold (first run after boot) | 2.7–5.8 s |
| 2 fences, cached | 6–7 ms |

The large cold number is filesystem/page-cache, not the renderer: the same two
fences take 120 ms total in the CLI. It is the cost of the first open after a
reboot and nothing else.

## Does lunasvg draw the SVG text? Yes.

The question that decided the whole approach: crengine rasterises SVG through
lunasvg (`lunasvg::Document::loadFromData`, `LunaSVGGlyphsCollector`,
`LVSvgImageSource` in `libkoreader-cre.so`). SVG text is only useful if those
glyphs are actually painted.

Evidence: every diagram in the UML sweep was opened full-page on the device and
framebuffer-dumped. Labels are drawn, in KOReader's own Noto Sans, sharp at
100 % zoom — no tofu boxes, no missing glyphs.

| diagram | verdict at 100 % | defect |
| --- | --- | --- |
| `classDiagram` | rendered | edge label `cites` is dark-on-dark |
| `stateDiagram-v2` | rendered | `submit` / `approve` dark-on-dark |
| `sequenceDiagram` | rendered, best of the set | none |
| `erDiagram` | rendered | `"port of"` / `holds` dark-on-dark |
| `requirementDiagram` | rendered, **partial** | `<<Requirement>>` collides with the box border, `ID: 1` overlaps the divider |
| mixed: class diagram + prose + bullets + table | rendered at the reader's 100 % | none — text layout unaffected |

The dark labels are mmdr's drawing (label fill colour), not a lunasvg defect.
That is why the SVG path won and the PNG path (resvg baked into the binary) was
never needed.

## Does a diagram wreck the text layout? Mostly no — one open case

* A real plan document (`barse-00-overview.md`, two diagrams inserted after the
  H1) is laid out at **20 %** instead of the reader's 67 %.
* Hypothesis "the plan's tables drag the font size" was **disproven**: the same
  document with every table line stripped still renders at 17 %, while a
  different document with a Markdown table *and* a class diagram renders at
  100 %.
* Capping figure width to 80 % and height to 55 % of the screen changed nothing.
  The trigger is not image dimensions as tested; the cause is not isolated.
  The figure is crisp and the body text legible (~1.2× normal), so this is
  recorded as an open issue rather than a blocker.

## Degradation, proven not assumed

Renamed the binary away and opened `mixed.md`: the document opened normally at
100 %, the fence shown as a code block, a WARN in `crash.log`, reader healthy.
Same for the `ulimit -v` wrapper: a render under a 4 MB cap exits 139 and the
reader survives.

## Device-side safety notes from this work

* Kindle `/var` is a 64 MB tmpfs mounted at `/tmp`. Writing 4 MB framebuffer
  dumps there filled it to 100 %; `dd` then wrote 0 bytes and the screen went
  stale. Keep scratch on `/mnt/us`.
* Never kill KOReader with `pkill -f koreader` — Kindle runs
  `./luajit ./reader.lua`, so the pattern misses and you get two readers, then
  the OOM killer takes one (`dmesg`: `Out of memory: Kill process … (reader.lua)`).
  Match `luajit ./reader.lua` and assert a single instance.
* Reading position is only flushed on close/suspend. Probe without restarting
  the reader where possible; when a restart is unavoidable, verify
  `lastfile`, `last_xpointer`, `percent_finished` and the copt font/view fields
  in `DocSettings` before and after.
