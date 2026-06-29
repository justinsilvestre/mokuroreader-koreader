--[[
    A tiny, dependency-free stand-in for busted + luassert.

    The real Lua testing standard is busted (https://lunarmod.github.io/busted),
    but it requires luarocks, which is not installed in this environment. This
    shim implements just enough of the busted/luassert surface that the spec
    files are written against the *standard* API:

        describe(name, fn) / it(name, fn) / before_each(fn)
        assert.equal, assert.same, assert.is_true, assert.is_false,
        assert.is_nil, assert.is_not_nil, assert.near, assert.has_error

    Because the specs only use that common subset, they run unchanged under a
    real `busted` install too. This shim is only activated when the busted
    globals are absent (see `should_activate`).
]]--

local M = {}

local function deep_equal(a, b)
    if a == b then return true end
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    for k, v in pairs(a) do
        if not deep_equal(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

local function repr(v)
    if type(v) == "string" then return string.format("%q", v) end
    if type(v) ~= "table" then return tostring(v) end
    local parts = {}
    for k, val in pairs(v) do
        parts[#parts + 1] = string.format("%s=%s", tostring(k), repr(val))
    end
    return "{" .. table.concat(parts, ", ") .. "}"
end

-- luassert-compatible assertion table (callable + namespaced helpers). -------
local assert_mt = {
    __call = function(_, value, msg)
        if not value then
            error(msg or "assertion failed: expected a truthy value", 2)
        end
        return value
    end,
}
local assert_tbl = setmetatable({}, assert_mt)

function assert_tbl.equal(expected, actual, msg)
    if expected ~= actual then
        error(string.format("%sexpected %s but got %s",
            msg and (msg .. ": ") or "", repr(expected), repr(actual)), 2)
    end
end

function assert_tbl.same(expected, actual, msg)
    if not deep_equal(expected, actual) then
        error(string.format("%sexpected (deep) %s but got %s",
            msg and (msg .. ": ") or "", repr(expected), repr(actual)), 2)
    end
end

function assert_tbl.is_true(value, msg)
    if value ~= true then
        error((msg and (msg .. ": ") or "") ..
            "expected true but got " .. repr(value), 2)
    end
end

function assert_tbl.is_false(value, msg)
    if value ~= false then
        error((msg and (msg .. ": ") or "") ..
            "expected false but got " .. repr(value), 2)
    end
end

function assert_tbl.is_nil(value, msg)
    if value ~= nil then
        error((msg and (msg .. ": ") or "") ..
            "expected nil but got " .. repr(value), 2)
    end
end

function assert_tbl.is_not_nil(value, msg)
    if value == nil then
        error((msg and (msg .. ": ") or "") .. "expected non-nil value", 2)
    end
end

function assert_tbl.near(expected, actual, tolerance, msg)
    if type(actual) ~= "number" or math.abs(expected - actual) > tolerance then
        error(string.format("%sexpected %s +/- %s but got %s",
            msg and (msg .. ": ") or "",
            repr(expected), repr(tolerance), repr(actual)), 2)
    end
end

function assert_tbl.has_error(fn, msg)
    local ok = pcall(fn)
    if ok then
        error((msg or "expected function to raise an error"), 2)
    end
end

-- describe/it registry -------------------------------------------------------
local suite = { groups = {} }
local current_group

local function describe(name, fn)
    local parent = current_group
    local group = {
        name = parent and (parent.name .. " " .. name) or name,
        tests = {},
        before = {},
        parent = parent,
    }
    suite.groups[#suite.groups + 1] = group
    current_group = group
    fn()
    current_group = parent
end

-- Collect before_each hooks from the outermost ancestor inward, so a hook
-- declared on a parent describe also runs for tests in nested describes.
local function collect_before(group)
    local chain = {}
    local function walk(g)
        if not g then return end
        walk(g.parent)
        for _, fn in ipairs(g.before) do chain[#chain + 1] = fn end
    end
    walk(group)
    return chain
end

local function it(name, fn)
    assert(current_group, "it() must be called inside describe()")
    current_group.tests[#current_group.tests + 1] = { name = name, fn = fn }
end

local function before_each(fn)
    assert(current_group, "before_each() must be called inside describe()")
    current_group.before[#current_group.before + 1] = fn
end

function M.should_activate()
    return rawget(_G, "describe") == nil or rawget(_G, "it") == nil
end

function M.install()
    _G.describe = describe
    _G.it = it
    _G.before_each = before_each
    _G.assert = assert_tbl
end

function M.run()
    local passed, failed = 0, 0
    local failures = {}
    for _, group in ipairs(suite.groups) do
        local before = collect_before(group)
        for _, test in ipairs(group.tests) do
            for _, b in ipairs(before) do b() end
            local ok, err = xpcall(test.fn, debug.traceback)
            local label = group.name .. " :: " .. test.name
            if ok then
                passed = passed + 1
                io.write(".")
            else
                failed = failed + 1
                io.write("F")
                failures[#failures + 1] = { label = label, err = err }
            end
        end
    end
    io.write("\n\n")

    for _, f in ipairs(failures) do
        io.write(("FAILED: %s\n%s\n\n"):format(f.label, f.err))
    end

    io.write(("%d passed, %d failed\n"):format(passed, failed))
    return failed == 0
end

return M
