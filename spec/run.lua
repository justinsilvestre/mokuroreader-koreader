#!/usr/bin/env luajit
--[[
    Standalone test runner.

    Run from anywhere:   luajit spec/run.lua
    Or:                  ./spec/run.lua

    The spec files are written against the standard busted/luassert API. If a
    real `busted` is installed you can instead run `busted` from the repo root
    (see .busted); this runner exists so the suite is executable with only the
    `luajit` that ships in this environment.
]]--

local here = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
package.path = table.concat({
    here .. "/support/?.lua",
    here .. "/?.lua",
    package.path,
}, ";")

local shim = require("busted_shim")
if shim.should_activate() then
    shim.install()
end

-- Spec files, loaded in a stable order.
local specs = {
    "mokuroparser_spec",
    "geometry_spec",
    "text_spec",
    "image_path_spec",
    "reader_spec",
}

for _, name in ipairs(specs) do
    require(name)
end

local ok = shim.run()
os.exit(ok and 0 or 1)
