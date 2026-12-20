--[[--
Downloads the images in an article and points its <img> tags at the local copies.

Images are stored as separate files in a hidden folder next to the articles
(`.images/<document id>/`), not embedded in the HTML: big embedded images make
KOReader slow or freeze on e-readers.

@module readwise.images
]]

local bit = require("bit")

local Images = {
    FOLDER = ".images",
    MIN_SIDE = 48,                -- smaller images are icons or tracking pixels
    MAX_PIXELS = 4500000,         -- larger images take too much memory to decode on a Kindle
    MAX_EACH = 3 * 1024 * 1024,   -- bytes per image
    MAX_TOTAL = 10 * 1024 * 1024, -- bytes per article
    MAX_COUNT = 60,               -- images per article
}

--- Case-insensitive pattern for a literal attribute name.
local function namePattern(name)
    return (name:gsub("%-", "%%-"):gsub("%a", function(c) return "[" .. c:lower() .. c:upper() .. "]" end))
end

--- Value of attribute `name` in the inside of a tag (" src='…' alt=…"), or nil.
function Images.attr(tag, name)
    local n = "%s" .. namePattern(name) .. "%s*=%s*"
    return tag:match(n .. '"([^"]*)"') or tag:match(n .. "'([^']*)'") or tag:match(n .. "([^%s>\"']+)")
end

local function decodeEntities(s)
    return (s:gsub("&#[xX]0*26;", "&"):gsub("&#0*38;", "&"):gsub("&quot;", '"'):gsub("&#0*39;", "'")
        :gsub("&apos;", "'"):gsub("&amp;", "&"))
end

local function isRemote(url)
    return url and (url:match("^[hH][tT][tT][pP][sS]?://") or url:match("^//")) and true or false
end

--- The URL to download for an <img> tag (its attributes), or nil.
function Images.pickUrl(tag)
    for _, name in ipairs({ "src", "data-src", "data-original" }) do
        local v = Images.attr(tag, name)
        if v then
            v = decodeEntities(v):match("^%s*(.-)%s*$")
            if isRemote(v) then
                return v:sub(1, 2) == "//" and ("https:" .. v) or v
            end
        end
    end
    -- srcset: "a.jpg 400w, b.jpg 1200w" -> the largest up to 1600w, else the smallest
    local srcset = Images.attr(tag, "srcset")
    if srcset then
        local best, best_w, smallest, smallest_w
        for candidate in decodeEntities(srcset):gmatch("[^,]+") do
            local url, w = candidate:match("^%s*(%S+)%s*(%d*)")
            w = tonumber(w) or 0
            if isRemote(url) then
                if w <= 1600 and (not best_w or w > best_w) then best, best_w = url, w end
                if not smallest_w or w < smallest_w then smallest, smallest_w = url, w end
            end
        end
        local url = best or smallest
        if url then return url:sub(1, 2) == "//" and ("https:" .. url) or url end
    end
    return nil
end

local function be16(s, i) return s:byte(i) * 256 + s:byte(i + 1) end
local function le16(s, i) return s:byte(i) + s:byte(i + 1) * 256 end
local function le24(s, i) return s:byte(i) + s:byte(i + 1) * 256 + s:byte(i + 2) * 65536 end
local function be32(s, i) return be16(s, i) * 65536 + be16(s, i + 2) end

--- Identify image data from its first bytes.
-- @return extension, width, height (width/height nil when unknown, e.g. SVG); nil if not an image
function Images.sniff(data)
    if #data < 12 then return nil end
    if data:sub(1, 8) == "\137PNG\r\n\26\n" and #data >= 24 then
        return "png", be32(data, 17), be32(data, 21)
    end
    if data:sub(1, 4) == "GIF8" then
        return "gif", le16(data, 7), le16(data, 9)
    end
    if data:byte(1) == 0xFF and data:byte(2) == 0xD8 then
        local i = 3
        while i + 8 <= #data do
            if data:byte(i) ~= 0xFF then break end
            local marker = data:byte(i + 1)
            if marker == 0xFF then
                i = i + 1
            elseif marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
                i = i + 2
            else
                if marker >= 0xC0 and marker <= 0xCF and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
                    return "jpg", be16(data, i + 7), be16(data, i + 5)
                end
                i = i + 2 + be16(data, i + 2)
            end
        end
        return "jpg" -- size not found; let the renderer decide
    end
    if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" and #data >= 30 then
        local chunk = data:sub(13, 16)
        if chunk == "VP8 " then
            return "webp", bit.band(le16(data, 27), 0x3FFF), bit.band(le16(data, 29), 0x3FFF)
        elseif chunk == "VP8L" then
            local b0, b1, b2, b3 = data:byte(22, 25)
            local w = 1 + bit.bor(bit.lshift(bit.band(b1, 0x3F), 8), b0)
            local h = 1 + bit.bor(bit.lshift(bit.band(b3, 0x0F), 10), bit.lshift(b2, 2), bit.rshift(bit.band(b1, 0xC0), 6))
            return "webp", w, h
        elseif chunk == "VP8X" then
            return "webp", 1 + le24(data, 25), 1 + le24(data, 28)
        end
        return "webp"
    end
    local head = data:sub(1, 1024)
    if head:find("<svg", 1, true) then
        return "svg"
    end
    return nil
end

--- Replace remote <img> tags with local copies; tags that can't be saved are removed.
-- @param html cleaned article HTML
-- @param opts { dir = folder to save into, rel = path of that folder relative to the article,
--   fetch = function(url, max_bytes) -> data | nil, err,
--   write = function(path, data) -> bool, deadline = os.time() after which no more downloads }
-- @return html, stats { saved, skipped, failed, bytes }
function Images.localize(html, opts)
    local stats = { saved = 0, skipped = 0, failed = 0, bytes = 0 }
    local done = {} -- url -> relative path, or false
    -- <picture><source …><img …></picture>: keep only the <img>
    html = html:gsub("<[sS][oO][uU][rR][cC][eE][^>]*>", "")
    html = html:gsub("<[iI][mM][gG](%s[^>]*)>", function(inner)
        local url = Images.pickUrl(inner)
        if not url then return "" end
        local w, h = tonumber(Images.attr(inner, "width")), tonumber(Images.attr(inner, "height"))
        if (w and w < Images.MIN_SIDE) or (h and h < Images.MIN_SIDE) then
            stats.skipped = stats.skipped + 1
            return ""
        end
        local rel = done[url]
        if rel == nil then
            rel = false
            local room = math.min(Images.MAX_EACH, Images.MAX_TOTAL - stats.bytes)
            if stats.saved >= Images.MAX_COUNT or room <= 0 or (opts.deadline and os.time() > opts.deadline) then
                stats.skipped = stats.skipped + 1
            else
                local data = opts.fetch(url, room)
                local ext, iw, ih
                if data then ext, iw, ih = Images.sniff(data) end
                if not data then
                    stats.failed = stats.failed + 1
                elseif not ext or (iw and ih and (iw < Images.MIN_SIDE or ih < Images.MIN_SIDE
                        or iw * ih > Images.MAX_PIXELS)) then
                    stats.skipped = stats.skipped + 1
                else
                    local name = (stats.saved + 1) .. "." .. ext
                    if opts.write(opts.dir .. "/" .. name, data) then
                        stats.saved = stats.saved + 1
                        stats.bytes = stats.bytes + #data
                        rel = opts.rel .. name
                    else
                        stats.failed = stats.failed + 1
                    end
                end
            end
            done[url] = rel
        end
        if not rel then return "" end
        local alt = Images.attr(inner, "alt")
        return '<img src="' .. rel .. '"' .. (alt and (' alt="' .. alt:gsub('"', "&quot;") .. '"') or "") .. "/>"
    end)
    return html, stats
end

--- Folder holding one document's images.
function Images.dirFor(base_dir, id)
    return base_dir .. "/" .. Images.FOLDER .. "/" .. tostring(id)
end

--- Delete a document's image folder (files inside it, then the folder).
function Images.remove(base_dir, id)
    local lfs = require("libs/libkoreader-lfs")
    local dir = Images.dirFor(base_dir, id)
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then os.remove(dir .. "/" .. name) end
    end
    lfs.rmdir(dir)
end

return Images
