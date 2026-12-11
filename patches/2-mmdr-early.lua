--[[--
Early hook installation for mmdr.koplugin (optional but recommended).

Why this exists: KOReader opens the last document *before* it has loaded the
plugins (reader.lua -> ReaderUI:showReader -> doShowReader -> openDocument,
while the plugin list is only loaded later in ReaderUI:init), so without this
patch the first document of a session is opened unrendered and the plugin has to
re-open it a moment later (visible flicker). This patch runs at reader.lua:27
("early" user patches), which is before any document is opened.

It only installs the same idempotent hook the plugin installs, and does nothing
at all if the plugin has been removed.
]]
--

local dir = "/mnt/us/koreader/plugins/mmdr.koplugin"
package.path = dir .. "/?.lua;" .. package.path

local ok, err = pcall(function()
    require("mmdr_core").install_hook()
end)
if not ok then
    -- plugin not installed (or broken): stay completely silent and inert
    require("logger").dbg("mmdr: early patch inactive:", tostring(err))
end
