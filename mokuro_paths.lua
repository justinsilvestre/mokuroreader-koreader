--[[
    Archive path / image-extension helpers for the Mokuro Reader plugin.

    Pure string utilities used to match a mokuro page's img_path against the
    entries inside a CBZ/ZIP archive. No KOReader dependencies; tested in
    spec/image_path_spec.lua.
]]--

local M = {}

local IMAGE_EXTS = {
    jpg = true,
    jpeg = true,
    png = true,
    webp = true,
}

function M.normalize_archive_path(path)
    local s = tostring(path or "")
    s = s:gsub("\\", "/")
    s = s:gsub("^%./", "")
    return s
end

function M.basename(path)
    return M.normalize_archive_path(path):match("([^/]+)$") or path
end

function M.image_ext(path)
    return tostring(path or ""):match("%.([%w]+)$")
end

function M.is_image_path(path)
    local ext = M.image_ext(path)
    return ext and IMAGE_EXTS[ext:lower()] or false
end

return M
