-- Archive path normalization (normalize_archive_path, basename, image_ext,
-- is_image_path) and _findImageEntry matching/fallback.
local mocks = require("mocks")

-- Builds a fake Archiver.Reader that yields the given entries from :iterate().
local function fake_reader(entries)
    return {
        iterate = function()
            local i = 0
            return function()
                i = i + 1
                return entries[i]
            end
        end,
    }
end

local T = require("mokuro_paths")

describe("image path helpers", function()
    local Mokuro

    before_each(function()
        Mokuro = mocks.load_main()
    end)

    describe("normalize_archive_path", function()
        it("converts backslashes to forward slashes", function()
            assert.equal("a/b/c.jpg", T.normalize_archive_path("a\\b\\c.jpg"))
        end)

        it("strips a leading ./", function()
            assert.equal("a/b.jpg", T.normalize_archive_path("./a/b.jpg"))
        end)

        it("stringifies nil to empty", function()
            assert.equal("", T.normalize_archive_path(nil))
        end)
    end)

    describe("basename", function()
        it("returns the final path component", function()
            assert.equal("c.jpg", T.basename("a/b/c.jpg"))
            assert.equal("c.jpg", T.basename("a\\b\\c.jpg"))
            assert.equal("c.jpg", T.basename("c.jpg"))
        end)
    end)

    describe("image_ext", function()
        it("returns the extension without the dot", function()
            assert.equal("jpg", T.image_ext("page.jpg"))
            assert.equal("JPG", T.image_ext("page.JPG"))
        end)

        it("returns nil when there is no extension", function()
            assert.is_nil(T.image_ext("page"))
        end)
    end)

    describe("is_image_path", function()
        it("accepts known image extensions case-insensitively", function()
            assert.is_true(T.is_image_path("a/b/page.jpg"))
            assert.is_true(T.is_image_path("a/b/page.PNG"))
            assert.is_true(T.is_image_path("a/b/page.webp"))
        end)

        it("rejects non-image and extension-less paths", function()
            assert.is_false(T.is_image_path("a/b/data.mokuro"))
            assert.is_false(T.is_image_path("a/b/README"))
            assert.is_false(T.is_image_path(nil))
        end)
    end)

    describe("_findImageEntry", function()
        it("matches the wanted img_path by basename", function()
            local reader = fake_reader({
                { path = "OEBPS/cover.png", mode = "file" },
                { path = "OEBPS/images/page_001.jpg", mode = "file" },
                { path = "data.mokuro", mode = "file" },
            })
            local page_data = { img_path = "page_001.jpg" }
            local matched = Mokuro:_findImageEntry(reader, page_data, 2)
            assert.equal("OEBPS/images/page_001.jpg", matched)
        end)

        it("falls back to sorted position when img_path does not match", function()
            local reader = fake_reader({
                { path = "z_second.jpg", mode = "file" },
                { path = "a_first.jpg", mode = "file" },
            })
            local page_data = { img_path = "missing.jpg" }
            -- Sorted images: {a_first.jpg, z_second.jpg}; page_no 1 -> first.
            local matched = Mokuro:_findImageEntry(reader, page_data, 1)
            assert.equal("a_first.jpg", matched)
        end)

        it("ignores directory entries", function()
            local reader = fake_reader({
                { path = "images/", mode = "directory" },
                { path = "images/page_001.jpg", mode = "file" },
            })
            local page_data = { img_path = "page_001.jpg" }
            assert.equal("images/page_001.jpg",
                Mokuro:_findImageEntry(reader, page_data, 1))
        end)
    end)
end)
