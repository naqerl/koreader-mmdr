--[[--
mmdr core: turn ```mermaid fences in a Markdown file into rendered SVG images
that crengine/lunasvg can draw, so KOReader can show real diagrams.

Pipeline for one Markdown file:

  1. scan for ```mermaid fences (line based, no Markdown parsing games);
  2. for every fence, key = sha256(fence source | target width | pipeline tag),
     render /mnt/us/mmdr/mmdr -i tmp.mmd -e svg -o tmp.svg (cached on disk);
  3. rewrite the SVG root width/height so the diagram fills the reading area
     (crengine ignores the HTML width attribute but honours the SVG one, so
     scaling has to happen in the SVG itself; viewBox is left untouched, so
     the drawing is scaled, never re-laid out);
  4. rewrite each fence into `![](img/<key>.svg)`;
  5. write the rewritten document as **Markdown** into the cache and hand that
     path to crengine, which parses .md natively (MD4C).

Step 5 deliberately stays in Markdown instead of converting to HTML: the native
Markdown path keeps every reader setting the owner already has for plans (font
size, margins, line spacing, hyphenation) and renders the SVG through lunasvg,
whereas an HTML pre-conversion resets the document's typography and produced an
unreadable, over-scaled page on the first real plan tested.

`inject(path)` returns the generated Markdown path, or nil when nothing is to be
done (not Markdown, no mermaid fence, binary missing, cache not writable).
Any failure path returns nil so the caller opens the original file untouched.
]]
--

local lfs = require("libs/libkoreader-lfs")
local util = require("ffi/util")
local logger = require("logger")

local Core = {}

local BIN        = "/mnt/us/mmdr/mmdr"
local CACHE_DIR  = "/mnt/us/mmdr/cache"
local IMG_DIR    = CACHE_DIR .. "/img"
local TMP_DIR    = CACHE_DIR .. "/tmp"
-- The rewritten Markdown sits directly in CACHE_DIR so that the relative
-- image reference `img/<key>.svg` resolves from the document's own directory
-- (crengine resolves <img src> against the document path).
-- Bump when anything about the rendering pipeline changes, so stale cache
-- entries are simply not reused.
local PIPELINE   = "mmdr-0.3.1-svg-v2"
local SCALE_MAX  = 4.0     -- never blow a small diagram up more than this
local HEIGHT_MAX = 0.55    -- never taller than this fraction of the screen: a
                           -- figure that fills the page makes KOReader fit the
                           -- whole page and drop the text to ~20 % (measured)
local WIDTH_RATIO = 0.80   -- fraction of the screen width the diagram may use;
                           -- crengine leaves ~10 % margins, and an image wider
                           -- than the text column enlarges the whole page

-- Wall clock in milliseconds. ffi/util.gettime() only has second resolution,
-- so this borrows struct timeval from whatever KOReader already declared.
local ffi_ok, ffi = pcall(require, "ffi")
local function now_ms()
    if ffi_ok then
        local ok, tv = pcall(ffi.new, "struct timeval")
        if ok and tv then
            pcall(ffi.C.gettimeofday, tv, nil)
            local sec, usec = tonumber(tv.tv_sec), tonumber(tv.tv_usec)
            if sec then return sec * 1000 + (usec or 0) / 1000 end
        end
    end
    return util.gettime() * 1000
end

local function log_dbg(...) logger.dbg("mmdr:", ...) end
local function log_warn(...) logger.warn("mmdr:", ...) end

local function path_is_dir(p)
    return lfs.attributes(p, "mode") == "directory"
end

local function path_is_file(p)
    return lfs.attributes(p, "mode") == "file"
end

local function mkdirp(p)
    local acc = ""
    for part in p:gmatch("[^/]+") do
        acc = acc .. "/" .. part
        if not path_is_dir(acc) then
            local ok, err = lfs.mkdir(acc)
            if not ok and not path_is_dir(acc) then
                return nil, err or "mkdir failed"
            end
        end
    end
    return true
end

local function read_file(p)
    local f = io.open(p, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function write_file(p, data)
    local f = io.open(p, "wb")
    if not f then return nil end
    local ok = f:write(data)
    f:close()
    return ok ~= nil
end

local function basename_no_ext(p)
    local name = p:match("^.*/([^/]*)$") or p
    local stem = name:gsub("%.[^%.]*$", "")
    if stem == "" then stem = name end
    return stem
end

local function html_escape(s)
    return (s:gsub("[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" }))
end

-- One stable key per (fence source, width, pipeline). sha2 is used when
-- available, a small deterministic hash otherwise; the key only has to be
-- content-addressed, not cryptographic.
local sha2_ok, sha2 = pcall(require, "ffi/sha2")
local function content_key(s)
    if sha2_ok and sha2 and sha2.sha256 then
        local ok, digest = pcall(sha2.sha256, s)
        -- sha256() returns the hex string on this build
        if ok and type(digest) == "string" and #digest == 64 then
            return digest:sub(1, 32)
        end
    end
    -- deterministic fallback (djb2 over the bytes, plus the length)
    local h = 5381
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
    return string.format("x%08x%08x", h, #s)
end

-- ---------------------------------------------------------------- SVG scaling

-- Rewrite width/height on the root <svg> element so that the natural drawing
-- is displayed at `target_w` device pixels. viewBox stays as it is.
local function scale_svg(svg, target_w, target_h)
    local vb = svg:match('viewBox%s*=%s*"([^"]*)"')
        or svg:match("viewBox%s*=%s*'([^']*)'")
    local vw, vh
    if vb then
        local a, b, c, d = vb:match("^%s*([%d%.%-]+)[,%s]+([%d%.%-]+)[,%s]+([%d%.%-]+)[,%s]+([%d%.%-]+)%s*$")
        if c and d then vw, vh = tonumber(c), tonumber(d) end
    end
    if not vw or vw <= 0 or not vh or vh <= 0 then
        -- no usable viewBox: fall back to whatever width the file declares
        vw = tonumber(svg:match('width%s*=%s*"([%d%.]+)"') or "")
        vh = tonumber(svg:match('height%s*=%s*"([%d%.]+)"') or "")
        if not vw or vw <= 0 or not vh or vh <= 0 then
            return nil, "no geometry in svg"
        end
    end

    local scale = target_w / vw
    if scale < 1.0 then scale = 1.0 end     -- never shrink below natural size
    if scale > SCALE_MAX then scale = SCALE_MAX end
    if target_h and vh * scale > target_h then
        scale = target_h / vh               -- extremely tall diagrams: fit height
    end
    local new_w, new_h = vw * scale, vh * scale

    local head_end = svg:find(">", 1, true)
    if not head_end then return nil, "no svg root" end
    local head, tail = svg:sub(1, head_end), svg:sub(head_end + 1)

    -- only replace the attributes that are really there, and only in the root
    if head:find('width%s*=') then
        head = head:gsub('width%s*=%s*"[^"]*"', string.format('width="%.2f"', new_w), 1)
    else
        head = head:gsub("^<svg", string.format('<svg width="%.2f"', new_w), 1)
    end
    if head:find('height%s*=') then
        head = head:gsub('height%s*=%s*"[^"]*"', string.format('height="%.2f"', new_h), 1)
    else
        head = head:gsub("^<svg", string.format('<svg height="%.2f"', new_h), 1)
    end
    return head .. tail, scale
end

-- ------------------------------------------------------------------- Markdown

local function split_lines(text)
    local lines = {}
    local pos = 1
    while true do
        local nl = text:find("\n", pos, true)
        if not nl then
            if pos <= #text then lines[#lines + 1] = text:sub(pos) end
            break
        end
        lines[#lines + 1] = text:sub(pos, nl - 1):gsub("\r$", "")
        pos = nl + 1
    end
    return lines
end

-- Find ```mermaid fences. Returns a list of { first, last, source } with
-- 1-based inclusive line numbers, and the number of unterminated fences.
local function find_fences(lines)
    local fences, unterminated, i = {}, 0, 1
    while i <= #lines do
        local info = lines[i]:match("^%s*```+%s*([%w%+%-_%.]*)%s*$")
        if info then
            local lang = info:lower()
            local close = nil
            for j = i + 1, #lines do
                if lines[j]:match("^%s*```+%s*$") then close = j break end
            end
            if not close then
                unterminated = unterminated + 1
                break
            end
            if lang == "mermaid" then
                local buf = {}
                for j = i + 1, close - 1 do buf[#buf + 1] = lines[j] end
                fences[#fences + 1] = { first = i, last = close, source = table.concat(buf, "\n") }
            end
            i = close + 1
        else
            i = i + 1
        end
    end
    return fences, unterminated
end

-- -------------------------------------------------------------------- sizing

local function screen_size()
    local ok, dev = pcall(require, "device")
    if ok and dev and dev.screen then
        local okw, w = pcall(function() return dev.screen:getWidth() end)
        local okh, h = pcall(function() return dev.screen:getHeight() end)
        if okw and okh and w and h and w > 0 and h > 0 then
            return w, h
        end
    end
    return 1072, 1448 -- Kindle PW 300ppi fallback, used only if the screen is unknown
end

-- ------------------------------------------------------------- memory guards

-- Available RAM in kB, or nil when /proc/meminfo cannot be read.
local function mem_available_kb()
    local f = io.open("/proc/meminfo", "r")
    if not f then return nil end
    local kb
    for line in f:lines() do
        local v = line:match("^MemAvailable:%s*(%d+) kB")
        if v then kb = tonumber(v) break end
    end
    f:close()
    return kb
end

-- mmdr parses and lays out a whole diagram in one go. Observed on the device:
-- two plain readers plus this child is enough for the kernel OOM killer to take
-- the reader ("Out of memory: Kill process 28840 (reader.lua)"). 256 MB of
-- address space is several times what the biggest diagram we tested needed, and
-- a child that hits the cap dies instead of the reader.
local CHILD_VMEM_KB = 262144
local LIMITER = "/mnt/us/mmdr/mmdr-limited.sh"

-- A one-line wrapper is used instead of "sh -c ..." because util.execute's
-- quoting mangles a compound shell command (observed: exit 255 every time).
local LIMITER_BODY = string.format([[
#!/bin/sh
ulimit -v %d 2>/dev/null
exec %s "$@"
]], CHILD_VMEM_KB, BIN)

local limiter_ready = false
local function ensure_limiter()
    if limiter_ready then return LIMITER end
    if not path_is_file(LIMITER) or read_file(LIMITER) ~= LIMITER_BODY then
        if not write_file(LIMITER, LIMITER_BODY) then return nil end
        util.execute("chmod", "755", LIMITER)
    end
    limiter_ready = true
    return LIMITER
end

local function run_mmdr(tmp_in, tmp_out)
    local exe = ensure_limiter() or BIN
    return util.execute(exe, "-i", tmp_in, "-e", "svg", "-o", tmp_out)
end

-- --------------------------------------------------------------- one diagram

-- Render one fence to a cached, width-scaled SVG. Returns the cache path.
local function render_fence(source, target_w, target_h)
    local key = content_key(source .. "\0" .. tostring(target_w) .. "x" .. tostring(target_h)
        .. "\0" .. PIPELINE)
    local svg_path = IMG_DIR .. "/" .. key .. ".svg"
    if path_is_file(svg_path) then return svg_path, key end

    local ok, err = mkdirp(TMP_DIR)
    if not ok then return nil, "cache tmp unwritable: " .. tostring(err) end

    local tmp_in  = TMP_DIR .. "/" .. key .. ".mmd"
    local tmp_out = TMP_DIR .. "/" .. key .. ".svg"
    if not write_file(tmp_in, source) then return nil, "cannot write " .. tmp_in end

    local status = run_mmdr(tmp_in, tmp_out)
    if status ~= 0 then
        os.remove(tmp_in)
        return nil, "mmdr exit status " .. tostring(status)
    end
    local raw = read_file(tmp_out)
    os.remove(tmp_in)
    os.remove(tmp_out)
    if not raw or #raw < 64 or not raw:find("<svg", 1, true) then
        return nil, "mmdr produced no usable svg"
    end

    local scaled, scale = scale_svg(raw, target_w, target_h)
    if not scaled then return nil, "svg scaling failed: " .. tostring(scale) end

    if not write_file(svg_path, scaled) then return nil, "cannot write " .. svg_path end
    log_dbg("rendered", key, string.format("%.0f B scale=%.2f", #scaled, scale or 0))
    return svg_path, key
end

-- ------------------------------------------------------------------ entrypoint

-- Returns: md_path, count  on success
--          nil, reason          when the original file should be opened as is
function Core.inject(path)
    if type(path) ~= "string" then return nil, "not a path" end
    local lower = path:lower()
    if not (lower:match("%.md$") or lower:match("%.markdown$")) then
        return nil, "not markdown"
    end
    if not path_is_file(BIN) then return nil, "mmdr binary missing" end

    local text = read_file(path)
    if not text then return nil, "cannot read source" end
    if not text:find("mermaid", 1, true) then return nil, "no mermaid fence" end

    local lines = split_lines(text)
    local fences, unterminated = find_fences(lines)
    if #fences == 0 then
        return nil, unterminated > 0 and "unterminated fence" or "no mermaid fence"
    end

    local ok, err = mkdirp(IMG_DIR)
    if not ok then return nil, "cache unwritable: " .. tostring(err) end

    local sw, sh = screen_size()
    local target_w = math.floor(sw * WIDTH_RATIO)
    local target_h = math.floor(sh * HEIGHT_MAX)
    local avail = mem_available_kb()
    if avail and avail < 204800 then
        logger.warn("mmdr: only " .. avail .. " kB available, leaving fences untouched")
        return nil
    end

    local t_start = now_ms()
    local rendered, failed = 0, 0
    local replacements = {} -- first_line -> { last = n, line = "![](img/x.svg)" }

    for _, fence in ipairs(fences) do
        local svg_path, key_or_err = render_fence(fence.source, target_w, target_h)
        if svg_path then
            rendered = rendered + 1
            replacements[fence.first] = {
                last = fence.last,
                line = "![](img/" .. key_or_err .. ".svg)",
            }
        else
            failed = failed + 1
            log_warn("fence at line", fence.first, "failed:", tostring(key_or_err))
        end
    end

    logger.info(string.format("mmdr: %d fence(s) rendered, %d failed, %d ms, box %dx%d",
        rendered, failed, math.floor(now_ms() - t_start), target_w, target_h))

    if rendered == 0 then
        return nil, "no fence could be rendered"
    end

    -- Rebuild the document. Failed fences keep their source block so the
    -- reader still sees something meaningful instead of a blank gap.
    local out = {}
    local i = 1
    while i <= #lines do
        local rep = replacements[i]
        if rep then
            out[#out + 1] = rep.line
            i = rep.last + 1
        else
            out[#out + 1] = lines[i]
            i = i + 1
        end
    end

    -- The rewritten document lives in the cache root, keyed by the source path
    -- (not by content) so KOReader's reading position for a plan survives edits
    -- to the plan. It is Markdown, so crengine parses it natively and the
    -- `img/<key>.svg` references resolve relative to its own directory.
    local md_path = CACHE_DIR .. "/" .. content_key(path) .. ".md"
    if not write_file(md_path, table.concat(out, "\n") .. "\n") then
        return nil, "cannot write " .. md_path
    end
    log_dbg("injected", path, "->", md_path, rendered, "rendered,", failed, "failed")
    return md_path, rendered
end

-- Install the single hook everything goes through. Idempotent: the plugin
-- calls it when it loads, the optional early user patch calls it from
-- reader.lua before the first document of the session is opened.
function Core.install_hook()
    if Core._hook_installed then return true end
    local ok, DocumentRegistry = pcall(require, "document/documentregistry")
    if not ok or type(DocumentRegistry) ~= "table" then return false end
    local orig_open = DocumentRegistry.openDocument
    if type(orig_open) ~= "function" then return false end

    function DocumentRegistry:openDocument(file, provider)
        local injected = Core.inject(file)
        if injected then
            -- provider was resolved for the .md; let it be re-resolved for the
            -- generated .html instead of forcing the cre provider blindly
            file, provider = injected, nil
        end
        return orig_open(self, file, provider)
    end
    Core._hook_installed = true
    logger.info("mmdr: hook installed on DocumentRegistry:openDocument")
    return true
end

-- Cheap pre-check used by the startup fix-up path.
function Core.has_mermaid(path)
    if type(path) ~= "string" or not path:lower():match("%.md$") then return false end
    local text = read_file(path)
    return text ~= nil and text:find("```mermaid", 1, true) ~= nil
end

Core.BIN = BIN
Core.CACHE_DIR = CACHE_DIR
Core.bin_available = function() return path_is_file(BIN) end

return Core
