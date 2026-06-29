--[[
    Mokuro Reader Plugin for KOReader

    Adds OCR support for manga processed with mokuro:
      - Tap a text bubble to open a selectable-text popup for dictionary lookup.
      - CJK spaces are stripped so lookups and sentence context are clean.
      - Failed lookups are retried with trailing grammatical particles removed.
      - Dual-page and panel-zoom modes are supported.
      - Sentence-mining context and framed page images are exposed to the
        VocabBuilder and Anki plugins.

    Organization: file-local pure helpers (geometry, text, archive paths) come
    first, followed by the stateful MokuroReader widget methods. Side effects
    (UI, archive I/O, logging, monkey-patching KOReader core) live in the
    methods; the helpers stay pure so they can be reasoned about and tested in
    isolation (see spec/).
]]--

local logger = require("logger")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local MokuroParser = require("mokuroparser")
-- G_reader_settings is a global; no require needed.

-- Pure helper modules (siblings of this file in the plugin folder). Their
-- functions are bound to locals below so call sites stay terse.
local geometry = require("mokuro_geometry")
local mokuro_text = require("mokuro_text")
local paths = require("mokuro_paths")

local clamp = geometry.clamp
local adaptive_px = geometry.adaptive_px
local clamp_rect = geometry.clamp_rect
local point_in_rounded_rect = geometry.point_in_rounded_rect
local block_containing = geometry.block_containing

local strip_cjk_spaces = mokuro_text.strip_cjk_spaces
local strip_trailing_particle = mokuro_text.strip_trailing_particle
local calculateContext = mokuro_text.calculateContext
local plain_find = mokuro_text.plain_find

local normalize_archive_path = paths.normalize_archive_path
local basename = paths.basename
local image_ext = paths.image_ext
local is_image_path = paths.is_image_path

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

-- Popup font size (large by default, for easy CJK character selection).
-- Persisted under this G_reader_settings key; the menu offers FONT_SIZE_OPTIONS.
local FONT_SIZE_SETTING = "mokuro_font_size"
local DEFAULT_FONT_SIZE = 48
local FONT_SIZE_OPTIONS = {
    { size = 32, label = _("Medium (32)") },
    { size = 48, label = _("Large (48) - Default") },
    { size = 64, label = _("Extra Large (64)") },
    { size = 80, label = _("Huge (80)") },
}

-- Build the "Font Size" submenu from FONT_SIZE_OPTIONS. The default option is
-- also shown as selected when no size has been saved yet.
local function build_font_size_menu()
    local items = {}
    for _, opt in ipairs(FONT_SIZE_OPTIONS) do
        items[#items + 1] = {
            text = opt.label,
            checked_func = function()
                local current = G_reader_settings:readSetting(FONT_SIZE_SETTING)
                return current == opt.size
                    or (current == nil and opt.size == DEFAULT_FONT_SIZE)
            end,
            callback = function()
                G_reader_settings:saveSetting(FONT_SIZE_SETTING, opt.size)
            end,
        }
    end
    return items
end

-- ---------------------------------------------------------------------------
-- Anki frame rendering (outlines the tapped block on the exported page image)
-- ---------------------------------------------------------------------------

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

-- ---------------------------------------------------------------------------
-- Plugin lifecycle and mokuro data loading
-- ---------------------------------------------------------------------------

function MokuroReader:init()
    -- Explicit compatibility handle for anki.koplugin.
    self.ui["Mokuro"] = self

    self.ui.menu:registerToMainMenu(self)
    self.parser = MokuroParser:new()

    -- Load mokuro data once the document is ready. The short delay lets the
    -- reader finish opening before we probe the archive.
    self.onReaderReady = function()
        UIManager:scheduleIn(1, function()
            self:checkAndLoadMokuro()
        end)
    end
end

function MokuroReader:registerTouchZones()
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
end

function MokuroReader:checkAndLoadMokuro()
    if not self.ui.document or not self.ui.document.file then
        return
    end

    local file_path = self.ui.document.file
    local ext = file_path:match("^.+%.([^.]+)$")

    if not ext or (ext:lower() ~= "cbz" and ext:lower() ~= "zip") then
        logger.dbg("MokuroReader: not a CBZ file, skipping")
        return
    end

    if not self:loadMokuroData() then
        logger.dbg("MokuroReader: no mokuro data in this CBZ")
        return
    end

    UIManager:show(InfoMessage:new{
        text = string.format(_("Mokuro: Loaded %d pages with OCR!"), #self.mokuro_data.pages),
        timeout = 5,
    })

    -- Touch zones must be registered only once data is loaded, so taps fall
    -- through to normal page-turning on non-mokuro documents.
    self:registerTouchZones()
    self:hookPanelZoom()

    -- Strip CJK spaces from selections made inside KOReader's dictionary popup
    -- (DictQuickLookup), which otherwise re-looks-up "全 体 象".
    self:hookDictionaryCjkCleanup()

    -- Retry failed lookups with trailing grammatical particles stripped.
    self:hookDictionaryParticleFallback()
end

function MokuroReader:loadMokuroData()
    local file_path = self.ui.document.file

    -- KOReader's archiver supports all CBZ/ZIP compression types.
    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()

    if not reader:open(file_path) then
        logger.warn("MokuroReader: could not open CBZ:", reader.err or "unknown error")
        return false
    end

    local mokuro_entry = nil
    for entry in reader:iterate() do
        if entry.path:match("%.mokuro$") and entry.mode == "file" then
            mokuro_entry = entry
            break
        end
    end

    if not mokuro_entry then
        logger.dbg("MokuroReader: no .mokuro file found in CBZ")
        reader:close()
        return false
    end

    local content = reader:extractToMemory(mokuro_entry.path)
    reader:close()

    if not content or content == "" then
        logger.warn("MokuroReader: could not read .mokuro file content")
        return false
    end

    self.mokuro_data = self.parser:parse(content)

    if self.mokuro_data then
        logger.info("MokuroReader: loaded", #self.mokuro_data.pages, "pages")
        return true
    end

    return false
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

function MokuroReader:onMokuroTap(ges)
    if not self.mokuro_data or not self.enabled then
        return false
    end

    local page_no = self.ui:getCurrentPage()

    -- In dual-page mode (comicreader plugin) the tapped page and page-space
    -- coordinates come from the view; findBlockAtPosition reads _dual_page_info.
    local is_dual_page = self.ui.paging and self.ui.paging.isDualPageEnabled
        and self.ui.paging:isDualPageEnabled()

    if is_dual_page and self.ui.view and self.ui.view.getDualPagePosition then
        local dual_pos = self.ui.view:getDualPagePosition(ges.pos)
        page_no = dual_pos.page
        self._dual_page_info = dual_pos
    else
        self._dual_page_info = nil
    end

    local page_data = self.parser:getPageData(self.mokuro_data, page_no)
    if not page_data or not page_data.blocks or #page_data.blocks == 0 then
        return false
    end

    local tapped_block = self:findBlockAtPosition(page_data, ges.pos)
    if not tapped_block then
        return false  -- Not on a text block; let page turning happen.
    end

    -- Remember the tapped block so screenshot / sentence-mining can use it.
    self._anki_context = {
        page_no = page_no,
        page_data = page_data,
        block = tapped_block,
    }

    return self:showMokuroPopup(tapped_block)
end

function MokuroReader:showMokuroPopup(block)
    local block_text = self.parser:getBlockText(block)

    if not block_text or block_text == "" then
        logger.dbg("MokuroReader: block has no text")
        return false
    end

    return self:showMokuroPopupWithText(block, block_text)
end

function MokuroReader:showMokuroPopupWithText(block, block_text)
    -- The widget callbacks below run with `self` bound to the popup, not the
    -- MokuroReader, so capture the references they need up front.
    local ui = self.ui
    local reader = self
    local mokuro_popup  -- Forward declaration; assigned below.

    -- ScrollTextWidget wraps a TextBoxWidget and handles scrolling/selection,
    -- mirroring how DictQuickLookup builds its definition pane.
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

    local font_size = G_reader_settings:readSetting(FONT_SIZE_SETTING) or DEFAULT_FONT_SIZE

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
                    -- Strip inter-CJK spaces before any dictionary lookup.
                    local cleaned_text = strip_cjk_spaces(selected_text)
                    local prev_context, next_context = calculateContext(block_text, cleaned_text)

                    -- Store the selection so get_selection() can hand it to Anki.
                    reader.last_selection = {
                        text = cleaned_text,
                        block_text = strip_cjk_spaces(block_text),
                        prev = prev_context or "",
                        next = next_context or "",
                    }

                    -- Feed VocabBuilder: it reads ui.highlight.selected_text and
                    -- calls ui.highlight:getSelectedWordContext() for context.
                    if ui.highlight then
                        ui.highlight.selected_text = { text = cleaned_text }
                        ui.highlight.getSelectedWordContext = function(self_highlight, nb_words)
                            return prev_context or "", next_context or ""
                        end
                    end

                    -- Leave the popup open so the dictionary opens on top of it,
                    -- the way footnote popups behave. Hold >= 3s -> Wikipedia.
                    local lookup_target = hold_duration < require("ui/time").s(3)
                        and "LookupWord" or "LookupWikipedia"
                    ui:handleEvent(Event:new(lookup_target, cleaned_text))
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
    local img_w = page_data.img_width
    local img_h = page_data.img_height

    -- Dual-page mode (comicreader plugin): _dual_page_info carries the tapped
    -- page and its unscaled page-space coordinates. Map those into image pixels.
    if self._dual_page_info then
        local dual_pos = self._dual_page_info

        -- Recover the rendered page's native size to scale page -> image coords.
        local page_w, page_h = img_w, img_h
        if self.ui.view.page_states then
            for _, state in ipairs(self.ui.view.page_states) do
                if state.page == dual_pos.page then
                    page_w = state.dimen.w / state.zoom
                    page_h = state.dimen.h / state.zoom
                    break
                end
            end
        end

        local mokuro_x = dual_pos.x * (img_w / page_w)
        local mokuro_y = dual_pos.y * (img_h / page_h)
        return block_containing(page_data.blocks, mokuro_x, mokuro_y)
    end

    -- Single-page mode: KOReader's screen->page transform accounts for the
    -- current zoom level and pan/scroll offset. (A naive fit-to-screen
    -- assumption only lines up in full-page zoom and breaks under
    -- zoom-to-width / manual zoom / panning.)
    local view = self.ui.view
    if view and view.screenToPageTransform then
        -- Pass a fresh table so we never mutate ges.pos.
        local pos = view:screenToPageTransform({ x = tap_pos.x, y = tap_pos.y })
        if not pos then
            return nil
        end

        local pageno = pos.page or self.ui:getCurrentPage()

        -- pos is in page-native coordinates; scale it into mokuro image pixels
        -- (usually 1:1, but compute the ratio to be safe).
        local page_w, page_h = img_w, img_h
        local ok, native = pcall(function()
            return self.ui.document:getNativePageDimensions(pageno)
        end)
        if ok and native and native.w and native.h and native.w > 0 and native.h > 0 then
            page_w, page_h = native.w, native.h
        end

        local mokuro_x = pos.x * (img_w / page_w)
        local mokuro_y = pos.y * (img_h / page_h)
        return block_containing(page_data.blocks, mokuro_x, mokuro_y)
    end

    -- Fallback for builds without screenToPageTransform: assume the page is
    -- fit-to-screen and centered, then invert that mapping to put the tap into
    -- image space.
    local Screen = require("device").screen
    local scale = math.min(Screen:getWidth() / img_w, Screen:getHeight() / img_h)
    local offset_x = (Screen:getWidth() - img_w * scale) / 2
    local offset_y = (Screen:getHeight() - img_h * scale) / 2

    local mokuro_x = (tap_pos.x - offset_x) / scale
    local mokuro_y = (tap_pos.y - offset_y) / scale
    return block_containing(page_data.blocks, mokuro_x, mokuro_y)
end

-- ---------------------------------------------------------------------------
-- Panel zoom support
-- ---------------------------------------------------------------------------

function MokuroReader:hookPanelZoom()
    if not self.ui.highlight then
        logger.dbg("MokuroReader: no highlight module, skipping panel zoom hook")
        return
    end

    if self.ui.highlight._mokuro_panel_zoom_hooked then
        return
    end

    local original_onPanelZoom = self.ui.highlight.onPanelZoom
    local mokuro_reader = self

    -- Intercept panel zoom: if the tapped panel contains mokuro text, show our
    -- own viewer (with tappable blocks); otherwise defer to KOReader's viewer.
    self.ui.highlight.onPanelZoom = function(highlight_self, arg, ges)
        if not mokuro_reader.enabled or not mokuro_reader.mokuro_data
            or not mokuro_reader.panel_zoom_enabled then
            return original_onPanelZoom(highlight_self, arg, ges)
        end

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

        local page_data = mokuro_reader.parser:getPageData(mokuro_reader.mokuro_data, hold_pos.page)
        if not page_data or not page_data.blocks or #page_data.blocks == 0 then
            return original_onPanelZoom(highlight_self, arg, ges)
        end

        local panel_blocks = mokuro_reader:getBlocksInPanel(page_data, rect, hold_pos.page)
        if #panel_blocks == 0 then
            return original_onPanelZoom(highlight_self, arg, ges)
        end

        mokuro_reader:showMokuroPanelViewer(image, rotate, rect, page_data, panel_blocks, hold_pos.page)
        return true
    end

    self.ui.highlight._mokuro_panel_zoom_hooked = true
    logger.info("MokuroReader: panel zoom hooked")
end

function MokuroReader:getBlocksInPanel(page_data, panel_rect, page_no)
    local blocks_in_panel = {}

    -- panel_rect is in native page coordinates (getPanelFromPage uses bbox =
    -- getNativePageDimensions(page_no) at zoom 1.0). Convert it into mokuro
    -- image coordinates using the SAME page's native dimensions, so blocks and
    -- panel share one coordinate space.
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

    local scale_x = img_w / page_w
    local scale_y = img_h / page_h

    local panel_x1 = panel_rect.x * scale_x
    local panel_y1 = panel_rect.y * scale_y
    local panel_x2 = (panel_rect.x + panel_rect.w) * scale_x
    local panel_y2 = (panel_rect.y + panel_rect.h) * scale_y

    for _, block in ipairs(page_data.blocks) do
        local box = block.box
        if box and #box >= 4 then
            local block_x1, block_y1, block_x2, block_y2 = box[1], box[2], box[3], box[4]

            -- Keep a block if its center lies in the panel (more forgiving than
            -- requiring full containment).
            local block_cx = (block_x1 + block_x2) / 2
            local block_cy = (block_y1 + block_y2) / 2

            if block_cx >= panel_x1 and block_cx <= panel_x2 and
               block_cy >= panel_y1 and block_cy <= panel_y2 then
                table.insert(blocks_in_panel, {
                    block = block,
                    -- Block box relative to the panel origin (image space).
                    rel_x1 = block_x1 - panel_x1,
                    rel_y1 = block_y1 - panel_y1,
                    rel_x2 = block_x2 - panel_x1,
                    rel_y2 = block_y2 - panel_y1,
                    -- Panel size in image space, for later screen mapping.
                    panel_w = panel_x2 - panel_x1,
                    panel_h = panel_y2 - panel_y1,
                })
            end
        end
    end

    return blocks_in_panel
end

function MokuroReader:showMokuroPanelViewer(image, rotate, panel_rect, page_data, panel_blocks, page_no)
    local ImageViewer = require("ui/widget/imageviewer")
    local Blitbuffer = require("ffi/blitbuffer")

    -- Outline each block directly on the panel image so the user can see which
    -- regions are tappable.
    if self.show_tap_zones_in_panel and #panel_blocks > 0 then
        local img_w = image:getWidth()
        local img_h = image:getHeight()
        local thickness = 4
        local color = Blitbuffer.COLOR_DARK_GRAY

        for _, block_info in ipairs(panel_blocks) do
            local scale_x = img_w / block_info.panel_w
            local scale_y = img_h / block_info.panel_h

            local x = math.floor(block_info.rel_x1 * scale_x)
            local y = math.floor(block_info.rel_y1 * scale_y)
            local w = math.floor((block_info.rel_x2 - block_info.rel_x1) * scale_x)
            local h = math.floor((block_info.rel_y2 - block_info.rel_y1) * scale_y)

            image:paintRect(x, y, w, thickness, color)              -- top
            image:paintRect(x, y + h - thickness, w, thickness, color) -- bottom
            image:paintRect(x, y, thickness, h, color)              -- left
            image:paintRect(x + w - thickness, y, thickness, h, color) -- right
        end
    end

    local imgviewer = ImageViewer:new{
        image = image,
        image_disposable = false,
        with_title_bar = false,
        fullscreen = true,
        rotated = rotate,
    }

    imgviewer._mokuro_panel_blocks = panel_blocks
    imgviewer._mokuro_reader = self
    imgviewer._mokuro_page_data = page_data
    -- Native pixel size of the panel image we drew the blocks on. Needed to map
    -- a tap back to block coordinates, since ImageViewer/ImageWidget apply their
    -- own scale + pan on top of this image.
    imgviewer._mokuro_panel_img_w = image:getWidth()
    imgviewer._mokuro_panel_img_h = image:getHeight()

    local original_onTap = imgviewer.onTap
    imgviewer.onTap = function(viewer_self, arg, ges)
        local block_info = self:findBlockInPanelViewer(viewer_self, ges.pos)

        if block_info then
            -- Remember the tapped block so screenshot/sentence-mining works
            -- from the panel, then reuse the standard selection popup.
            self._anki_context = {
                page_no = page_no,
                page_data = page_data,
                block = block_info.block,
            }
            self:showMokuroPopup(block_info.block)
            return true
        end

        -- No block tapped: fall back to the viewer's default (close).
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
            return block_info
        end
    end

    logger.dbg("MokuroReader: No block found at tap in panel viewer")
    return nil
end

-- ---------------------------------------------------------------------------
-- Anki / sentence-mining integration (page image, selection, word context)
-- ---------------------------------------------------------------------------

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
    local ctx = self._anki_context
    if not ctx or not target_base then
        logger.dbg("MokuroReader: no Anki page context for picture")
        return nil
    end

    if not self.ui or not self.ui.document or not self.ui.document.file then
        logger.warn("MokuroReader: get_context_picture missing document file")
        return nil
    end

    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()

    if not reader:open(self.ui.document.file) then
        logger.warn("MokuroReader: could not open CBZ for image extraction")
        return nil
    end

    local image_entry = self:_findImageEntry(reader, ctx.page_data, ctx.page_no)
    if not image_entry then
        reader:close()
        logger.warn("MokuroReader: could not find page image in CBZ")
        return nil
    end

    local bytes = reader:extractToMemory(image_entry)
    reader:close()

    if not bytes or bytes == "" then
        logger.warn("MokuroReader: could not extract page image:", image_entry)
        return nil
    end

    -- Prefer the framed image (highlights the tapped block); fall back to
    -- writing the raw page bytes if framing fails.
    local framed_path = self:_writeFramedAnkiImage(bytes, target_base, ctx)
    if framed_path then
        return framed_path
    end

    local ext = (image_ext(image_entry) or "jpg"):lower()
    if ext == "jpeg" then
        ext = "jpg"
    end
    local target_path = target_base .. "." .. ext

    local f = io.open(target_path, "wb")
    if not f then
        logger.warn("MokuroReader: could not write temp image:", target_path)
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

function MokuroReader:get_anki_word_context(lookup_word)
    local s = self.last_selection
    if not s then
        return nil
    end

    local full = strip_cjk_spaces(s.block_text or "")
    local selected = strip_cjk_spaces(s.text or "")
    local lookup = strip_cjk_spaces(lookup_word or "")

    if full == "" then
        return nil
    end

    -- Prefer bolding the current lookup word (it may have been edited/refined),
    -- then fall back to the text originally selected in the Mokuro popup.
    local start_pos, end_pos = plain_find(full, lookup)
    if not start_pos then
        start_pos, end_pos = plain_find(full, selected)
    end

    if start_pos then
        return table.concat({
            full:sub(1, start_pos - 1),
            "<b>",
            full:sub(start_pos, end_pos),
            "</b>",
            full:sub(end_pos + 1),
        })
    end

    -- Neither was found in the block: use the prev/selected/next split that
    -- calculateContext produced earlier, if any.
    if selected ~= "" and ((s.prev or "") ~= "" or (s.next or "") ~= "") then
        return (s.prev or "") .. "<b>" .. selected .. "</b>" .. (s.next or "")
    end

    -- Last resort: the full block text, unbolded.
    return full
end

-- ---------------------------------------------------------------------------
-- Menu and document teardown
-- ---------------------------------------------------------------------------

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
                sub_item_table = build_font_size_menu(),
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

return MokuroReader

