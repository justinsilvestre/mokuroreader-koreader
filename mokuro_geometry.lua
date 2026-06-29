--[[
    Pure geometry helpers for the Mokuro Reader plugin.

    No KOReader dependencies and no side effects: every function here is a
    plain transformation of its arguments, so it can be reasoned about and
    unit-tested in isolation (see spec/geometry_spec.lua).
]]--

local M = {}

function M.round(n)
    return math.floor(n + 0.5)
end

function M.clamp(v, min_v, max_v)
    v = tonumber(v)
    if not v then return min_v end
    if v < min_v then return min_v end
    if v > max_v then return max_v end
    return v
end

-- Scale (w, h) to fit within (max_w, max_h) without upscaling.
-- Returns the new width, height, and the scale factor used.
function M.scale_dims(w, h, max_w, max_h)
    local scale = math.min(max_w / w, max_h / h, 1)
    return math.max(1, math.floor(w * scale)), math.max(1, math.floor(h * scale)), scale
end

-- Pixel size derived from a ratio of the shorter image side, clamped to a range.
function M.adaptive_px(short_side, ratio, min_px, max_px)
    return M.clamp(M.round(short_side * ratio), min_px, max_px)
end

-- Round and clamp a rectangle so it stays inside the (max_w, max_h) canvas.
function M.clamp_rect(x, y, w, h, max_w, max_h)
    x = M.clamp(M.round(x), 0, max_w - 1)
    y = M.clamp(M.round(y), 0, max_h - 1)
    w = M.clamp(M.round(w), 1, max_w - x)
    h = M.clamp(M.round(h), 1, max_h - y)
    return x, y, w, h
end

function M.point_in_rounded_rect(px, py, x, y, w, h, r)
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

-- Return the first block whose box contains the point, or nil. The point and
-- the block boxes must be in the same coordinate space (mokuro image pixels).
function M.block_containing(blocks, x, y)
    for _, block in ipairs(blocks) do
        local box = block.box
        if box and #box >= 4
            and x >= box[1] and x <= box[3]
            and y >= box[2] and y <= box[4] then
            return block
        end
    end
    return nil
end

return M
