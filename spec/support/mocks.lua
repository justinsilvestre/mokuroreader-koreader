--[[
    KOReader environment mocks.

    The plugin modules `require` a number of KOReader-internal modules (logger,
    rapidjson, the widget tree, device, ...) that do not exist outside a running
    KOReader. This module installs lightweight stand-ins into `package.loaded`
    and the relevant globals so the plugin can be loaded and unit-tested in
    isolation.

    It also puts the repo root on `package.path` and resets the plugin's own
    modules (`main`, `mokuroparser`, `mokuro_geometry`, `mokuro_text`,
    `mokuro_paths`) before each load, so `load_main()` / `load_parser()` return
    a fresh copy with no module-level state carried over between tests. The pure
    helpers are required directly by their specs, so no test-only export hook is
    needed.
]]--

local json = require("json")

local M = {}

local REPO = (function()
    local here = debug.getinfo(1, "S").source:match("^@(.*)/support/[^/]+$")
    return here and (here .. "/..") or "."
end)()

M.REPO = REPO

-- Make the plugin's own modules (main.lua and its mokuro_* siblings) resolvable
-- by require() regardless of the current working directory or test runner.
package.path = REPO .. "/?.lua;" .. package.path

-- Plugin modules reloaded fresh for each test, so module-level state (e.g. the
-- particle cache in mokuro_text) never leaks between cases.
local PLUGIN_MODULES = {
    "main", "mokuroparser", "mokuro_geometry", "mokuro_text", "mokuro_paths",
}

-- Mutable screen geometry so tests can exercise scale/offset math. -----------
M.screen = { w = 1080, h = 1920, touch = true }

function M.set_screen(w, h)
    M.screen.w, M.screen.h = w, h
end

-- A no-op logger matching KOReader's logger surface. -------------------------
local function noop() end
local logger = { info = noop, warn = noop, dbg = noop, err = noop }

local gettext = setmetatable({}, { __call = function(_, s) return s end })

-- Records UIManager interactions so lifecycle tests can assert on them. ------
M.uimanager = {
    closed = {},
    shown = {},
}
local UIManager = {
    show = function(_, widget) table.insert(M.uimanager.shown, widget) end,
    close = function(_, widget) table.insert(M.uimanager.closed, widget) end,
    scheduleIn = function() end,
}
M.UIManager = UIManager

local Device = {
    isTouchDevice = function() return M.screen.touch end,
    screen = {
        getWidth = function() return M.screen.w end,
        getHeight = function() return M.screen.h end,
        getSize = function() return { w = M.screen.w, h = M.screen.h } end,
        low_pan_rate = nil,
    },
}

-- Generic stub: any unset method returns nil; construction returns a table. --
local function stub_widget(extra)
    local t = extra or {}
    t.new = t.new or function(self, o) o = o or {}; setmetatable(o, { __index = self }); return o end
    t.extend = t.extend or function(self, o)
        o = o or {}
        setmetatable(o, { __index = self })
        o.new = self.new
        o.extend = self.extend
        return o
    end
    return t
end

function M.install()
    -- Reset recorders for a clean slate between load cycles.
    M.uimanager.closed = {}
    M.uimanager.shown = {}

    package.loaded["logger"] = logger
    package.loaded["gettext"] = gettext
    package.loaded["util"] = {}
    package.loaded["rapidjson"] = {
        decode = function(s) return json.decode(s) end,
        encode = function() error("rapidjson.encode not stubbed") end,
    }

    package.loaded["ui/uimanager"] = UIManager
    package.loaded["ui/widget/container/widgetcontainer"] = stub_widget()
    package.loaded["ui/widget/infomessage"] = stub_widget()
    package.loaded["ui/widget/textviewer"] = stub_widget()
    package.loaded["device"] = Device

    -- Lazily-required UI bits; only needed if a popup/viewer path is exercised.
    package.loaded["ui/renderimage"] = {}
    package.loaded["ffi/blitbuffer"] = {}
    package.loaded["ffi/archiver"] = {}
    package.loaded["ui/time"] = { s = function(n) return n end }

    -- Drop the plugin's own modules so each test re-`require`s them fresh
    -- against the mocks installed above (no module-level state carries over).
    for _, name in ipairs(PLUGIN_MODULES) do
        package.loaded[name] = nil
    end

    _G.G_reader_settings = M.make_settings()
end

-- A minimal G_reader_settings backed by an in-memory table. ------------------
function M.make_settings(initial)
    local store = initial or {}
    return {
        readSetting = function(_, key) return store[key] end,
        saveSetting = function(_, key, value) store[key] = value end,
        _store = store,
    }
end

-- Load mokuroparser.lua fresh against the installed mocks. --------------------
function M.load_parser()
    M.install()
    return require("mokuroparser")
end

-- Load main.lua fresh against the installed mocks and return the MokuroReader
-- module. The pure helpers it used to expose via a `__test` table now live in
-- their own modules (mokuro_geometry / mokuro_text / mokuro_paths) and are
-- required directly by the specs.
function M.load_main()
    M.install()
    return require("main")
end

return M
