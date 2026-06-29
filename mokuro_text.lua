--[[
    CJK text helpers for the Mokuro Reader plugin.

    Covers space normalization for dictionary lookups, the trailing-particle
    fallback, and context extraction around a selected word. The only side
    effect is reading an optional particles.txt and an info log line when the
    particle list is first built; everything else is a pure transformation.
    Tested in spec/text_spec.lua.
]]--

local logger = require("logger")

local M = {}

-- Remove spaces between CJK characters so dictionary lookups see "全体像"
-- rather than the "全 体 像" that KOReader's text wrapping can produce.
function M.strip_cjk_spaces(s)
    if not s then return s end
    -- KOReader's TextBoxWidget inserts whitespace at wrap points, sometimes as
    -- Unicode spaces (NBSP, U+3000, etc.) that Lua's %s does NOT match.
    -- Normalize them to ASCII space first so the CJK-adjacent pass below sees them.
    s = s:gsub("\194\160", " ")            -- U+00A0 no-break space
    s = s:gsub("\227\128\128", " ")        -- U+3000 ideographic space
    s = s:gsub("\226\128[\128-\139]", " ") -- U+2000..U+200B (incl. zero-width space)
    s = s:gsub("\226\128\175", " ")        -- U+202F narrow no-break space
    s = s:gsub("\226\129\159", " ")        -- U+205F medium math space
    s = s:gsub("\239\187\191", "")         -- U+FEFF zero-width no-break space / BOM

    local cjk = "[\227-\239][\128-\191][\128-\191]"
    local result, count = s
    repeat
        result, count = result:gsub("(" .. cjk .. ")%s+", "%1")  -- space after a CJK char
        local c2
        result, c2 = result:gsub("%s+(" .. cjk .. ")", "%1")     -- space before a CJK char
        count = count + c2
    until count == 0
    return result
end

-- Trailing-particle fallback -------------------------------------------------
-- When a dictionary lookup of a CJK word returns no results, it is often
-- because the selection grabbed a trailing grammatical particle (e.g. the user
-- could only select "全体像じゃ" when they wanted "全体像"). We retry the lookup
-- after stripping such a particle. The list is loaded from particles.txt next
-- to this module when present, with PARTICLE_DEFAULTS below as a fallback.

local PARTICLE_DEFAULTS = {
    "だ", "じゃ", "だよ", "だね", "だぞ", "だぜ", "だわ", "は", "が", "を",
    "に", "へ", "で", "と", "も", "か", "や", "の", "ね", "よ", "な", "ぞ",
    "さ", "わ", "ぜ", "にも", "でも", "から", "まで", "では", "には", "とも",
    "など", "のに", "ので", "けど", "だけ", "しか", "さえ", "ほど", "って",
    "より", "がね", "かな", "かも", "のね", "のよ", "ばかり", "だって",
    "なんて", "くらい", "ぐらい", "として", "による",
}

-- Directory searched for particles.txt. Defaults to this module's own folder
-- (the plugin directory); tests point it at a fixture via set_particles_dir().
local particles_dir = (function()
    local src = debug.getinfo(1, "S").source
    -- source looks like "@/path/to/mokuroreader.koplugin/mokuro_text.lua"
    return src and src:match("^@(.*)[/\\][^/\\]+$") or nil
end)()

local particles_sorted = nil

-- Override the particles directory and drop the cache. Test seam, but also a
-- legitimate way to relocate the editable particle list.
function M.set_particles_dir(dir)
    particles_dir = dir
    particles_sorted = nil
end

local function load_particles()
    if particles_sorted then return particles_sorted end

    local list, seen = {}, {}
    local function add(p)
        p = p and p:gsub("%s+", "")  -- drop CR/LF/spaces
        if p and p ~= "" and not seen[p] then
            seen[p] = true
            list[#list + 1] = p
        end
    end

    -- Prefer an editable particles.txt sitting next to this module.
    if particles_dir then
        local f = io.open(particles_dir .. "/particles.txt", "r")
        if f then
            for line in f:lines() do add(line) end
            f:close()
        end
    end

    -- Fall back to the built-in defaults when no file was found.
    if #list == 0 then
        for _, p in ipairs(PARTICLE_DEFAULTS) do add(p) end
    end

    -- Longest suffix first, so we strip the maximal particle on each pass.
    -- All entries are hiragana (3 bytes/char), so byte length ordering matches
    -- character length ordering.
    table.sort(list, function(a, b) return #a > #b end)

    particles_sorted = list
    logger.info("MokuroReader: loaded", #list, "lookup particles",
        particles_dir and ("(dir: " .. particles_dir .. ")") or "(no plugin dir)")
    return list
end

-- Strip the longest matching trailing particle, keeping at least one CJK
-- character (3 bytes) in front of it. Returns nil if nothing matched.
function M.strip_trailing_particle(word)
    if not word or word == "" then return nil end
    for _, p in ipairs(load_particles()) do
        if #word - #p >= 3 and word:sub(-#p) == p then
            return word:sub(1, #word - #p)
        end
    end
    return nil
end

-- Split full_text around the first occurrence of selected_text (both cleaned of
-- CJK spaces first). Returns prev_context, next_context, always as strings.
function M.calculateContext(full_text, selected_text)
    if not full_text or not selected_text then
        return "", ""
    end

    local clean_full = M.strip_cjk_spaces(full_text)
    local clean_selected = M.strip_cjk_spaces(selected_text)

    if not clean_full or clean_full == "" or not clean_selected or clean_selected == "" then
        return "", ""
    end

    local start_pos, end_pos = clean_full:find(clean_selected, 1, true)
    if not start_pos then
        return "", ""
    end

    local prev_context = start_pos > 1 and clean_full:sub(1, start_pos - 1) or ""
    local next_context = end_pos < #clean_full and clean_full:sub(end_pos + 1) or ""
    return prev_context, next_context
end

-- Literal (non-pattern) substring search; returns start,end or nil.
function M.plain_find(haystack, needle)
    if not haystack or not needle or needle == "" then
        return nil, nil
    end
    return haystack:find(needle, 1, true)
end

return M
