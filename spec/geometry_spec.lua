-- Pure geometry helpers: clamp, round, scale_dims, adaptive_px, clamp_rect,
-- point_in_rounded_rect, block_containing.
require("mocks")  -- puts the plugin directory on package.path
local T = require("mokuro_geometry")

describe("geometry helpers", function()
    describe("clamp", function()
        it("returns the value when within range", function()
            assert.equal(5, T.clamp(5, 0, 10))
        end)

        it("clamps to the bounds", function()
            assert.equal(0, T.clamp(-3, 0, 10))
            assert.equal(10, T.clamp(42, 0, 10))
        end)

        it("returns min for non-numeric input", function()
            assert.equal(0, T.clamp("nope", 0, 10))
            assert.equal(0, T.clamp(nil, 0, 10))
        end)

        it("coerces numeric strings", function()
            assert.equal(7, T.clamp("7", 0, 10))
        end)
    end)

    describe("round", function()
        it("rounds half up", function()
            assert.equal(3, T.round(2.5))
            assert.equal(2, T.round(2.4))
            assert.equal(2, T.round(2.49))
        end)

        it("rounds negative values toward zero at .5", function()
            -- floor(-2.5 + 0.5) == floor(-2.0) == -2
            assert.equal(-2, T.round(-2.5))
        end)
    end)

    describe("scale_dims", function()
        it("scales down to fit the bounding box", function()
            local w, h, scale = T.scale_dims(100, 200, 50, 50)
            assert.equal(25, w)
            assert.equal(50, h)
            assert.near(0.25, scale, 1e-9)
        end)

        it("never upscales (scale capped at 1)", function()
            local w, h, scale = T.scale_dims(10, 10, 100, 100)
            assert.equal(10, w)
            assert.equal(10, h)
            assert.equal(1, scale)
        end)

        it("keeps a minimum dimension of 1", function()
            local w, h = T.scale_dims(1000, 1, 1, 1)
            assert.is_true(w >= 1)
            assert.is_true(h >= 1)
        end)
    end)

    describe("adaptive_px", function()
        it("scales by ratio within the clamp range", function()
            assert.equal(24, T.adaptive_px(2000, 0.012, 12, 36))
        end)

        it("clamps below the minimum", function()
            assert.equal(12, T.adaptive_px(100, 0.012, 12, 36))
        end)

        it("clamps above the maximum", function()
            assert.equal(36, T.adaptive_px(4000, 0.012, 12, 36))
        end)
    end)

    describe("clamp_rect", function()
        it("pulls a negative origin back inside the canvas", function()
            local x, y, w, h = T.clamp_rect(-5, -5, 10, 10, 100, 100)
            assert.equal(0, x)
            assert.equal(0, y)
            assert.equal(10, w)
            assert.equal(10, h)
        end)

        it("shrinks a rect that overruns the right/bottom edge", function()
            local x, y, w, h = T.clamp_rect(95, 95, 20, 20, 100, 100)
            assert.equal(95, x)
            assert.equal(95, y)
            assert.equal(5, w)
            assert.equal(5, h)
        end)
    end)

    describe("point_in_rounded_rect", function()
        it("treats radius <= 0 as a half-open square", function()
            assert.is_true(T.point_in_rounded_rect(5, 5, 0, 0, 10, 10, 0))
            assert.is_true(T.point_in_rounded_rect(0, 0, 0, 0, 10, 10, 0))
            -- right/bottom edges are exclusive for square corners
            assert.is_false(T.point_in_rounded_rect(10, 5, 0, 0, 10, 10, 0))
            assert.is_false(T.point_in_rounded_rect(5, 10, 0, 0, 10, 10, 0))
        end)

        it("includes the central bands of a rounded rect", function()
            assert.is_true(T.point_in_rounded_rect(10, 10, 0, 0, 20, 20, 5))
            assert.is_true(T.point_in_rounded_rect(5, 5, 0, 0, 20, 20, 5))
            assert.is_true(T.point_in_rounded_rect(14, 14, 0, 0, 20, 20, 5))
        end)

        it("excludes the clipped corners of a rounded rect", function()
            assert.is_false(T.point_in_rounded_rect(0, 0, 0, 0, 20, 20, 5))
            assert.is_false(T.point_in_rounded_rect(19, 19, 0, 0, 20, 20, 5))
        end)
    end)
end)
