--[[--
Draws a book's cover with a "Finished" banner, and saves it as the book's custom cover, which
KOReader then shows everywhere. The book file itself isn't changed.

@module readwisebooks.banner
]]

local DataStorage = require("datastorage")
local DocSettings = require("docsettings")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")

local Banner = {
    W = 600, H = 900, -- covers are made to fit this, so the banner looks the same on all
}

--- A font face at a size in cover pixels (KOReader scales font sizes by the screen's DPI).
local function face(file, px)
    local dpi = require("device").screen:scaleBySize(1000) / 1000
    return require("ui/font"):getFace(file, math.max(1, math.floor(px / dpi + 0.5)))
end

--- The size of the book's custom cover file, or nil if it has none.
function Banner.size(file)
    local cover = DocSettings:findCustomCoverFile(file)
    return cover and lfs.attributes(cover, "size") or nil
end

--- A plain cover for a book without one.
local function plainCover(bb, book)
    local Blitbuffer = require("ffi/blitbuffer")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local W, H, PAD = Banner.W, Banner.H, 40
    bb:paintBorder(0, 0, W, H, 4, Blitbuffer.COLOR_BLACK)
    local y = PAD
    for _i, part in ipairs{ { book.title, "NotoSans-Bold.ttf", 56, 400 }, { book.authors, "NotoSans-Regular.ttf", 36, 120 } } do
        if part[1] and part[1] ~= "" then
            local text = TextBoxWidget:new{ text = part[1], face = face(part[2], part[3]), width = W - 2 * PAD,
                height = part[4], height_adjust = true, height_overflow_show_ellipsis = true, alignment = "center" }
            text:paintTo(bb, PAD, y)
            y = y + text:getSize().h + 20
            text:free()
        end
    end
end

local function paintBanner(bb)
    local Blitbuffer = require("ffi/blitbuffer")
    local TextWidget = require("ui/widget/textwidget")
    local w, h = bb:getWidth(), bb:getHeight()
    local band, line = math.floor(w * 0.18), math.max(2, math.floor(w * 0.012))
    local text
    local px = band * 0.66
    repeat -- smaller if it doesn't fit, as in some languages
        if text then text:free() end
        text = TextWidget:new{ text = _("Finished"), face = face("NotoSans-Bold.ttf", px), fgcolor = Blitbuffer.COLOR_WHITE }
        px = px * 0.85
    until text:getSize().w <= w * 0.92 or px < 10
    -- above the bottom, where KOReader draws its own marks and progress bar
    local y = math.max(0, math.floor(h * 0.8) - band)
    bb:paintRect(0, y - line, w, band + 2 * line, Blitbuffer.COLOR_WHITE)
    bb:paintRect(0, y, w, band, Blitbuffer.COLOR_BLACK)
    local size = text:getSize()
    text:paintTo(bb, math.floor((w - size.w) / 2), y + math.floor((band - size.h) / 2))
    text:free()
end

--- Give a book a cover with the banner.
-- @param book { title, authors }
-- @return the size of the cover file, or nil
function Banner.draw(file, book)
    local tmp = DataStorage:getSettingsDir() .. "/readwise-finished.png"
    local ok, saved = pcall(function()
        local Blitbuffer = require("ffi/blitbuffer")
        local RenderImage = require("ui/renderimage")
        local Screen = require("device").screen
        local bb_type = Screen:isColorEnabled() and Blitbuffer.TYPE_BBRGB24 or Blitbuffer.TYPE_BB8
        local image = require("apps/filemanager/filemanagerbookinfo"):getCoverImage(nil, file, true)
        local bb
        if image then
            local iw, ih = image:getWidth(), image:getHeight()
            local scale = math.min(Banner.W / iw, Banner.H / ih)
            local w, h = math.max(1, math.floor(iw * scale + 0.5)), math.max(1, math.floor(ih * scale + 0.5))
            image = RenderImage:scaleBlitBuffer(image, w, h, true)
            bb = Blitbuffer.new(w, h, bb_type)
            bb:fill(Blitbuffer.COLOR_WHITE)
            bb:blitFrom(image, 0, 0, 0, 0, w, h)
            image:free()
        else
            bb = Blitbuffer.new(Banner.W, Banner.H, bb_type)
            bb:fill(Blitbuffer.COLOR_WHITE)
            plainCover(bb, book)
        end
        paintBanner(bb)
        bb:writePNG(tmp)
        bb:free()
        if lfs.attributes(tmp, "mode") ~= "file" then return false end
        -- (KOReader names it cover.png, in the folder for the book's data)
        return DocSettings:flushCustomCover(file, tmp)
    end)
    os.remove(tmp)
    if not ok then logger.warn("Readwise Books: couldn't draw the Finished banner", saved) end
    return ok and saved and Banner.size(file) or nil
end

--- Remove the book's custom cover, so that its own shows again.
function Banner.remove(file)
    local cover = DocSettings:findCustomCoverFile(file)
    if not cover then return end
    os.remove(cover)
    os.remove(cover:match("^(.*)/")) -- only works if there's nothing else in it
end

return Banner
