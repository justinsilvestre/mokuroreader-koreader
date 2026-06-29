--[[
    Minimal JSON decoder for the test suite.

    The plugin uses KOReader's `rapidjson` C module, which is unavailable
    outside KOReader. The mock in `mocks.lua` backs `rapidjson.decode` with
    this pure-Lua decoder so that `MokuroParser:parse` is exercised for real
    (rather than being handed a pre-built table).

    Scope is deliberately small: it handles the JSON that `.mokuro` files
    contain (objects, arrays, strings, numbers, booleans, null) plus `\uXXXX`
    escapes in the Basic Multilingual Plane, which covers Japanese. It raises a
    Lua error on malformed input, mirroring how `rapidjson.decode` throws and
    how `parse()` relies on `pcall` to detect failure.
]]--

local json = {}

local function utf8_char(code)
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40),
                           0x80 + code % 0x40)
    else
        return string.char(0xE0 + math.floor(code / 0x1000),
                           0x80 + math.floor(code / 0x40) % 0x40,
                           0x80 + code % 0x40)
    end
end

function json.decode(str)
    assert(type(str) == "string", "json.decode expects a string")
    local pos = 1

    local function fail(msg)
        error(string.format("json: %s at position %d", msg, pos), 0)
    end

    local function skip_ws()
        local _, e = str:find("^[ \t\r\n]+", pos)
        if e then pos = e + 1 end
    end

    local parse_value

    local escapes = {
        ['"'] = '"', ['\\'] = '\\', ['/'] = '/',
        b = '\b', f = '\f', n = '\n', r = '\r', t = '\t',
    }

    local function parse_string()
        pos = pos + 1 -- consume opening quote
        local buf = {}
        while true do
            local c = str:sub(pos, pos)
            if c == "" then fail("unterminated string") end
            if c == '"' then
                pos = pos + 1
                break
            elseif c == "\\" then
                local n = str:sub(pos + 1, pos + 1)
                if n == "u" then
                    local hex = str:sub(pos + 2, pos + 5)
                    local code = tonumber(hex, 16) or fail("invalid \\u escape")
                    buf[#buf + 1] = utf8_char(code)
                    pos = pos + 6
                elseif escapes[n] then
                    buf[#buf + 1] = escapes[n]
                    pos = pos + 2
                else
                    fail("invalid escape '\\" .. n .. "'")
                end
            else
                buf[#buf + 1] = c
                pos = pos + 1
            end
        end
        return table.concat(buf)
    end

    local function parse_number()
        local s, e = str:find("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
        if not s then fail("invalid number") end
        local num = tonumber(str:sub(s, e)) or fail("invalid number")
        pos = e + 1
        return num
    end

    local function parse_array()
        pos = pos + 1 -- consume '['
        local arr = {}
        skip_ws()
        if str:sub(pos, pos) == "]" then pos = pos + 1; return arr end
        while true do
            arr[#arr + 1] = parse_value()
            skip_ws()
            local c = str:sub(pos, pos)
            if c == "]" then pos = pos + 1; break end
            if c ~= "," then fail("expected ',' or ']'") end
            pos = pos + 1
        end
        return arr
    end

    local function parse_object()
        pos = pos + 1 -- consume '{'
        local obj = {}
        skip_ws()
        if str:sub(pos, pos) == "}" then pos = pos + 1; return obj end
        while true do
            skip_ws()
            if str:sub(pos, pos) ~= '"' then fail("expected object key") end
            local key = parse_string()
            skip_ws()
            if str:sub(pos, pos) ~= ":" then fail("expected ':'") end
            pos = pos + 1
            obj[key] = parse_value()
            skip_ws()
            local c = str:sub(pos, pos)
            if c == "}" then pos = pos + 1; break end
            if c ~= "," then fail("expected ',' or '}'") end
            pos = pos + 1
        end
        return obj
    end

    parse_value = function()
        skip_ws()
        local c = str:sub(pos, pos)
        if c == "" then fail("unexpected end of input") end
        if c == '"' then return parse_string() end
        if c == "{" then return parse_object() end
        if c == "[" then return parse_array() end
        if c == "-" or c:match("%d") then return parse_number() end
        if str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true end
        if str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false end
        if str:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil end
        fail("unexpected character '" .. c .. "'")
    end

    local value = parse_value()
    skip_ws()
    if pos <= #str then fail("trailing characters") end
    return value
end

return json
