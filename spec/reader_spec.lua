-- MokuroReader methods: findBlockAtPosition (single / dual / fit-to-screen),
-- getBlocksInPanel, get_selection, get_anki_word_context, and onCloseDocument.
local mocks = require("mocks")

describe("MokuroReader methods", function()
    local Mokuro

    before_each(function()
        Mokuro = mocks.load_main()
    end)

    describe("findBlockAtPosition - single page (screenToPageTransform)", function()
        local page_data = {
            img_width = 1000,
            img_height = 1500,
            blocks = {
                { box = { 100, 100, 300, 300 } },
                { box = { 400, 400, 600, 600 } },
            },
        }

        local function make_self()
            return {
                _dual_page_info = nil,
                ui = {
                    view = {
                        screenToPageTransform = function(_, pos)
                            return { x = pos.x, y = pos.y, page = 1, zoom = 1 }
                        end,
                    },
                    document = {
                        getNativePageDimensions = function()
                            return { w = 1000, h = 1500 }
                        end,
                    },
                    getCurrentPage = function() return 1 end,
                },
            }
        end

        it("returns the block under the tap", function()
            local block = Mokuro.findBlockAtPosition(make_self(), page_data, { x = 200, y = 200 })
            assert.same({ 100, 100, 300, 300 }, block.box)
        end)

        it("returns the correct block when several exist", function()
            local block = Mokuro.findBlockAtPosition(make_self(), page_data, { x = 500, y = 500 })
            assert.same({ 400, 400, 600, 600 }, block.box)
        end)

        it("returns nil when the tap misses every block", function()
            local block = Mokuro.findBlockAtPosition(make_self(), page_data, { x = 50, y = 50 })
            assert.is_nil(block)
        end)
    end)

    describe("findBlockAtPosition - dual page mode", function()
        local page_data = {
            img_width = 1000,
            img_height = 1500,
            blocks = { { box = { 100, 100, 300, 300 } } },
        }

        local function make_self(dual_x, dual_y)
            return {
                _dual_page_info = { page = 2, x = dual_x, y = dual_y, zoom = 2 },
                ui = {
                    view = {
                        page_states = {
                            { page = 2, dimen = { w = 2000, h = 3000 }, zoom = 2 },
                        },
                    },
                },
            }
        end

        it("maps page coordinates to mokuro space and finds the block", function()
            local block = Mokuro.findBlockAtPosition(make_self(150, 150), page_data, { x = 0, y = 0 })
            assert.same({ 100, 100, 300, 300 }, block.box)
        end)

        it("returns nil when the mapped tap is outside any block", function()
            local block = Mokuro.findBlockAtPosition(make_self(900, 900), page_data, { x = 0, y = 0 })
            assert.is_nil(block)
        end)
    end)

    describe("findBlockAtPosition - fit-to-screen fallback", function()
        local page_data = {
            img_width = 1000,
            img_height = 1500,
            blocks = { { box = { 100, 100, 300, 300 } } },
        }

        local function make_self()
            return {
                _dual_page_info = nil,
                ui = {
                    view = {}, -- no screenToPageTransform
                    getCurrentPage = function() return 1 end,
                },
            }
        end

        it("uses centered fit-to-screen scaling when no transform exists", function()
            mocks.set_screen(1000, 1500) -- scale 1, zero offset
            local block = Mokuro.findBlockAtPosition(make_self(), page_data, { x = 200, y = 200 })
            assert.same({ 100, 100, 300, 300 }, block.box)
        end)

        it("returns nil for a tap outside the blocks", function()
            mocks.set_screen(1000, 1500)
            local block = Mokuro.findBlockAtPosition(make_self(), page_data, { x = 50, y = 50 })
            assert.is_nil(block)
        end)
    end)

    describe("getBlocksInPanel", function()
        local function make_self()
            return {
                ui = {
                    document = {
                        getNativePageDimensions = function() return { w = 1000, h = 1500 } end,
                    },
                    getCurrentPage = function() return 1 end,
                },
            }
        end

        local page_data = {
            img_width = 1000,
            img_height = 1500,
            blocks = {
                { box = { 100, 100, 300, 300 } }, -- center 200,200 (inside panel)
                { box = { 700, 700, 900, 900 } }, -- center 800,800 (outside panel)
            },
        }

        it("keeps only blocks whose center falls inside the panel", function()
            local panel_rect = { x = 0, y = 0, w = 500, h = 500 }
            local result = Mokuro.getBlocksInPanel(make_self(), page_data, panel_rect, 1)
            assert.equal(1, #result)
            assert.same({ 100, 100, 300, 300 }, result[1].block.box)
        end)

        it("computes panel-relative coordinates for kept blocks", function()
            local panel_rect = { x = 0, y = 0, w = 500, h = 500 }
            local result = Mokuro.getBlocksInPanel(make_self(), page_data, panel_rect, 1)
            local info = result[1]
            assert.equal(100, info.rel_x1)
            assert.equal(100, info.rel_y1)
            assert.equal(300, info.rel_x2)
            assert.equal(500, info.panel_w)
            assert.equal(500, info.panel_h)
        end)

        it("returns an empty list when no block centers are inside", function()
            local panel_rect = { x = 0, y = 0, w = 100, h = 100 }
            local result = Mokuro.getBlocksInPanel(make_self(), page_data, panel_rect, 1)
            assert.equal(0, #result)
        end)
    end)

    describe("get_selection", function()
        it("returns the stored block text", function()
            local self_ = { last_selection = { block_text = "これは本です" } }
            assert.equal("これは本です", Mokuro.get_selection(self_))
        end)

        it("returns nil when nothing is selected", function()
            assert.is_nil(Mokuro.get_selection({}))
        end)
    end)

    describe("get_anki_word_context", function()
        it("bolds the looked-up word in the block text", function()
            local self_ = {
                last_selection = {
                    block_text = "これは本です", text = "本",
                    prev = "これは", next = "です",
                },
            }
            assert.equal("これは<b>本</b>です",
                Mokuro.get_anki_word_context(self_, "本"))
        end)

        it("falls back to the originally selected text when lookup differs", function()
            local self_ = {
                last_selection = { block_text = "これは本です", text = "本" },
            }
            -- "犬" is not present; selection "本" is used instead.
            assert.equal("これは<b>本</b>です",
                Mokuro.get_anki_word_context(self_, "犬"))
        end)

        it("falls back to prev/selected/next when neither is found in the block", function()
            local self_ = {
                last_selection = {
                    block_text = "これは本です", text = "猫",
                    prev = "x", next = "y",
                },
            }
            assert.equal("x<b>猫</b>y",
                Mokuro.get_anki_word_context(self_, "猫"))
        end)

        it("returns the unbolded block as a last resort", function()
            local self_ = {
                last_selection = {
                    block_text = "本", text = "", prev = "", next = "",
                },
            }
            assert.equal("本", Mokuro.get_anki_word_context(self_, "犬"))
        end)

        it("returns nil when there is no selection", function()
            assert.is_nil(Mokuro.get_anki_word_context({}, "本"))
        end)
    end)

    describe("onCloseDocument", function()
        it("clears state and closes an open popup", function()
            local popup = { tag = "popup" }
            local self_ = {
                mokuro_data = { pages = {} },
                current_page = 5,
                mokuro_popup = popup,
            }
            Mokuro.onCloseDocument(self_)
            assert.is_nil(self_.mokuro_data)
            assert.is_nil(self_.current_page)
            assert.is_nil(self_.mokuro_popup)
            assert.equal(popup, mocks.uimanager.closed[1])
        end)
    end)
end)
