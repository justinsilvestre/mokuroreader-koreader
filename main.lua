--[[
    Mokuro Reader Plugin for KOReader - VERSION 7
    Using ScrollHtmlWidget with CJK space cleanup for Japanese support
    + Dual page mode support
    + Sentence mining support for VocabBuilder and Anki plugins
]]--

local logger = require("logger")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local TextViewer = require("ui/widget/textviewer")
local util = require("util")
local _ = require("gettext")
-- G_reader_settings is a global variable, no need to require it

logger.info("MokuroReader: Loading plugin module...")

local MokuroParser = require("mokuroparser")

local MokuroReader = WidgetContainer:extend{
    name = "Mokuro",  -- Capital M for Anki plugin compatibility (self.ui['Mokuro'])
    is_doc_only = true,
    mokuro_data = nil,
    parser = nil,
    current_page = nil,
    enabled = true,
    panel_zoom_enabled = true, -- Enable mokuro support in panel zoom
    show_tap_zones_in_panel = true, -- Show visual indicators for tap zones in panel zoom
}

-- begin image helpers

local IMAGE_EXTS = {
    jpg = true,
    jpeg = true,
    png = true,
    webp = true,
}

local function normalize_archive_path(path)
    local s = tostring(path or "")
    s = s:gsub("\\", "/")
    s = s:gsub("^%./", "")
    return s
end

local function basename(path)
    return normalize_archive_path(path):match("([^/]+)$") or path
end

local function image_ext(path)
    return tostring(path or ""):match("%.([%w]+)$")
end

local function is_image_path(path)
    local ext = image_ext(path)
    return ext and IMAGE_EXTS[ext:lower()] or false
end


local function scale_dims(w, h, max_w, max_h)
    local scale = math.min(max_w / w, max_h / h, 1)
    return math.max(1, math.floor(w * scale)), math.max(1, math.floor(h * scale)), scale
end

function MokuroReader:_writeAnkiJpegFromBytes(bytes, target_base)
    local RenderImage = require("ui/renderimage")

    local max_w = 900
    local max_h = 1400
    local quality = 70
    -- max_w = 700
    -- max_h = 1100
    -- quality = 60

    local bb = RenderImage:renderImageData(bytes, #bytes, false)
    if not bb then
        logger.warn("MokuroReader: could not render image data for Anki JPEG")
        return nil
    end

    local src_w = bb:getWidth()
    local src_h = bb:getHeight()
    local dst_w, dst_h, scale = scale_dims(src_w, src_h, max_w, max_h)

    local out_bb = bb
    if scale < 1 then
        out_bb = RenderImage:scaleBlitBuffer(bb, dst_w, dst_h)
        -- scaleBlitBuffer frees bb by default when it actually scales.
    end

    local target_path = target_base .. ".jpg"

    local ok, err = pcall(function()
        out_bb:writeJPG(target_path, quality)
    end)

    if out_bb and out_bb.free then
        out_bb:free()
    end

    if not ok then
        logger.warn("MokuroReader: writeJPG failed:", err)
        return nil
    end

    return target_path
end

local function clamp(v, min_v, max_v)
    v = tonumber(v)
    if not v then return min_v end
    if v < min_v then return min_v end
    if v > max_v then return max_v end
    return v
end

local ANKI_FRAME_STYLE = {
    -- Frame color.
    r = 0xFF,
    g = 0xFF,
    b = 0x00,
    a = 0x88,

    -- Thickness as a fraction of the shorter image side.
    -- 0.012 = 1.2%; for a 1600px-tall page, this gives ~19px.
    thickness_ratio = 0.012,
    thickness_min = 12,
    thickness_max = 36,

    -- Padding expands the Mokuro textbox before drawing the frame.
    -- This keeps the frame away from the text.
    padding_ratio = 0.018,
    padding_min = 18,
    padding_max = 56,

    -- Rounded-corner radius as a fraction of the shorter image side.
    -- Set radius_ratio = 0 to force square corners.
    radius_ratio = 0.018,
    radius_min = 18,
    radius_max = 60,

    -- JPEG quality for the final image.
    jpg_quality = 88,
}


local function round(n)
    return math.floor(n + 0.5)
end

local function clamp(v, min_v, max_v)
    v = tonumber(v)
    if not v then return min_v end
    if v < min_v then return min_v end
    if v > max_v then return max_v end
    return v
end

local function adaptive_px(short_side, ratio, min_px, max_px)
    return clamp(round(short_side * ratio), min_px, max_px)
end

local function clamp_rect(x, y, w, h, max_w, max_h)
    x = clamp(round(x), 0, max_w - 1)
    y = clamp(round(y), 0, max_h - 1)
    w = clamp(round(w), 1, max_w - x)
    h = clamp(round(h), 1, max_h - y)
    return x, y, w, h
end

local function point_in_rounded_rect(px, py, x, y, w, h, r)
    -- Rectangle with square corners.
    if r <= 0 then
        return px >= x and px < x + w and py >= y and py < y + h
    end

    local right = x + w - 1
    local bottom = y + h - 1

    if px < x or px > right or py < y or py > bottom then
        return false
    end

    -- Central vertical/horizontal bands are always inside.
    if px >= x + r and px <= right - r then
        return true
    end

    if py >= y + r and py <= bottom - r then
        return true
    end

    -- Corner circles.
    local cx
    if px < x + r then
        cx = x + r
    else
        cx = right - r
    end

    local cy
    if py < y + r then
        cy = y + r
    else
        cy = bottom - r
    end

    local dx = px - cx
    local dy = py - cy

    return dx * dx + dy * dy <= r * r
end

local function paintRoundedBorderBlend(bb, x, y, w, h, border, radius, color)
    if not bb or w <= 0 or h <= 0 or border <= 0 then
        return
    end

    radius = math.max(0, math.floor(radius or 0))
    border = math.max(1, math.floor(border or 1))

    -- Radius cannot exceed half the rectangle.
    radius = math.min(radius, math.floor(math.min(w, h) / 2))

    local inner_x = x + border
    local inner_y = y + border
    local inner_w = w - 2 * border
    local inner_h = h - 2 * border
    local inner_r = math.max(0, radius - border)

    local has_inner = inner_w > 0 and inner_h > 0

    for py = y, y + h - 1 do
        for px = x, x + w - 1 do
            local in_outer = point_in_rounded_rect(px, py, x, y, w, h, radius)

            if in_outer then
                local in_inner = false

                if has_inner then
                    in_inner = point_in_rounded_rect(
                        px,
                        py,
                        inner_x,
                        inner_y,
                        inner_w,
                        inner_h,
                        inner_r
                    )
                end

                if not in_inner then
                    bb:setPixelBlend(px, py, color)
                end
            end
        end
    end
end

function MokuroReader:_writeFramedAnkiImage(bytes, target_base, ctx)
    local RenderImage = require("ui/renderimage")
    local Blitbuffer = require("ffi/blitbuffer")

    if not ctx or not ctx.page_data or not ctx.block or not ctx.block.box then
        logger.warn("MokuroReader:_writeFramedAnkiImage: missing ctx/page_data/block/box")
        return nil
    end

    local page_data = ctx.page_data
    local box = ctx.block.box

    local img_w = tonumber(page_data.img_width)
    local img_h = tonumber(page_data.img_height)

    if not img_w or not img_h or img_w <= 0 or img_h <= 0 then
        logger.warn(
            "MokuroReader:_writeFramedAnkiImage: invalid Mokuro image dimensions:",
            tostring(page_data.img_width),
            tostring(page_data.img_height)
        )
        return nil
    end

    local bb = RenderImage:renderImageData(bytes, #bytes, false)
    if not bb then
        logger.warn("MokuroReader:_writeFramedAnkiImage: renderImageData failed")
        return nil
    end

    local out_w = bb:getWidth()
    local out_h = bb:getHeight()
    local short_side = math.min(out_w, out_h)

    -- Force RGB32 so the frame can be yellow even if the source page decodes
    -- as grayscale.
    local rgb_bb = Blitbuffer.new(out_w, out_h, Blitbuffer.TYPE_BBRGB32)
    rgb_bb:blitFrom(bb)
    bb:free()

    -- Convert Mokuro coordinates to decoded BlitBuffer coordinates.
    local sx = out_w / img_w
    local sy = out_h / img_h

    local x1 = tonumber(box[1]) * sx
    local y1 = tonumber(box[2]) * sy
    local x2 = tonumber(box[3]) * sx
    local y2 = tonumber(box[4]) * sy

    if not x1 or not y1 or not x2 or not y2 then
        logger.warn("MokuroReader:_writeFramedAnkiImage: invalid box coordinates")
        rgb_bb:free()
        return nil
    end

    -- Adaptive visual parameters.
    local style = ANKI_FRAME_STYLE

    local border = adaptive_px(
        short_side,
        style.thickness_ratio,
        style.thickness_min,
        style.thickness_max
    )

    local padding = adaptive_px(
        short_side,
        style.padding_ratio,
        style.padding_min,
        style.padding_max
    )

    local radius = adaptive_px(
        short_side,
        style.radius_ratio,
        style.radius_min,
        style.radius_max
    )

    -- Expand the frame outward so it is not too tight around the text.
    local frame_x = x1 - padding
    local frame_y = y1 - padding
    local frame_w = (x2 - x1) + 2 * padding
    local frame_h = (y2 - y1) + 2 * padding

    frame_x, frame_y, frame_w, frame_h = clamp_rect(
        frame_x,
        frame_y,
        frame_w,
        frame_h,
        out_w,
        out_h
    )

    -- Radius must fit inside the frame. Keep it slightly conservative.
    radius = clamp(radius, 0, math.floor(math.min(frame_w, frame_h) / 2))

    local yellow = Blitbuffer.ColorRGB32(
        style.r,
        style.g,
        style.b,
        style.a
    )


    -- Rounded border if radius > 0. Square border if radius == 0.
    --
    -- paintBorderRGB32 signature:
    --   x, y, w, h, border_width, color, radius, anti_alias

    local ok_draw, draw_err = pcall(function()
        paintRoundedBorderBlend(
            rgb_bb,
            frame_x,
            frame_y,
            frame_w,
            frame_h,
            border,
            radius,
            yellow
        )
    end)

    if not ok_draw then
        logger.warn(
            "MokuroReader:_writeFramedAnkiImage: blended rounded border failed:",
            tostring(draw_err)
        )
    end

    -- Fallback: square border, in case rounded RGB borders behave badly on a
    -- particular KOReader build.
    if not ok_draw then
        logger.warn(
            "MokuroReader:_writeFramedAnkiImage: rounded border failed; falling back:",
            tostring(draw_err)
        )

        pcall(function()
            rgb_bb:paintBorderRGB32(
                frame_x,
                frame_y,
                frame_w,
                frame_h,
                border,
                yellow,
                0,
                0
            )
        end)
    end

    local target_path = target_base .. "_framed.jpg"

    local ok_write, write_err = pcall(function()
        rgb_bb:writeJPG(target_path, style.jpg_quality)
    end)

    rgb_bb:free()

    if not ok_write then
        logger.warn("MokuroReader:_writeFramedAnkiImage: writeJPG failed:", tostring(write_err))
        return nil
    end

    return target_path
end

-- end image helpers

function MokuroReader:init()
    logger.info("MokuroReader: init() called")

    -- Explicit compatibility handle for anki.koplugin.
    self.ui["Mokuro"] = self

    self.ui.menu:registerToMainMenu(self)
    self.parser = MokuroParser:new()

    logger.info("MokuroReader: Parser created")

    -- Hook into document ready
    self.onReaderReady = function()
        logger.info("MokuroReader: onReaderReady triggered")
        UIManager:scheduleIn(1, function()
            self:checkAndLoadMokuro()
        end)
    end
    
    logger.info("MokuroReader: init() complete")
end

function MokuroReader:registerTouchZones()
    logger.info("MokuroReader: Registering touch zones")
    
    self.ui:registerTouchZones({
        {
            id = "mokuro_tap",
            ges = "tap",
            screen_zone = {
                ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1,
            },
            overrides = {
                "tap_forward",
                "tap_backward",
            },
            handler = function(ges)
                return self:onMokuroTap(ges)
            end
        },
    })
    
    logger.info("MokuroReader: Touch zones registered!")
end

function MokuroReader:checkAndLoadMokuro()
    logger.info("MokuroReader: checkAndLoadMokuro() called")
    
    if not self.ui.document or not self.ui.document.file then
        logger.dbg("MokuroReader: No document file")
        return
    end
    
    local file_path = self.ui.document.file
    local ext = file_path:match("^.+%.([^.]+)$")
    
    if not ext or (ext:lower() ~= "cbz" and ext:lower() ~= "zip") then
        logger.dbg("MokuroReader: Not a CBZ file")
        return
    end
    
    logger.info("MokuroReader: CBZ detected, loading mokuro data")
    
    local success = self:loadMokuroData()
    
    if success then
        UIManager:show(InfoMessage:new{
            text = string.format(_("Mokuro: Loaded %d pages with OCR!"), #self.mokuro_data.pages),
            timeout = 5,
        })
        
        -- NOW register touch zones after data is loaded
        self:registerTouchZones()

        -- Hook into panel zoom if available
        self:hookPanelZoom()

        -- Strip CJK spaces from selections made inside KOReader's dictionary
        -- popup (DictQuickLookup), which otherwise re-looks-up "全 体 象".
        self:hookDictionaryCjkCleanup()

        -- Retry failed lookups with trailing grammatical particles stripped.
        self:hookDictionaryParticleFallback()
    else
        logger.dbg("MokuroReader: No mokuro data in this CBZ")
    end
end

function MokuroReader:loadMokuroData()
    local file_path = self.ui.document.file
    logger.info("MokuroReader: loadMokuroData from:", file_path)
    
    -- Use KOReader's archiver module (supports all compression types)
    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()
    
    -- Open the CBZ archive
    if not reader:open(file_path) then
        logger.warn("MokuroReader: Could not open CBZ:", reader.err or "unknown error")
        return false
    end
    
    -- Find the .mokuro file
    local mokuro_entry = nil
    for entry in reader:iterate() do
        if entry.path:match("%.mokuro$") and entry.mode == "file" then
            mokuro_entry = entry
            logger.info("MokuroReader: Found mokuro file:", entry.path)
            break
        end
    end
    
    if not mokuro_entry then
        logger.warn("MokuroReader: No .mokuro file found in CBZ")
        reader:close()
        return false
    end
    
    -- Read the .mokuro file content
    local content = reader:extractToMemory(mokuro_entry.path)
    reader:close()
    
    if not content or content == "" then
        logger.warn("MokuroReader: Could not read .mokuro file content")
        return false
    end
    
    -- Parse the JSON content
    self.mokuro_data = self.parser:parse(content)
    
    if self.mokuro_data then
        logger.info("MokuroReader: Loaded", #self.mokuro_data.pages, "pages")
        return true
    end
    
    return false
end

-- Function to remove spaces between CJK characters (like the patch)
local function strip_cjk_spaces(s)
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
-- to this file when present, with PARTICLE_DEFAULTS below as a fallback.

local PARTICLE_DEFAULTS = {
    "だ", "じゃ", "だよ", "だね", "だぞ", "だぜ", "だわ", "は", "が", "を",
    "に", "へ", "で", "と", "も", "か", "や", "の", "ね", "よ", "な", "ぞ",
    "さ", "わ", "ぜ", "にも", "でも", "から", "まで", "では", "には", "とも",
    "など", "のに", "ので", "けど", "だけ", "しか", "さえ", "ほど", "って",
    "より", "がね", "かな", "かも", "のね", "のよ", "ばかり", "だって",
    "なんて", "くらい", "ぐらい", "として", "による",
}

local _particles_sorted = nil

local function _get_plugin_dir()
    local src = debug.getinfo(1, "S").source
    -- source looks like "@/path/to/mokuroreader.koplugin/main.lua"
    return src and src:match("^@(.*)[/\\][^/\\]+$") or nil
end

local function _load_particles()
    if _particles_sorted then return _particles_sorted end

    local list, seen = {}, {}
    local function add(p)
        p = p and p:gsub("%s+", "")  -- drop CR/LF/spaces
        if p and p ~= "" and not seen[p] then
            seen[p] = true
            list[#list + 1] = p
        end
    end

    -- Prefer an editable particles.txt sitting next to this plugin file.
    local dir = _get_plugin_dir()
    if dir then
        local f = io.open(dir .. "/particles.txt", "r")
        if f then
            for line in f:lines() do add(line) end
            f:close()
        end
    end

    -- Fall back to (or top up from) the built-in defaults.
    if #list == 0 then
        for _, p in ipairs(PARTICLE_DEFAULTS) do add(p) end
    end

    -- Longest suffix first, so we strip the maximal particle on each pass.
    -- All entries are hiragana (3 bytes/char), so byte length ordering matches
    -- character length ordering.
    table.sort(list, function(a, b) return #a > #b end)

    _particles_sorted = list
    logger.info("MokuroReader: loaded", #list, "lookup particles",
        dir and ("(dir: " .. dir .. ")") or "(no plugin dir)")
    return list
end

-- Strip the longest matching trailing particle, keeping at least one CJK
-- character (3 bytes) in front of it. Returns nil if nothing matched.
local function strip_trailing_particle(word)
    if not word or word == "" then return nil end
    for _, p in ipairs(_load_particles()) do
        if #word - #p >= 3 and word:sub(-#p) == p then
            return word:sub(1, #word - #p)
        end
    end
    return nil
end

--[[
    Monkey-patch KOReader's ReaderDictionary:cleanSelection so that any
    dictionary/Wikipedia lookup (including text selected INSIDE the dictionary
    popup, which never passes through this plugin's own popup) has spaces
    between CJK characters removed. KOReader core only converts NBSP->space and
    trims the ends; it never strips inter-CJK spaces, so selecting "全体象" in
    the definition re-looks-up "全 体 象".
]]--
function MokuroReader:hookDictionaryCjkCleanup()
    local ok, ReaderDictionary = pcall(require, "apps/reader/modules/readerdictionary")
    if not ok or not ReaderDictionary then
        logger.warn("MokuroReader: could not require ReaderDictionary for CJK cleanup hook")
        return
    end

    if ReaderDictionary._mokuro_cjk_cleanup_hooked then
        return
    end

    local orig_cleanSelection = ReaderDictionary.cleanSelection
    ReaderDictionary.cleanSelection = function(rd_self, text, is_sane)
        local before = orig_cleanSelection(rd_self, text, is_sane)
        local after = strip_cjk_spaces(before)
        if before ~= after then
            logger.dbg("MokuroReader: dict cleanSelection stripped CJK spaces:",
                "[" .. tostring(before) .. "] -> [" .. tostring(after) .. "]")
        end
        return after
    end

    ReaderDictionary._mokuro_cjk_cleanup_hooked = true
    logger.info("MokuroReader: ReaderDictionary CJK cleanup hooked")
end

--[[
    Monkey-patch KOReader's ReaderDictionary:startSdcv so that a lookup which
    returns no results is retried with a trailing grammatical particle removed.
    startSdcv() returns the results array (a no-result is results[1].no_result),
    and runs *before* the dictionary window is shown, so we can swap in the
    successful results transparently. Successful lookups incur no extra work.
]]--
function MokuroReader:hookDictionaryParticleFallback()
    local ok, ReaderDictionary = pcall(require, "apps/reader/modules/readerdictionary")
    if not ok or not ReaderDictionary then
        logger.warn("MokuroReader: could not require ReaderDictionary for particle fallback")
        return
    end

    if ReaderDictionary._mokuro_particle_fallback_hooked then
        return
    end

    local function failed(r)
        -- A genuine "no results" (not a user-cancelled lookup).
        return r and r[1] and r[1].no_result and not r[1].lookup_cancelled
    end

    local orig_startSdcv = ReaderDictionary.startSdcv
    ReaderDictionary.startSdcv = function(rd_self, word, dict_names, fuzzy_search)
        local results = orig_startSdcv(rd_self, word, dict_names, fuzzy_search)
        if not failed(results) then
            return results
        end

        -- Retry, stripping trailing particles one at a time (longest first).
        -- Bounded so a pathological string can't loop forever.
        local candidate = word
        for _ = 1, 4 do
            local stripped = strip_trailing_particle(candidate)
            if not stripped then break end
            local retry = orig_startSdcv(rd_self, stripped, dict_names, fuzzy_search)
            if not failed(retry) then
                logger.info("MokuroReader: particle fallback lookup", word, "->", stripped)
                return retry
            end
            candidate = stripped
        end

        return results  -- give back the original no-result
    end

    ReaderDictionary._mokuro_particle_fallback_hooked = true
    logger.info("MokuroReader: ReaderDictionary particle fallback hooked")
end

--[[
    Calculate context from full block text and selected word
    Returns prev_context, next_context (always strings, never nil)
]]--
local function calculateContext(full_text, selected_text)
    if not full_text or not selected_text then
        return "", ""
    end
    
    -- Clean both texts for comparison (remove CJK spaces)
    local clean_full = strip_cjk_spaces(full_text)
    local clean_selected = strip_cjk_spaces(selected_text)
    
    if not clean_full or clean_full == "" or not clean_selected or clean_selected == "" then
        return "", ""
    end
    
    -- Find the selected text in the full text
    local start_pos, end_pos = clean_full:find(clean_selected, 1, true)
    
    if start_pos then
        local prev_context = ""
        local next_context = ""
        
        if start_pos > 1 then
            prev_context = clean_full:sub(1, start_pos - 1)
        end
        
        if end_pos < #clean_full then
            next_context = clean_full:sub(end_pos + 1)
        end
        
        logger.info("MokuroReader: calculated context")
        logger.info("  prev_context:", prev_context)
        logger.info("  next_context:", next_context)
        
        return prev_context, next_context
    end
    
    logger.warn("MokuroReader: could not find selected text in block, returning empty context")
    return "", ""
end

function MokuroReader:onMokuroTap(ges)
    logger.info("MokuroReader: ✓✓✓ TAP DETECTED! ✓✓✓")
    
    if not self.mokuro_data or not self.enabled then
        logger.dbg("MokuroReader: Not active, passing through")
        return false
    end
    
    local page_no = self.ui:getCurrentPage()
    local tap_x, tap_y = ges.pos.x, ges.pos.y
    
    -- Check if we're in dual page mode (comicreader plugin)
    local is_dual_page = self.ui.paging and self.ui.paging.isDualPageEnabled and self.ui.paging:isDualPageEnabled()
    
    if is_dual_page and self.ui.view and self.ui.view.getDualPagePosition then
        -- Use comicreader's dual page position calculation
        local dual_pos = self.ui.view:getDualPagePosition(ges.pos)
        page_no = dual_pos.page
        -- dual_pos.x and dual_pos.y are already in page coordinates (unscaled)
        -- We'll pass this info to findBlockAtPosition
        logger.info("MokuroReader: Dual page mode - Page:", page_no, "Pos:", dual_pos.x, dual_pos.y, "Zoom:", dual_pos.zoom)
        
        -- Store dual page info for findBlockAtPosition
        self._dual_page_info = dual_pos
    else
        self._dual_page_info = nil
    end
    
    logger.info("MokuroReader: Current page:", page_no, "Tap at:", tap_x, tap_y)
    
    -- Get page data
    local page_data = self.parser:getPageData(self.mokuro_data, page_no)
    if not page_data or not page_data.blocks or #page_data.blocks == 0 then
        logger.dbg("MokuroReader: No text blocks on this page")
        return false
    end

    logger.info("MokuroReader: Page has", #page_data.blocks, "text blocks, checking tap position")

    -- Find which block was tapped
    local tapped_block = self:findBlockAtPosition(page_data, ges.pos)

    if not tapped_block then
        logger.dbg("MokuroReader: Tap not on any text block")
        return false  -- Let page turning work
    end

    -- Store Anki context so screenshot / sentence-mining knows the tapped block
    self._anki_context = {
        page_no = page_no,
        page_data = page_data,
        block = tapped_block,
    }

    logger.warn(
        "MokuroReader: stored Anki context page:",
        page_no,
        "img_path:",
        page_data.img_path,
        "box:",
        tapped_block.box and table.concat(tapped_block.box, ",")
    )
    
    -- Show the popup for this block
    return self:showMokuroPopup(tapped_block)
end

function MokuroReader:showMokuroPopup(block)
    -- Get the text from the block
    local block_text = self.parser:getBlockText(block)
    
    if not block_text or block_text == "" then
        logger.warn("MokuroReader: Block has no text")
        return false
    end
    
    return self:showMokuroPopupWithText(block, block_text)
end

function MokuroReader:showMokuroPopupWithText(block, block_text)
    logger.info("MokuroReader: Showing text popup for block:", block_text)
    
    -- CRITICAL: Capture self references before creating callbacks
    -- Inside callbacks, 'self' will be mokuro_popup, not MokuroReader!
    local ui = self.ui
    local reader = self  -- Capture MokuroReader instance
    local captured_block = block  -- Capture the block for later use
    local captured_block_text = block_text  -- Also capture the text
    local mokuro_popup  -- Forward declaration, will be set below
    
    -- Use ScrollTextWidget like DictQuickLookup does - it handles everything internally
    local ScrollTextWidget = require("ui/widget/scrolltextwidget")
    local BottomContainer = require("ui/widget/container/bottomcontainer")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local Size = require("ui/size")
    local Blitbuffer = require("ffi/blitbuffer")
    local GestureRange = require("ui/gesturerange")
    local Geom = require("ui/geometry")
    local Device = require("device")
    local Screen = Device.screen
    local Event = require("ui/event")
    local Font = require("ui/font")
    
    -- Get user's preferred font size (default 48 for easy selection)
    local font_size = G_reader_settings:readSetting("mokuro_font_size") or 48
    
    -- Calculate dimensions (bottom 1/3 of screen like footnotes)
    local width = Screen:getWidth()
    local height = math.floor(Screen:getHeight() * 1/3)
    
    local padding = Size.padding.large
    local content_width = width - 2 * padding
    local content_height = height - 2 * padding
    
    -- Get font face
    local face = Font:getFace("cfont", font_size)
    
    -- Create the popup container first (we need it as parent for text_widget)
    mokuro_popup = InputContainer:new{
        modal = false,  -- Non-modal so dictionary can open on top
    }
    self.mokuro_popup = mokuro_popup  -- Keep reference in MokuroReader too
    
    -- Create ScrollTextWidget (like DictQuickLookup does)
    -- ScrollTextWidget wraps TextBoxWidget internally and handles scrolling
    -- CRITICAL: dialog must point to the popup itself for proper event handling!
    -- Add padding spaces at the start to make first character selectable
    local padded_text = "  " .. block_text  -- Two spaces for easy tap on first char
    local text_widget = ScrollTextWidget:new{
        text = padded_text,
        face = face,
        width = content_width,
        height = content_height,
        dialog = mokuro_popup,  -- CRITICAL: parent is the popup
        justified = false,  -- CRITICAL: no justification for better CJK selection
        para_direction_rtl = false,
        auto_para_direction = false,
        alignment = "left",
        highlight_text_selection = true,  -- Enable text selection highlighting
    }
    
    -- Wrap in frame
    local frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = Size.border.window,
        padding = padding,
        margin = 0,
        text_widget,
    }
    
    -- Put in bottom container
    local bottom_container = BottomContainer:new{
        dimen = Screen:getSize(),
        frame,
    }
    
    -- Add the bottom_container to the popup we created earlier
    mokuro_popup[1] = bottom_container
    
    if Device:isTouchDevice() then
        local range = Geom:new{
            x = 0, y = 0,
            w = Screen:getWidth(),
            h = Screen:getHeight(),
        }
        
        local hold_pan_rate = G_reader_settings:readSetting("hold_pan_rate")
        if not hold_pan_rate then
            hold_pan_rate = Screen.low_pan_rate and 5.0 or 30.0
        end
        
        self.mokuro_popup.ges_events = {
            -- Tap outside to close
            TapClose = {
                GestureRange:new{
                    ges = "tap",
                    range = Geom:new{
                        x = 0, y = 0,
                        w = Screen:getWidth(),
                        h = Screen:getHeight(),
                    },
                },
            },
            -- All three Hold events are needed for text selection to work with TextBoxWidget!
            HoldStartText = {
                GestureRange:new{
                    ges = "hold",
                    range = range,
                },
            },
            HoldPanText = {
                GestureRange:new{
                    ges = "hold_pan",
                    range = range,
                    rate = hold_pan_rate,
                },
            },
            HoldReleaseText = {
                GestureRange:new{
                    ges = "hold_release",
                    range = range,
                },
            },
        }
        
        -- Connect gestures to the internal TextBoxWidget of ScrollTextWidget (like DictQuickLookup does)
        -- CRITICAL: ScrollTextWidget.text_widget is the internal TextBoxWidget that has the onHold methods!
        function self.mokuro_popup:onHoldStartText(_, ges)
            return text_widget.text_widget:onHoldStartText(_, ges)
        end
        
        function self.mokuro_popup:onHoldPanText(_, ges)
            return text_widget.text_widget:onHoldPanText(_, ges)
        end
        
        function self.mokuro_popup:onHoldReleaseText(_, ges)
            -- CRITICAL: callback is the FIRST parameter, ges is the second!
            return text_widget.text_widget:onHoldReleaseText(function(selected_text, hold_duration)
                if selected_text and selected_text ~= "" then
                    -- CRITICAL: Clean up CJK spaces before dictionary lookup!
                    local cleaned_text = strip_cjk_spaces(selected_text)

                    logger.info("MokuroReader: Selected text:", selected_text)
                    logger.info("MokuroReader: Cleaned text:", cleaned_text)
                    logger.info("MokuroReader: Block text:", block_text)
                    
                    -- Calculate context (block_text is captured in this closure)
                    local prev_context, next_context = calculateContext(block_text, cleaned_text)

                    -- Store selection so get_selection() can return it to the Anki plugin
                    reader.last_selection = {
                        text = cleaned_text,
                        block_text = strip_cjk_spaces(block_text),
                        prev = prev_context or "",
                        next = next_context or "",
                    }

                    -- Set ui.highlight.selected_text for VocabBuilder's "highlight" field
                    if ui.highlight then
                        ui.highlight.selected_text = {
                            text = cleaned_text,
                        }
                        
                        -- Inject our context into the highlight module
                        -- VocabBuilder calls ui.highlight:getSelectedWordContext(15) to get context
                        ui.highlight.getSelectedWordContext = function(self_highlight, nb_words)
                            logger.info("MokuroReader: getSelectedWordContext called, returning mokuro context")
                            return prev_context or "", next_context or ""
                        end
                    end

                    
                    
                    -- DON'T close the popup - let the dictionary open on top of it
                    -- The popup stays underneath, like with footnotes
                    
                    -- Trigger dictionary lookup
                    local lookup_target = hold_duration < require("ui/time").s(3) and "LookupWord" or "LookupWikipedia"
                    ui:handleEvent(
                        Event:new(lookup_target, cleaned_text)
                    )
                    
                    -- No need to reopen - the popup never closed!
                end
            end, ges)
        end
    end
    
    function self.mokuro_popup:onTapClose()
        reader.last_selection = nil
        UIManager:close(mokuro_popup)
        return true
    end
    
    UIManager:show(mokuro_popup)
    
    return true  -- Consume the tap
end

function MokuroReader:findBlockAtPosition(page_data, tap_pos)
    -- Get screen dimensions
    local Screen = require("device").screen
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    
    -- Get image dimensions from mokuro
    local img_w = page_data.img_width
    local img_h = page_data.img_height
    
    local scale, offset_x, offset_y
    
    -- Check if we have dual page info from onMokuroTap
    if self._dual_page_info then
        -- Dual page mode: coordinates are already in page space (unscaled)
        -- We just need to convert from page coordinates to mokuro image coordinates
        local dual_pos = self._dual_page_info
        
        -- In dual page mode, getDualPagePosition returns coordinates relative to the page
        -- These are already divided by zoom, so they're in document coordinates
        -- We need to map these to mokuro image coordinates
        
        -- The page is scaled to fit, so we need to calculate how the mokuro image
        -- maps to the document page coordinates
        -- dual_pos.x and dual_pos.y are in document page coordinates (pixels)
        
        -- Get the actual page dimensions that were rendered
        local page_w, page_h
        if self.ui.view.page_states and #self.ui.view.page_states > 0 then
            -- Find the state for our page
            for _, state in ipairs(self.ui.view.page_states) do
                if state.page == dual_pos.page then
                    -- state.dimen is the scaled size on screen
                    -- Unscale to get original page dimensions
                    page_w = state.dimen.w / state.zoom
                    page_h = state.dimen.h / state.zoom
                    break
                end
            end
        end
        
        if not page_w then
            -- Fallback: assume page dimensions match image dimensions
            page_w = img_w
            page_h = img_h
        end
        
        -- Now scale from document page coordinates to mokuro image coordinates
        local scale_to_mokuro_x = img_w / page_w
        local scale_to_mokuro_y = img_h / page_h
        
        -- Convert tap position to mokuro coordinates
        local mokuro_x = dual_pos.x * scale_to_mokuro_x
        local mokuro_y = dual_pos.y * scale_to_mokuro_y
        
        logger.dbg(string.format("MokuroReader: Dual page - Page coords (%d,%d) -> Mokuro coords (%d,%d)",
                                dual_pos.x, dual_pos.y, mokuro_x, mokuro_y))
        
        -- Check each block using mokuro coordinates directly
        for i, block in ipairs(page_data.blocks) do
            local box = block.box
            if box and #box >= 4 then
                -- box coordinates are already in mokuro image space
                local x1 = box[1]
                local y1 = box[2]
                local x2 = box[3]
                local y2 = box[4]
                
                -- Check if tap is inside this block
                if mokuro_x >= x1 and mokuro_x <= x2 and
                   mokuro_y >= y1 and mokuro_y <= y2 then
                    logger.info(string.format("MokuroReader: Found block %d at tap position (dual page)", i))
                    return block
                end
            end
        end
        
        logger.dbg("MokuroReader: No block found at tap position (dual page)")
        return nil
    end
    
    -- Single page mode.
    -- Use KOReader's own screen->page transform, which accounts for the current
    -- zoom level AND pan/scroll offset. The previous implementation assumed the
    -- page was always fit-to-screen and centered, so tap zones only lined up in
    -- the "full page" zoom mode and broke under zoom-to-width / manual zoom /
    -- panning.
    local view = self.ui.view
    if view and view.screenToPageTransform then
        -- Pass a fresh table so we never mutate ges.pos.
        local pos = view:screenToPageTransform({ x = tap_pos.x, y = tap_pos.y })
        if not pos then
            logger.dbg("MokuroReader: tap outside any page area")
            return nil
        end

        local pageno = pos.page or self.ui:getCurrentPage()

        -- pos.x/pos.y are in page-native coordinates. Map them to mokuro image
        -- coordinates (these usually match 1:1, but compute the ratio to be safe).
        local page_w, page_h = img_w, img_h
        local ok, native = pcall(function()
            return self.ui.document:getNativePageDimensions(pageno)
        end)
        if ok and native and native.w and native.h and native.w > 0 and native.h > 0 then
            page_w, page_h = native.w, native.h
        end

        local mokuro_x = pos.x * (img_w / page_w)
        local mokuro_y = pos.y * (img_h / page_h)

        logger.dbg(string.format(
            "MokuroReader: tap (%d,%d) -> page %s (%.1f,%.1f) -> mokuro (%.1f,%.1f) zoom %.3f",
            tap_pos.x, tap_pos.y, tostring(pageno), pos.x, pos.y, mokuro_x, mokuro_y, pos.zoom or 0))

        for i, block in ipairs(page_data.blocks) do
            local box = block.box
            if box and #box >= 4 and
               mokuro_x >= box[1] and mokuro_x <= box[3] and
               mokuro_y >= box[2] and mokuro_y <= box[4] then
                logger.info(string.format("MokuroReader: Found block %d at tap position", i))
                return block
            end
        end

        logger.dbg("MokuroReader: No block found at tap position")
        return nil
    end

    -- Fallback for KOReader builds without screenToPageTransform: assume the
    -- image is fit-to-screen and centered (original behaviour).
    local scale_w = screen_w / img_w
    local scale_h = screen_h / img_h
    scale = math.min(scale_w, scale_h)  -- Fit to screen

    -- Calculate offsets (image is centered)
    local scaled_w = img_w * scale
    local scaled_h = img_h * scale
    offset_x = (screen_w - scaled_w) / 2
    offset_y = (screen_h - scaled_h) / 2

    logger.dbg(string.format("MokuroReader: Image %dx%d, Screen %dx%d, Scale %.3f, Offset %d,%d",
                            img_w, img_h, screen_w, screen_h, scale, offset_x, offset_y))

    -- Check each block
    for i, block in ipairs(page_data.blocks) do
        local box = block.box
        if box and #box >= 4 then
            -- Convert mokuro coordinates to screen coordinates
            local x1 = box[1] * scale + offset_x
            local y1 = box[2] * scale + offset_y
            local x2 = box[3] * scale + offset_x
            local y2 = box[4] * scale + offset_y

            -- Check if tap is inside this block
            if tap_pos.x >= x1 and tap_pos.x <= x2 and
               tap_pos.y >= y1 and tap_pos.y <= y2 then
                logger.info(string.format("MokuroReader: Found block %d at tap position", i))
                return block
            end
        end
    end

    logger.dbg("MokuroReader: No block found at tap position")
    return nil
end

-- ============================================
-- PANEL ZOOM SUPPORT
-- ============================================

function MokuroReader:hookPanelZoom()
    if not self.ui.highlight then
        logger.dbg("MokuroReader: No highlight module, skipping panel zoom hook")
        return
    end

    -- Only hook if not already hooked
    if self.ui.highlight._mokuro_panel_zoom_hooked then
        logger.dbg("MokuroReader: Panel zoom already hooked")
        return
    end

    logger.info("MokuroReader: Hooking panel zoom...")

    -- Save original onPanelZoom
    local original_onPanelZoom = self.ui.highlight.onPanelZoom

    -- Create a reference to self for the closure
    local mokuro_reader = self

    -- Replace with our version
    self.ui.highlight.onPanelZoom = function(highlight_self, arg, ges)
        -- Check if mokuro is enabled and we have data
        if not mokuro_reader.enabled or not mokuro_reader.mokuro_data or not mokuro_reader.panel_zoom_enabled then
            -- Fall back to original
            return original_onPanelZoom(highlight_self, arg, ges)
        end

        -- Get panel info
        highlight_self:clear()
        local hold_pos = highlight_self.view:screenToPageTransform(ges.pos)
        if not hold_pos then
            return false
        end

        local rect = highlight_self.ui.document:getPanelFromPage(hold_pos.page, hold_pos)
        if not rect then
            return false
        end

        local image, rotate = highlight_self.ui.document:drawPagePart(hold_pos.page, rect, 0)
        if not image then
            return false
        end

        -- Get mokuro blocks for this panel
        local page_data = mokuro_reader.parser:getPageData(mokuro_reader.mokuro_data, hold_pos.page)
        if not page_data or not page_data.blocks or #page_data.blocks == 0 then
            -- No mokuro data for this page, use original viewer
            logger.dbg("MokuroReader: No mokuro blocks for panel, using standard viewer")
            return original_onPanelZoom(highlight_self, arg, ges)
        end

        -- Filter blocks that are within the panel
        local panel_blocks = mokuro_reader:getBlocksInPanel(page_data, rect, hold_pos.page)

        if #panel_blocks == 0 then
            -- No blocks in this panel, use original viewer
            logger.dbg("MokuroReader: No mokuro blocks in panel, using standard viewer")
            return original_onPanelZoom(highlight_self, arg, ges)
        end

        logger.info("MokuroReader: Found", #panel_blocks, "blocks in panel, showing mokuro panel viewer")

        -- Show our custom panel viewer with mokuro support
        mokuro_reader:showMokuroPanelViewer(image, rotate, rect, page_data, panel_blocks, hold_pos.page)

        return true
    end

    self.ui.highlight._mokuro_panel_zoom_hooked = true
    logger.info("MokuroReader: Panel zoom hooked successfully")
end

function MokuroReader:getBlocksInPanel(page_data, panel_rect, page_no)
    local blocks_in_panel = {}

    -- panel_rect is in NATIVE page coordinates (getPanelFromPage builds its
    -- context with bbox = getNativePageDimensions(page_no) at zoom 1.0).
    -- mokuro blocks are in mokuro image coordinates. Convert panel_rect to
    -- mokuro image coordinates using the SAME page dimensions getPanelFromPage
    -- used, for the SAME page (the previous code used getPageDimensions(1,1,0),
    -- i.e. page 1, which is wrong whenever the tapped page differs in size).

    local img_w = page_data.img_width
    local img_h = page_data.img_height

    local page_w, page_h
    local ok, native = pcall(function()
        return self.ui.document:getNativePageDimensions(page_no or self.ui:getCurrentPage())
    end)
    if ok and native and native.w and native.h and native.w > 0 and native.h > 0 then
        page_w, page_h = native.w, native.h
    else
        local page_dimen = self.ui.document:getPageDimensions(1, 1, 0)
        page_w, page_h = page_dimen.w, page_dimen.h
    end

    -- Scale factor from page to image coordinates
    local scale_x = img_w / page_w
    local scale_y = img_h / page_h

    -- TEMP DEBUG: dump the numbers behind the panel->mokuro conversion.
    do
        local pd1 = self.ui.document:getPageDimensions(1, 1, 0)
        logger.warn(string.format(
            "MokuroReader PANELDBG page %s | mokuro img %dx%d | native %sx%s | getPageDimensions(1,1,0) %sx%s | scale %.4f,%.4f | rect x%s y%s w%s h%s",
            tostring(page_no), img_w, img_h, tostring(page_w), tostring(page_h),
            tostring(pd1 and pd1.w), tostring(pd1 and pd1.h), scale_x, scale_y,
            tostring(panel_rect.x), tostring(panel_rect.y),
            tostring(panel_rect.w), tostring(panel_rect.h)))
    end

    -- Convert panel rect to image coordinates
    local panel_x1 = panel_rect.x * scale_x
    local panel_y1 = panel_rect.y * scale_y
    local panel_x2 = (panel_rect.x + panel_rect.w) * scale_x
    local panel_y2 = (panel_rect.y + panel_rect.h) * scale_y

    logger.dbg(string.format("MokuroReader: Panel in image coords: (%.1f,%.1f)-(%.1f,%.1f)",
                            panel_x1, panel_y1, panel_x2, panel_y2))

    -- Check each block
    for i, block in ipairs(page_data.blocks) do
        local box = block.box
        if box and #box >= 4 then
            local block_x1, block_y1, block_x2, block_y2 = box[1], box[2], box[3], box[4]

            -- Check if block center is inside panel (more lenient than full overlap)
            local block_cx = (block_x1 + block_x2) / 2
            local block_cy = (block_y1 + block_y2) / 2

            if block_cx >= panel_x1 and block_cx <= panel_x2 and
               block_cy >= panel_y1 and block_cy <= panel_y2 then
                -- Store block with adjusted coordinates relative to panel
                table.insert(blocks_in_panel, {
                    block = block,
                    -- Coordinates relative to panel (in image space)
                    rel_x1 = block_x1 - panel_x1,
                    rel_y1 = block_y1 - panel_y1,
                    rel_x2 = block_x2 - panel_x1,
                    rel_y2 = block_y2 - panel_y1,
                    -- Panel dimensions in image space
                    panel_w = panel_x2 - panel_x1,
                    panel_h = panel_y2 - panel_y1,
                })
                logger.dbg(string.format("MokuroReader: Block %d is in panel", i))
            end
        end
    end

    return blocks_in_panel
end

function MokuroReader:showMokuroPanelViewer(image, rotate, panel_rect, page_data, panel_blocks, page_no)
    local ImageViewer = require("ui/widget/imageviewer")
    local Blitbuffer = require("ffi/blitbuffer")

    logger.info("=== PANEL ZOOM DEBUG INFO ===")
    logger.info(string.format("Panel image size: %dx%d", image:getWidth(), image:getHeight()))
    logger.info(string.format("Page data size: %dx%d", page_data.img_width, page_data.img_height))
    logger.info(string.format("Number of blocks in panel: %d", #panel_blocks))

    -- Draw tap zone indicators directly on the image if enabled
    if self.show_tap_zones_in_panel and panel_blocks and #panel_blocks > 0 then
        -- Get image dimensions
        local img_w = image:getWidth()
        local img_h = image:getHeight()

        logger.info(string.format("Drawing indicators on %dx%d image", img_w, img_h))

        -- Draw rectangles for each block
        for i, block_info in ipairs(panel_blocks) do
            -- Calculate position in image coordinates
            local scale_x = img_w / block_info.panel_w
            local scale_y = img_h / block_info.panel_h

            local x = math.floor(block_info.rel_x1 * scale_x)
            local y = math.floor(block_info.rel_y1 * scale_y)
            local w = math.floor((block_info.rel_x2 - block_info.rel_x1) * scale_x)
            local h = math.floor((block_info.rel_y2 - block_info.rel_y1) * scale_y)

            logger.info(string.format("  Drawing at: (%d,%d) size: %dx%d", x, y, w, h))

            -- Draw a border (4 pixels thick for visibility)
            local thickness = 4
            local color = Blitbuffer.COLOR_DARK_GRAY

            -- Top border
            image:paintRect(x, y, w, thickness, color)
            -- Bottom border
            image:paintRect(x, y + h - thickness, w, thickness, color)
            -- Left border
            image:paintRect(x, y, thickness, h, color)
            -- Right border
            image:paintRect(x + w - thickness, y, thickness, h, color)
        end

        logger.info(string.format("MokuroReader: Drew %d tap zone indicators on image", #panel_blocks))
    end

    -- Create the standard ImageViewer
    local imgviewer = ImageViewer:new{
        image = image,
        image_disposable = false,
        with_title_bar = false,
        fullscreen = true,
        rotated = rotate,
    }

    -- Store mokuro data in the viewer
    imgviewer._mokuro_panel_blocks = panel_blocks
    imgviewer._mokuro_reader = self
    imgviewer._mokuro_page_data = page_data
    -- Native pixel size of the panel image we drew the blocks on. Needed to map
    -- a tap back to block coordinates, since ImageViewer/ImageWidget apply their
    -- own scale + pan on top of this image.
    imgviewer._mokuro_panel_img_w = image:getWidth()
    imgviewer._mokuro_panel_img_h = image:getHeight()

    -- Save original onTap if it exists
    local original_onTap = imgviewer.onTap

    -- Add tap handler for mokuro
    imgviewer.onTap = function(viewer_self, arg, ges)
        -- Try to find a mokuro block at tap position
        local block_info = self:findBlockInPanelViewer(viewer_self, ges.pos)

        if block_info then
            -- Store Anki context so screenshot/sentence-mining works from the panel
            self._anki_context = {
                page_no = page_no,
                page_data = page_data,
                block = block_info.block,
            }
            -- Reuse the standard popup (carries selection / Anki context features)
            self:showMokuroPopup(block_info.block)
            return true
        end

        -- No block found, use original behavior (close viewer)
        if original_onTap then
            return original_onTap(viewer_self, arg, ges)
        end
        return false
    end

    UIManager:show(imgviewer)
end

function MokuroReader:findBlockInPanelViewer(viewer, tap_pos)
    local blocks = viewer._mokuro_panel_blocks
    if not blocks then
        return nil
    end

    local iw = viewer._image_wg
    if not iw then
        logger.dbg("MokuroReader: No image widget in viewer")
        return nil
    end

    -- Make sure the widget is rendered so scale_factor / offsets are populated.
    if iw._render then
        pcall(function() iw:_render() end)
    end

    -- iw.dimen is the image widget's viewport on screen (its width/height box),
    -- NOT the rendered image bounds. ImageWidget scales the source image by
    -- scale_factor and pans it via _offset_x/_offset_y inside that box.
    local dimen = iw.dimen
    if not dimen then
        logger.dbg("MokuroReader: No image widget dimen")
        return nil
    end

    -- Tap must be inside the viewport.
    if tap_pos.x < dimen.x or tap_pos.x >= dimen.x + dimen.w or
       tap_pos.y < dimen.y or tap_pos.y >= dimen.y + dimen.h then
        logger.dbg("MokuroReader: Tap outside panel image area")
        return nil
    end

    local P_w = viewer._mokuro_panel_img_w
    local P_h = viewer._mokuro_panel_img_h
    if not P_w or not P_h or P_w <= 0 or P_h <= 0 then
        logger.dbg("MokuroReader: Missing panel image dimensions")
        return nil
    end

    local sf = iw.scale_factor or 1
    if sf == 0 then sf = 1 end  -- 0 means "scale to fit"; resolved during render
    local off_x = iw._offset_x or 0
    local off_y = iw._offset_y or 0

    -- Invert ImageWidget's paint transform:
    --   screen -> scaled-buffer pixel -> source (rotated, unscaled) pixel
    -- paintTo() blits from _bb at (off_x, off_y) to dimen, so:
    local rx = ((tap_pos.x - dimen.x) + off_x) / sf
    local ry = ((tap_pos.y - dimen.y) + off_y) / sf

    -- Undo any auto-rotation (imageviewer_rotate_auto_for_best_fit; off by
    -- default) to recover the pixel in the panel image we drew blocks on.
    -- When rotated, the rendered buffer's width/height are swapped (P_h x P_w).
    local angle = iw.rotation_angle or 0
    local px, py
    if angle == 90 then
        px = ry
        py = (P_h - 1) - rx
    elseif angle == 270 then
        px = (P_w - 1) - ry
        py = rx
    else
        px, py = rx, ry
    end

    if px < 0 or px >= P_w or py < 0 or py >= P_h then
        logger.dbg("MokuroReader: Tap maps outside panel image content")
        return nil
    end

    -- Map panel image pixels -> mokuro panel coordinate space, where the block
    -- rectangles (rel_x1..rel_y2) live.
    for _, block_info in ipairs(blocks) do
        local mokuro_x = px * (block_info.panel_w / P_w)
        local mokuro_y = py * (block_info.panel_h / P_h)

        if mokuro_x >= block_info.rel_x1 and mokuro_x <= block_info.rel_x2 and
           mokuro_y >= block_info.rel_y1 and mokuro_y <= block_info.rel_y2 then
            logger.info("MokuroReader: Found block in panel viewer")
            return block_info
        end
    end

    logger.dbg("MokuroReader: No block found at tap in panel viewer")
    return nil
end

-- begin screenshot functions

function MokuroReader:_findImageEntry(reader, page_data, page_no)
    local wanted = page_data and page_data.img_path
    local wanted_norm = normalize_archive_path(wanted)
    local wanted_base = basename(wanted_norm)

    local images = {}
    local matched = nil

    for entry in reader:iterate() do
        if entry.mode == "file" and is_image_path(entry.path) then
            table.insert(images, entry.path)

            local entry_norm = normalize_archive_path(entry.path)

            if wanted_norm ~= "" and (
                entry_norm == wanted_norm
                or entry_norm:sub(-#wanted_norm) == wanted_norm
                or basename(entry_norm) == wanted_base
            ) then
                matched = entry.path
            end
        end
    end

    if matched then
        return matched
    end

    -- fallback only; img_path should be preferred
    table.sort(images)
    return images[page_no] or images[page_no + 1]
end

function MokuroReader:get_context_picture(target_base)

    if self._anki_context then
        logger.warn(
            "MokuroReader:get_context_picture page_no:",
            self._anki_context.page_no,
            "img_path:",
            self._anki_context.page_data and self._anki_context.page_data.img_path
        )
    end

    local ctx = self._anki_context
    if not ctx or not target_base then
        logger.warn("MokuroReader: No Anki page context for picture")
        return nil
    end

    if not self.ui or not self.ui.document or not self.ui.document.file then
        logger.warn("MokuroReader:get_context_picture: missing self.ui.document.file")
        return nil
    end

    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()

    if not reader:open(self.ui.document.file) then
        logger.warn("MokuroReader: Could not open CBZ for image extraction")
        return nil
    end


    local image_entry = self:_findImageEntry(reader, ctx.page_data, ctx.page_no)

    if not image_entry then
        reader:close()
        logger.warn("MokuroReader: Could not find page image in CBZ")
        return nil
    end

    local bytes = reader:extractToMemory(image_entry)

    reader:close()

    if not bytes or bytes == "" then
        logger.warn("MokuroReader: Could not extract page image:", image_entry)
        return nil
    end

    local ext = (image_ext(image_entry) or "jpg"):lower()
    if ext == "jpeg" then
        ext = "jpg"
    end

    local framed_path = self:_writeFramedAnkiImage(bytes, target_base, ctx)
    if framed_path then
        return framed_path
    end

    local target_path = target_base .. "." .. ext

    local f = io.open(target_path, "wb")
    if not f then
        logger.warn("MokuroReader: Could not write temp image:", target_path)
        return nil
    end

    f:write(bytes)
    f:close()

    return target_path

end

function MokuroReader:get_selection()
    local s = self.last_selection
    if not s then return nil end
    -- Anki's get_word_context bolds the word itself; return the full sentence.
    return s.block_text
end

-- end screenshot functions

local function plain_find(haystack, needle)
    if not haystack or not needle or needle == "" then
        return nil, nil
    end
    return haystack:find(needle, 1, true)
end

function MokuroReader:get_anki_word_context(lookup_word)
    local s = self.last_selection

    if not s then
        logger.warn("MokuroReader:get_anki_word_context: no last_selection")
        return nil
    end

    local full = strip_cjk_spaces(s.block_text or "")
    local selected = strip_cjk_spaces(s.text or "")
    local lookup = strip_cjk_spaces(lookup_word or "")

    if full == "" then
        logger.warn("MokuroReader:get_anki_word_context: empty block_text")
        return nil
    end

    -- Prefer bolding the actual current lookup word if it appears in the text.
    -- This helps when the user edits/refines the dictionary lookup.
    local start_pos, end_pos = plain_find(full, lookup)

    -- Fallback: bold the text originally selected in the Mokuro popup.
    if not start_pos then
        start_pos, end_pos = plain_find(full, selected)
    end

    if start_pos then
        local context = table.concat({
            full:sub(1, start_pos - 1),
            "<b>",
            full:sub(start_pos, end_pos),
            "</b>",
            full:sub(end_pos + 1),
        })

        logger.warn(
            "MokuroReader:get_anki_word_context: built context len:",
            #context
        )

        return context
    end

    -- Last fallback: use prev/selected/next if calculateContext succeeded earlier.
    if selected ~= "" and ((s.prev or "") ~= "" or (s.next or "") ~= "") then
        local context = (s.prev or "") .. "<b>" .. selected .. "</b>" .. (s.next or "")
        logger.warn("MokuroReader:get_anki_word_context: fallback prev/selected/next")
        return context
    end

    -- Final fallback: full textbox without bolding.
    logger.warn(
        "MokuroReader:get_anki_word_context: could not locate lookup/selection in block; returning full block"
    )

    return full
end

function MokuroReader:addToMainMenu(menu_items)
    menu_items.mokuro = {
        text = _("Mokuro Reader"),
        sub_item_table = {
            {
                text = _("Enable Mokuro"),
                checked_func = function()
                    return self.enabled
                end,
                callback = function()
                    self.enabled = not self.enabled
                    UIManager:show(InfoMessage:new{
                        text = self.enabled and _("Mokuro enabled") or _("Mokuro disabled"),
                    })
                end,
            },
            {
                text = _("Enable in Panel Zoom"),
                checked_func = function()
                    return self.panel_zoom_enabled
                end,
                callback = function()
                    self.panel_zoom_enabled = not self.panel_zoom_enabled
                    UIManager:show(InfoMessage:new{
                        text = self.panel_zoom_enabled and _("Mokuro in panel zoom enabled") or _("Mokuro in panel zoom disabled"),
                    })
                end,
            },
            {
                text = _("Show Tap Zones in Panel Zoom"),
                checked_func = function()
                    return self.show_tap_zones_in_panel
                end,
                callback = function()
                    self.show_tap_zones_in_panel = not self.show_tap_zones_in_panel
                    UIManager:show(InfoMessage:new{
                        text = self.show_tap_zones_in_panel and _("Tap zone indicators enabled") or _("Tap zone indicators disabled"),
                    })
                end,
            },
            {
                text = _("Font Size"),
                sub_item_table = {
                    {
                        text = _("Medium (32)"),
                        checked_func = function()
                            return G_reader_settings:readSetting("mokuro_font_size") == 32
                        end,
                        callback = function()
                            G_reader_settings:saveSetting("mokuro_font_size", 32)
                        end,
                    },
                    {
                        text = _("Large (48) - Default"),
                        checked_func = function()
                            local size = G_reader_settings:readSetting("mokuro_font_size")
                            return size == 48 or size == nil  -- Default
                        end,
                        callback = function()
                            G_reader_settings:saveSetting("mokuro_font_size", 48)
                        end,
                    },
                    {
                        text = _("Extra Large (64)"),
                        checked_func = function()
                            return G_reader_settings:readSetting("mokuro_font_size") == 64
                        end,
                        callback = function()
                            G_reader_settings:saveSetting("mokuro_font_size", 64)
                        end,
                    },
                    {
                        text = _("Huge (80)"),
                        checked_func = function()
                            return G_reader_settings:readSetting("mokuro_font_size") == 80
                        end,
                        callback = function()
                            G_reader_settings:saveSetting("mokuro_font_size", 80)
                        end,
                    },
                },
            },
            {
                text = _("Status"),
                callback = function()
                    local msg = self.mokuro_data and 
                        string.format(_("Loaded: %d pages"), #self.mokuro_data.pages) or
                        _("No mokuro data loaded")
                    UIManager:show(InfoMessage:new{
                        text = msg,
                    })
                end,
            },
            {
                text = _("About"),
                keep_menu_open = true,
                callback = function()
                    UIManager:show(InfoMessage:new{
                        text = _([[Mokuro Reader adds support for manga processed with mokuro OCR.

Tap on text bubbles to see the OCR'd text in a popup at the bottom.

Hold and drag your finger to select text, then release to look it up in your dictionaries.
For Japanese: Spaces between characters are automatically removed for proper dictionary lookup!

NEW: Sentence mining support! When you add words to VocabBuilder, the surrounding text from the bubble is saved as context.

Font size can be adjusted in the Mokuro Reader menu.]]),
                        timeout = 10,
                    })
                end,
            },
        },
    }
end

function MokuroReader:onCloseDocument()
    self.mokuro_data = nil
    self.current_page = nil
    if self.mokuro_popup then
        UIManager:close(self.mokuro_popup)
        self.mokuro_popup = nil
    end
end

logger.info("MokuroReader: Module loaded successfully")

return MokuroReader

