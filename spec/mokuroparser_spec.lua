-- MokuroParser: JSON parsing, page lookup (0/1-indexed), block-text concat.
local mocks = require("mocks")

describe("MokuroParser", function()
    local parser

    before_each(function()
        parser = mocks.load_parser():new()
    end)

    describe("parse", function()
        it("returns the decoded table for valid mokuro JSON", function()
            local data = parser:parse('{"pages":[{"img_width":800,"img_height":1200}]}')
            assert.is_not_nil(data)
            assert.equal(1, #data.pages)
            assert.equal(800, data.pages[1].img_width)
        end)

        it("returns nil for empty content", function()
            assert.is_nil(parser:parse(""))
            assert.is_nil(parser:parse(nil))
        end)

        it("returns nil when JSON is malformed", function()
            assert.is_nil(parser:parse("{not valid json"))
        end)

        it("returns nil when the 'pages' field is missing", function()
            assert.is_nil(parser:parse('{"title":"x"}'))
        end)

        it("returns nil when 'pages' is not a table", function()
            assert.is_nil(parser:parse('{"pages":5}'))
        end)

        it("decodes Japanese text in lines", function()
            local data = parser:parse(
                '{"pages":[{"blocks":[{"lines":["こんにちは"]}]}]}')
            assert.equal("こんにちは", data.pages[1].blocks[1].lines[1])
        end)
    end)

    describe("getPageData", function()
        local data = {
            pages = {
                [1] = { name = "one" },
                [2] = { name = "two" },
            },
        }

        it("returns the page at a 1-indexed position", function()
            assert.equal("one", parser:getPageData(data, 1).name)
            assert.equal("two", parser:getPageData(data, 2).name)
        end)

        it("falls back to the 0-indexed neighbor when present", function()
            local zero_based = { pages = { [0] = { name = "zero" } } }
            assert.equal("zero", parser:getPageData(zero_based, 1).name)
        end)

        it("returns nil for an out-of-range page", function()
            assert.is_nil(parser:getPageData(data, 99))
        end)

        it("returns nil when mokuro_data is nil or lacks pages", function()
            assert.is_nil(parser:getPageData(nil, 1))
            assert.is_nil(parser:getPageData({}, 1))
        end)
    end)

    describe("getBlockText", function()
        it("concatenates lines with no separator", function()
            assert.equal("あいう",
                parser:getBlockText({ lines = { "あ", "い", "う" } }))
        end)

        it("returns an empty string for a block without lines", function()
            assert.equal("", parser:getBlockText({}))
            assert.equal("", parser:getBlockText(nil))
        end)
    end)
end)
