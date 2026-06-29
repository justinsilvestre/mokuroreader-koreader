-- CJK space stripping, trailing-particle fallback (defaults + particles.txt),
-- context calculation, and plain_find.
local mocks = require("mocks")

describe("text helpers", function()
    local T

    before_each(function()
        mocks.install()  -- mocks logger; resets the module cache
        T = require("mokuro_text")
        -- Point particle loading at a fixture with no particles.txt, so the
        -- built-in PARTICLE_DEFAULTS are used (deterministic).
        T.set_particles_dir(mocks.REPO .. "/spec/fixtures/no_particles")
    end)

    describe("strip_cjk_spaces", function()
        it("passes nil through unchanged", function()
            assert.is_nil(T.strip_cjk_spaces(nil))
        end)

        it("removes ASCII spaces between CJK characters", function()
            assert.equal("全体像", T.strip_cjk_spaces("全 体 像"))
        end)

        it("collapses runs of spaces between CJK characters", function()
            assert.equal("猫が好き", T.strip_cjk_spaces("猫 が 好き"))
        end)

        it("normalizes and removes Unicode spaces around CJK", function()
            -- U+00A0 no-break space and U+3000 ideographic space
            assert.equal("全体", T.strip_cjk_spaces("全\194\160体"))
            assert.equal("全体", T.strip_cjk_spaces("全\227\128\128体"))
        end)

        it("strips the zero-width no-break space / BOM entirely", function()
            assert.equal("ab", T.strip_cjk_spaces("a\239\187\191b"))
        end)

        it("leaves spaces between non-CJK characters intact", function()
            assert.equal("a b c", T.strip_cjk_spaces("a b c"))
        end)
    end)

    describe("strip_trailing_particle (built-in defaults)", function()
        it("strips a single trailing particle", function()
            assert.equal("猫", T.strip_trailing_particle("猫は"))
        end)

        it("strips the longest matching particle (maximal munch)", function()
            assert.equal("全体像", T.strip_trailing_particle("全体像じゃ"))
            assert.equal("全体像", T.strip_trailing_particle("全体像では"))
        end)

        it("keeps at least one CJK character in front of the particle", function()
            -- "は" alone has no 3-byte stem to keep, so nothing is stripped.
            assert.is_nil(T.strip_trailing_particle("は"))
        end)

        it("returns nil when there is no trailing particle", function()
            assert.is_nil(T.strip_trailing_particle("本"))
        end)

        it("returns nil for empty or nil input", function()
            assert.is_nil(T.strip_trailing_particle(""))
            assert.is_nil(T.strip_trailing_particle(nil))
        end)
    end)

    describe("strip_trailing_particle (particles.txt override)", function()
        it("loads particles from particles.txt in the configured dir", function()
            T.set_particles_dir(mocks.REPO .. "/spec/fixtures/with_particles")
            -- "ぽ" only exists in the fixture file, not in PARTICLE_DEFAULTS.
            assert.equal("本", T.strip_trailing_particle("本ぽ"))
            -- A default particle is therefore not active under this override.
            assert.is_nil(T.strip_trailing_particle("猫は"))
        end)
    end)

    describe("plain_find", function()
        it("finds a substring literally", function()
            local s, e = T.plain_find("abcdef", "cd")
            assert.equal(3, s)
            assert.equal(4, e)
        end)

        it("returns nil for an empty or nil needle", function()
            assert.is_nil((T.plain_find("abc", "")))
            assert.is_nil((T.plain_find("abc", nil)))
            assert.is_nil((T.plain_find(nil, "a")))
        end)
    end)

    describe("calculateContext", function()
        it("splits the block around the selected word", function()
            local prev, next_ = T.calculateContext("これは本です", "本")
            assert.equal("これは", prev)
            assert.equal("です", next_)
        end)

        it("cleans CJK spaces before locating the selection", function()
            local prev, next_ = T.calculateContext("これ は 本 です", "本")
            assert.equal("これは", prev)
            assert.equal("です", next_)
        end)

        it("returns empty strings when the selection is not found", function()
            local prev, next_ = T.calculateContext("これは本です", "犬")
            assert.equal("", prev)
            assert.equal("", next_)
        end)

        it("returns empty strings for nil inputs", function()
            local prev, next_ = T.calculateContext(nil, "本")
            assert.equal("", prev)
            assert.equal("", next_)
        end)
    end)
end)
