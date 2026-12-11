--[[--
mmdr.koplugin — native Mermaid rendering for Markdown on the device.

WHAT IT DOES
`.md` files containing ```mermaid fences are pre-rendered by the on-device
`/mnt/us/mmdr/mmdr` binary (pure Rust, no browser), each diagram becoming a
cached SVG that crengine draws through lunasvg. The Markdown is rewritten in
place (fence -> `![](img/<sha1>.svg)`) into a cache copy that the normal
crengine reader opens, so page turns, highlights and search keep working.

HOW IT HOOKS
The only entry point is `DocumentRegistry:openDocument(file, provider)`
(`frontend/document/documentregistry.lua:229`), the single choke point every
reader open goes through. It is wrapped, not replaced: a Markdown file that
yields rendered diagrams is swapped for its rewritten cache copy, everything
else is passed through untouched. Nothing under `frontend/**` is modified, and no
KOReader file is edited at all — deleting this directory reverts everything
(apart from the cache dir, see README.md).

DEGRADATION
Missing binary, unreadable cache, converter missing, no mermaid fence, all
fences failing to render: `Core.inject()` returns nil and the original Markdown
opens exactly as before. A single broken diagram degrades to its source block
while its neighbours still render.
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local Core = require("mmdr_core")

local M = WidgetContainer:extend{
    name = "mmdr",
    version = "0.1.0",
}

local hook_installed = false

local function log_info(...) logger.info("mmdr:", ...) end
local function log_warn(...) logger.warn("mmdr:", ...) end

function M:init()
    -- No UI of its own; the hook is installed at load time (below), before the
    -- first document of this session is opened.
end

-- Cold start with "open last document": reader.lua calls
-- ReaderUI:showReader() before ReaderUI:new() has loaded the plugins
-- (frontend/apps/reader/readerui.lua:749 opens the document, :762 creates the
-- instance whose init() loads plugins at :464), so that first open bypasses the
-- hook above. If we are in that situation, re-open the file once through the
-- now-installed hook. Guarded so it can never loop.
local function fixup_cold_start()
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    if not ok or not ReaderUI or not ReaderUI.instance then return end
    local inst = ReaderUI.instance
    local doc = inst.document
    if not doc or type(doc.file) ~= "string" then return end
    local src = doc.file
    -- Already injected? then doc.file points into the cache dir
    if src:find("/mmdr/cache/", 1, true) then return end
    if not Core.has_mermaid(src) then return end
    log_info("cold start bypassed the hook; re-opening", src)
    local ok_show = pcall(function()
        inst:showReader(src)
    end)
    if not ok_show then
        log_warn("cold start re-open failed")
    end
end

if not Core.install_hook() then
    log_warn("hook could not be installed (DocumentRegistry unavailable)")
end

local ok_timer, UIManager = pcall(require, "ui/uimanager")
if ok_timer and UIManager then
    -- let ReaderUI finish init() (menus, view, doc_settings) first
    UIManager:scheduleIn(1.5, function()
        local ok, err = pcall(fixup_cold_start)
        if not ok then log_warn("cold start fixup error:", tostring(err)) end
    end)
end

return M
