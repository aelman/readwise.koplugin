--[[--
Readwise Reader for KOReader.

Downloads your Readwise Reader documents for offline reading, and sends archive/move
actions, reading progress and highlights back to Readwise.

@module koplugin.readwise
]]

local lfs = require("libs/libkoreader-lfs")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local API = require("readwiseapi")
local Library = require("readwiselibrary")
local Sync = require("readwisesync")
local Collections = require("readwisecollections")
local Epubs = require("readwiseepubs")
local Query = require("readwisequery")

local NAMES = Sync.LOCATION_NAMES

local Readwise = WidgetContainer:extend{
    name = "readwise",
    is_doc_only = false,
    has_books_menu = true, -- tells the Books to Readwise plugin that its menu is part of this one
}

local function notify(text)
    UIManager:show(Notification:new{ text = text })
end

--- Folders searched for readwise_token.txt and readwise_collections.txt: the Kindle's USB root, the koreader
-- folder, and KOReader's home folder.
local function tokenFileDirs()
    local dirs, seen = {}, {}
    local function add(d)
        if d and d ~= "" and not seen[d] then seen[d] = true; table.insert(dirs, d) end
    end
    add("/mnt/us")
    add(require("datastorage"):getDataDir())
    add(G_reader_settings and G_reader_settings:readSetting("home_dir"))
    return dirs
end

function Readwise:checkTokenFile()
    local result, path = self.lib:importTokenFile(tokenFileDirs())
    if result == "imported" then
        UIManager:show(InfoMessage:new{
            text = _("Readwise access token imported from readwise_token.txt.\nThe file has been deleted."),
            timeout = 5,
        })
    elseif result == "invalid" and not Readwise.warned_invalid_token then
        Readwise.warned_invalid_token = true -- once per KOReader run
        UIManager:show(InfoMessage:new{
            text = T(_("Found %1 but it doesn't contain a valid Readwise token.\n\nPut only the token from readwise.io/access_token in the file."), path),
        })
    end
end

function Readwise:checkCollectionsFile()
    local count, path, err = Collections.importFile(self.lib, tokenFileDirs(), NAMES)
    if count then
        self:updateCollections()
        UIManager:show(InfoMessage:new{
            text = T(_("Readwise collections imported from %1: %2"), Collections.FILENAME, count),
            timeout = 5,
        })
    elseif count == false and not Readwise.warned_collections_file then
        Readwise.warned_collections_file = true -- once per KOReader run
        UIManager:show(InfoMessage:new{
            text = T(_("The Readwise collections in %1 weren't imported.\n\n%2"), path, err),
        })
    end
end

function Readwise:init()
    self.lib = Library:load()
    -- the plugin is created for every file manager/reader view; check the files each
    -- time, it's just two small file reads
    UIManager:nextTick(function()
        self:checkTokenFile()
        self:checkCollectionsFile()
        local ok, err = pcall(self.sortFewIntoFolders, self)
        if not ok then logger.warn("Readwise: sorting into folders failed", err) end
    end)
    self.ui.menu:registerToMainMenu(self)
    Dispatcher:registerAction("readwise_sync", {
        category = "none", event = "ReadwiseSync", title = _("Readwise: sync now"), general = true,
    })
    Dispatcher:registerAction("readwise_sync_articles", {
        category = "none", event = "ReadwiseSyncArticles", title = _("Readwise: sync articles only"), general = true,
    })
    Dispatcher:registerAction("readwise_archive", {
        category = "none", event = "ReadwiseArchiveCurrent", title = _("Readwise: archive current document"), reader = true,
    })
    -- one action per location, so a gesture or Quick menu can jump straight to a list
    for __, loc in ipairs(Sync.LOCATIONS) do
        Dispatcher:registerAction("readwise_browse_" .. loc, {
            category = "none", event = "ReadwiseBrowse", arg = loc,
            title = T(_("Readwise: browse %1"), NAMES[loc]), general = true,
        })
    end
    self:addLinkButtons()
end

--- "Add to Reader" and "Add to Reader Shortlist" in the menu KOReader shows when you tap a
-- web link. The numbers put them next to each other, after Copy and Show QR code.
function Readwise:addLinkButtons()
    local link = self.ui.link -- only while reading
    if not link or not link.addToExternalLinkDialog then return end
    local function add(idx, text, location)
        link:addToExternalLinkDialog(idx, function(this, link_url)
            return {
                text = text,
                callback = function()
                    UIManager:close(this.external_link_dialog)
                    self:saveLink(link_url, location)
                end,
                show_in_dialog_func = function(url)
                    return self:hasToken() and url:match("^[hH][tT][tT][pP][sS]?://") ~= nil
                end,
            }
        end)
    end
    add("21_readwise", _("Add to Reader"))
    add("22_readwise_shortlist", _("Add to Reader Shortlist"), "shortlist")
end

--- Save a tapped link now if we're online, otherwise (or if that fails) at the next sync.
function Readwise:saveLink(url, location)
    if not NetworkMgr:isOnline() then
        self.lib:queueSave(url, location)
        notify(_("Offline: the link will be added at the next sync"))
        return
    end
    local busy = InfoMessage:new{ text = _("Adding to Reader…") }
    UIManager:show(busy)
    UIManager:forceRePaint()
    local ran, result, err = pcall(function()
        return self:getSync():saveLink(url, location, "quick")
    end)
    UIManager:close(busy)
    if not ran then
        logger.warn("Readwise: saving a link failed", result)
        result, err = nil, "error"
    end
    if result == "not_moved" then
        notify(_("Added to Reader, but not moved to Shortlist"))
    elseif result and location then
        notify(_("Added to Reader Shortlist"))
    elseif result == "exists" then
        notify(_("Already in Reader"))
    elseif result then
        notify(_("Added to Reader"))
    elseif err == "refused" then
        UIManager:show(InfoMessage:new{ text = T(_("Reader didn't accept this link:\n%1"), url) })
    else
        self.lib:queueSave(url, location)
        notify(_("Couldn't add it now: will try again at the next sync"))
    end
end

function Readwise:onReadwiseBrowse(location)
    self:browse(location or "later")
    return true
end

-- Helpers -----------------------------------------------------------------

function Readwise:getSync()
    return Sync:new(self.lib, API:new(self.lib:get("token")), {
        is_open = function(path)
            return self.ui.document ~= nil and self.ui.document.file == path
        end,
        is_used = function(path)
            return require("docsettings"):hasSidecarFile(path) and true or false
        end,
        delete_file = function(path)
            local FileManager = require("apps/filemanager/filemanager")
            FileManager:deleteFile(path, true)
        end,
        set_cover = function(path, data, ext, info)
            return self:setCover(path, data, ext, info)
        end,
        stamp_cover = function(path, minutes, ours_size) return self:stampCover(path, minutes, ours_size) end,
        epubs = function() return self:findEpubs() end,
        same_content = function(a, b)
            a.md5 = a.md5 or util.partialMD5(a.file)
            b.md5 = b.md5 or util.partialMD5(b.file)
            return a.md5 ~= nil and a.md5 == b.md5
        end,
        canonical = require("ffi/util").realpath,
        move_file = function(from, to) return self:moveFile(from, to) end,
        files_moved = function(moved) self:filesMoved(moved) end,
        uploads = function()
            local path = require("datastorage"):getSettingsDir() .. "/readwisebooks.lua"
            local list = {}
            if require("libs/libkoreader-lfs").attributes(path, "mode") ~= "file" then return list end
            for _, up in pairs(require("luasettings"):open(path):readSetting("uploads") or {}) do
                if up.state == "started" or up.state == "processing" or up.state == "done"
                        or up.state == "have" then
                    table.insert(list, up)
                end
            end
            return list
        end,
    })
end

--- All EPUBs in KOReader's home folder, the device's storage and the download folder, with what
-- KOReader knows about them.
function Readwise:findEpubs()
    local Device = require("device")
    local realpath = require("ffi/util").realpath
    local dirs = { self.lib:getDirectory(), G_reader_settings:readSetting("home_dir") }
    if Device.home_dir and not Device:isDesktop() then table.insert(dirs, Device.home_dir) end
    local list = Epubs.find(dirs, realpath)
    self.lib:set("epub_info", Epubs.addInfo(list, self.lib:get("epub_info")))
    local DocSettings = require("docsettings")
    local read = {}
    for __, item in ipairs(require("readhistory").hist or {}) do
        if item.file then read[realpath(item.file) or item.file] = item.time end
    end
    local open = self.ui.document and realpath(self.ui.document.file)
    for __, e in ipairs(list) do
        e.open = e.file == open or nil
        e.opened = DocSettings:hasSidecarFile(e.file) and true or nil
        e.last_read = read[e.file]
        if e.opened then
            local ds = e.open and self.ui.doc_settings or DocSettings:open(e.file)
            e.percent = ds:readSetting("percent_finished")
            local notes = e.open and self.ui.annotation and self.ui.annotation.annotations
                or ds:readSetting("annotations") or {}
            e.highlights = 0
            for ___, note in ipairs(notes) do
                if note.drawer then e.highlights = e.highlights + 1 end
            end
        end
    end
    return list
end

--- Move a downloaded file together with KOReader's data for it (position, highlights, cover).
-- @return true if it was moved
function Readwise:moveFile(from, to)
    local DocSettings = require("docsettings")
    if not DocSettings.updateLocation then return false end -- an old KOReader: files stay put
    local canonical = require("ffi/util").realpath(from) or from
    if not os.rename(from, to) then return false end
    local ok, err = pcall(DocSettings.updateLocation, from, to)
    if not ok then
        logger.warn("Readwise: moving the reading data failed", err)
        os.rename(to, from)
        return false
    end
    -- history and collections go by the real path, which can't be looked up any more later
    Readwise.real_paths = Readwise.real_paths or {}
    Readwise.real_paths[from] = canonical
    return true
end

--- Tell KOReader's history and collections about moved files, one write per folder.
function Readwise:filesMoved(moved)
    local realpath = require("ffi/util").realpath
    local by_folder = {}
    for __, m in ipairs(moved) do
        local folder = m.to:match("^(.*)/")
        folder = realpath(folder) or folder
        by_folder[folder] = by_folder[folder] or {}
        by_folder[folder][(Readwise.real_paths or {})[m.from] or m.from] = true
    end
    Readwise.real_paths = nil
    for folder, files in pairs(by_folder) do
        for __, name in ipairs({ "readhistory", "readcollection" }) do
            local ok, err = pcall(function() require(name):updateItems(files, folder) end)
            if not ok then logger.warn("Readwise: moved files not updated in", name, err) end
        end
    end
end

--- Move files whose location changed since they were saved, such as a document that was
-- archived while it was open. Many at once (after updating from a version without folders)
-- wait for the next sync, which shows progress.
function Readwise:sortFewIntoFolders()
    local sync = self:getSync()
    local list = sync:misplaced()
    if #list == 0 or #list > 10 then return end
    if sync:sortIntoFolders(list) > 0 then
        self:updateCollections()
        self:refreshFileManager()
    end
end

Readwise.COVER_W, Readwise.COVER_H, Readwise.COVER_IMG_H = 480, 640, 360

--- A font face at a size in cover pixels. Font sizes are scaled by screen DPI; undo that so
-- covers look the same everywhere.
local function coverFace(file, px)
    local dpi = require("device").screen:scaleBySize(1000) / 1000
    return require("ui/font"):getFace(file, math.max(1, math.floor(px / dpi + 0.5)))
end

--- "8 min", or "1 h 12 min".
function Readwise.timeText(minutes)
    if minutes < 60 then return T(_("%1 min"), minutes) end
    local h, m = math.floor(minutes / 60), minutes % 60
    return m == 0 and T(_("%1 h"), h) or T(_("%1 h %2 min"), h, m)
end

--- Draw the reading time on a cover, in the corner of its image area.
function Readwise:drawTime(bb, minutes)
    local Blitbuffer = require("ffi/blitbuffer")
    local text = require("ui/widget/textwidget"):new{ text = Readwise.timeText(minutes),
        face = coverFace("NotoSans-Bold.ttf", 34), fgcolor = Blitbuffer.COLOR_WHITE }
    local size = text:getSize()
    local w, h, border, margin = size.w + 28, size.h + 4, 3, 14
    local x, y = Readwise.COVER_W - w - margin, Readwise.COVER_IMG_H - h - margin
    bb:paintRect(x - border, y - border, w + 2 * border, h + 2 * border, Blitbuffer.COLOR_WHITE)
    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_BLACK)
    text:paintTo(bb, x + 14, y + 2)
    text:free()
end

--- Add the reading time to a cover drawn by an earlier version. A cover that isn't ours (its
-- size isn't `ours_size`) is left alone.
-- @return the file's new size, or nil
function Readwise:stampCover(path, minutes, ours_size)
    local cover = require("docsettings"):findCustomCoverFile(path)
    if not cover or not cover:match("%.png$") or lfs.attributes(cover, "size") ~= ours_size then return nil end
    local tmp = cover:gsub("[^/]*$", "") .. "readwise-cover.png"
    local ok, written = pcall(function()
        local bb = require("ui/renderimage"):renderImageFile(cover, false)
        if not bb then return false end
        local ours = bb:getWidth() == Readwise.COVER_W and bb:getHeight() == Readwise.COVER_H
        if ours then
            self:drawTime(bb, minutes)
            bb:writePNG(tmp)
        end
        bb:free()
        return ours and lfs.attributes(tmp, "mode") == "file"
    end)
    if not ok then logger.warn("Readwise: could not add the reading time to a cover", written) end
    if not (ok and written and os.rename(tmp, cover)) then
        os.remove(tmp)
        return nil
    end
    Readwise.new_covers = Readwise.new_covers or {}
    table.insert(Readwise.new_covers, path)
    return lfs.attributes(cover, "size")
end

--- Draw a book-like cover: the image on top (cropped to fill), then the site name and
-- the title. Grayscale on e-ink, color on color screens. Without image `data`, the top is a
-- placeholder: a muted color picked from the site name, with its first letter.
-- @return true if written to `out_path`
function Readwise:drawCover(data, info, out_path)
    local Blitbuffer = require("ffi/blitbuffer")
    local RenderImage = require("ui/renderimage")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local TextWidget = require("ui/widget/textwidget")
    local Screen = require("device").screen
    local W, H, IMG_H, PAD = Readwise.COVER_W, Readwise.COVER_H, Readwise.COVER_IMG_H, 22
    local color = Screen.isColorEnabled and Screen:isColorEnabled()
    local face = coverFace
    local img
    if data then
        img = RenderImage:renderImageData(data, #data, false)
        if not img then return false end
    end
    local bb = Blitbuffer.new(W, H, color and Blitbuffer.TYPE_BBRGB24 or Blitbuffer.TYPE_BB8)
    bb:fill(Blitbuffer.COLOR_WHITE)
    if img then
        local iw, ih = img:getWidth(), img:getHeight()
        local scale = math.max(W / iw, IMG_H / ih)
        local sw, sh = math.max(W, math.ceil(iw * scale)), math.max(IMG_H, math.ceil(ih * scale))
        img = RenderImage:scaleBlitBuffer(img, sw, sh, true)
        bb:blitFrom(img, 0, 0, math.floor((sw - W) / 2), math.floor((sh - IMG_H) / 2), W, IMG_H)
        img:free()
    else
        self:drawPlaceholder(bb, W, IMG_H, info, color, face)
    end
    if info.minutes then self:drawTime(bb, info.minutes) end
    bb:paintRect(0, IMG_H, W, 3, Blitbuffer.COLOR_BLACK)
    local y = IMG_H + PAD
    local site = info.site or info.author
    if site and site ~= "" then
        local w = TextWidget:new{ text = site:upper(), face = face("NotoSans-Regular.ttf", 20),
            max_width = W - 2 * PAD, fgcolor = Blitbuffer.COLOR_DARK_GRAY }
        w:paintTo(bb, PAD, y)
        y = y + w:getSize().h + 6
        w:free()
    end
    local title = TextBoxWidget:new{ text = info.title or "", face = face("NotoSans-Bold.ttf", 38),
        width = W - 2 * PAD, height = H - y - PAD, height_overflow_show_ellipsis = true }
    title:paintTo(bb, PAD, y)
    title:free()
    local ok = pcall(bb.writePNG, bb, out_path)
    bb:free()
    return ok and lfs.attributes(out_path, "mode") == "file"
end

Readwise.PLACEHOLDER_GRAYS = { 0x30, 0x4C, 0x68, 0x3C, 0x58, 0x74, 0x44, 0x60 } -- for e-ink
Readwise.PLACEHOLDER_COLORS = { -- muted, dark enough for a white letter
    { 52, 78, 110 }, { 98, 58, 92 }, { 40, 96, 80 }, { 128, 70, 44 },
    { 70, 70, 74 }, { 66, 64, 128 }, { 112, 52, 56 }, { 30, 100, 110 },
}

--- Fill the image area of a cover with a color picked from the site name and its first letter.
function Readwise:drawPlaceholder(bb, w, h, info, color, face)
    local Blitbuffer = require("ffi/blitbuffer")
    local TextWidget = require("ui/widget/textwidget")
    local name = info.site or info.author or info.title or "?"
    if name == "" then name = info.title or "?" end
    local hash = 0
    for i = 1, #name do hash = (hash * 31 + name:byte(i)) % 2147483647 end
    local pick = hash % #Readwise.PLACEHOLDER_COLORS + 1
    if color then
        local c = Readwise.PLACEHOLDER_COLORS[pick]
        bb:paintRectRGB32(0, 0, w, h, Blitbuffer.ColorRGB32(c[1], c[2], c[3], 0xFF))
    else
        bb:paintRect(0, 0, w, h, Blitbuffer.Color8(Readwise.PLACEHOLDER_GRAYS[pick]))
    end
    -- the first letter (or digit) of the name, large and centered
    local bare = name:gsub("^[Tt]he%s+", ""):gsub("^[^%w\128-\255]+", "")
    local letter = require("util").splitToChars(bare)[1] or "?"
    letter = letter:upper()
    local t = TextWidget:new{ text = letter, face = face("NotoSans-Bold.ttf", 190), fgcolor = Blitbuffer.COLOR_WHITE }
    local size = t:getSize()
    t:paintTo(bb, math.floor((w - size.w) / 2), math.floor((h - size.h) / 2))
    t:free()
end

--- Save a cover for `path`: image `data` (or a placeholder when nil) with the title.
-- An existing custom cover (e.g. one you chose yourself) is kept, unless info.replace, or
-- info.ours_size matches its size (it's the one we wrote).
-- @return "set", size of the file written | "exists" | nil on failure
function Readwise:setCover(path, data, ext, info)
    local DocSettings = require("docsettings")
    info = info or {}
    local existing = DocSettings:findCustomCoverFile(path)
    if existing and not (info.replace
            or (info.ours_size and lfs.attributes(existing, "size") == info.ours_size)) then
        return "exists"
    end
    local dir = DocSettings:getSidecarDir(path)
    require("util").makePath(dir)
    local tmp = dir .. "/readwise-cover.png"
    local ok, drawn = pcall(self.drawCover, self, data, info, tmp)
    if not ok then logger.warn("Readwise: could not draw cover", drawn) end
    local out
    if ok and drawn then
        if existing then os.remove(existing) end
        out = dir .. "/cover.png"
        os.rename(tmp, out)
    elseif data then
        -- fall back to the plain image
        os.remove(tmp)
        if existing then os.remove(existing) end
        out = dir .. "/cover." .. ext
        local fh = io.open(out, "wb")
        if not fh then return nil end
        fh:write(data)
        fh:close()
    else
        os.remove(tmp)
        return nil
    end
    Readwise.new_covers = Readwise.new_covers or {}
    table.insert(Readwise.new_covers, path)
    return "set", lfs.attributes(out, "size")
end

--- Make the file browser and collections pick up new covers.
function Readwise:announceCovers()
    if not Readwise.new_covers then return end
    for __, path in ipairs(Readwise.new_covers) do
        UIManager:broadcastEvent(Event:new("InvalidateMetadataCache", path))
    end
    Readwise.new_covers = nil
    UIManager:broadcastEvent(Event:new("BookMetadataChanged"))
end

--- Update the "Readwise · …" collections in KOReader. Never fails loudly.
function Readwise:updateCollections()
    local ok, res, err = pcall(function()
        return Collections.update(self.lib, require("readcollection"), Sync.LOCATIONS, NAMES,
            require("ffi/util").realpath)
    end)
    if not ok then
        logger.warn("Readwise: could not update collections", res)
    elseif res == nil then
        logger.info("Readwise: collections not updated:", err)
    end
end

--- Menu: your own collections.
function Readwise:customCollectionItems()
    local items = {
        needs_refresh = true,
        refresh_func = function() return self:customCollectionItems() end,
        {
            text = _("New: choose tags and location"),
            sub_item_table_func = function() return self:newCollectionItems() end,
        },
        {
            text = _("New: type a query"),
            keep_menu_open = true,
            separator = true,
            callback = function(touchmenu)
                self:editCollection(nil, "", "", function() self:refreshMenu(touchmenu) end)
            end,
        },
    }
    for __, c in ipairs(self.lib:get("custom_collections") or {}) do
        table.insert(items, {
            text = string.format("%s (%d)", c.name, Collections.count(self.lib, c.query)),
            help_text = c.query,
            keep_menu_open = true,
            callback = function(touchmenu)
                self:editCollection(c.name, c.name, c.query, function() self:refreshMenu(touchmenu) end)
            end,
        })
    end
    return items
end

--- Rebuild the menu page that's showing.
function Readwise:refreshMenu(touchmenu)
    if touchmenu and touchmenu.item_table and touchmenu.item_table.refresh_func then
        touchmenu.item_table = touchmenu.item_table.refresh_func()
        touchmenu:updateItems(1)
    end
end

--- Menu: tick tags and choose a location for a new collection.
function Readwise:newCollectionItems()
    local chosen, location = {}, nil
    local counts, tags = {}, {}
    for __, entry in pairs(self.lib:allDocs()) do
        for ___, tag in ipairs(entry.tags or {}) do
            if not counts[tag] then table.insert(tags, tag) end
            counts[tag] = (counts[tag] or 0) + 1
        end
    end
    table.sort(tags, function(a, b)
        if a:lower() ~= b:lower() then return a:lower() < b:lower() end
        return a < b
    end)
    local function ticked()
        local list = {}
        for __, tag in ipairs(tags) do if chosen[tag] then table.insert(list, tag) end end
        return list
    end
    local function locationItem(loc)
        return {
            text = loc and NAMES[loc] or _("Any"),
            radio = true,
            checked_func = function() return location == loc end,
            callback = function() location = loc end,
        }
    end
    local location_items = { locationItem(nil) }
    for __, loc in ipairs(Sync.LOCATIONS) do table.insert(location_items, locationItem(loc)) end
    local items = {
        {
            text = _("Create collection"),
            enabled_func = function() return location ~= nil or next(chosen) ~= nil end,
            keep_menu_open = true,
            callback = function(touchmenu)
                local list = ticked()
                local name = table.concat(list, " + ")
                if name == "" then
                    name = T(_("My %1"), NAMES[location])
                elseif location then
                    name = name .. " (" .. NAMES[location] .. ")"
                end
                self:editCollection(nil, name, Query.build(list, location), function() touchmenu:backToUpperMenu() end)
            end,
        },
        {
            text_func = function() return T(_("Location: %1"), location and NAMES[location] or _("any")) end,
            sub_item_table = location_items,
            separator = true,
        },
    }
    if #tags == 0 then
        table.insert(items, { text = _("No tags yet: sync first"), enabled = false })
    end
    for __, tag in ipairs(tags) do
        table.insert(items, {
            text = string.format("%s (%d)", tag, counts[tag]),
            checked_func = function() return chosen[tag] == true end,
            callback = function() chosen[tag] = not chosen[tag] or nil end,
        })
    end
    return items
end

--- Dialog for a collection's name and query.
-- @param old_name the collection to change, nil for a new one
-- @param on_done called after it's saved or deleted
function Readwise:editCollection(old_name, name, query, on_done)
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local dialog
    local function save()
        local fields = dialog:getFields()
        local custom, err = Collections.checkCustom(fields[1], fields[2], NAMES)
        if not custom then
            UIManager:show(InfoMessage:new{ text = err })
            return
        end
        local function store()
            Collections.setCustom(self.lib, custom, old_name)
            self:updateCollections()
            UIManager:close(dialog)
            on_done()
            local n = Collections.count(self.lib, custom.query)
            UIManager:show(InfoMessage:new{
                text = n > 0 and T(_("Saved. Documents in \"%1\": %2"), custom.name, n)
                    or T(_("Saved. No document on this device matches yet; \"%1\" appears in KOReader's collections when one does."), custom.name),
            })
        end
        for __, c in ipairs(self.lib:get("custom_collections") or {}) do
            if c.name:lower() == custom.name:lower() and c.name ~= old_name then
                UIManager:show(ConfirmBox:new{
                    text = T(_("Replace the collection \"%1\"?"), c.name),
                    ok_text = _("Replace"),
                    ok_callback = store,
                })
                return
            end
        end
        store()
    end
    local buttons = {{
        { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
        { text = _("Save"), callback = save },
    }}
    if old_name then
        table.insert(buttons[1], 2, {
            text = _("Delete"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = T(_("Delete the collection \"%1\"? The documents stay."), old_name),
                    ok_text = _("Delete"),
                    ok_callback = function()
                        Collections.removeCustom(self.lib, old_name)
                        self:updateCollections()
                        UIManager:close(dialog)
                        on_done()
                    end,
                })
            end,
        })
    end
    dialog = MultiInputDialog:new{
        title = old_name and _("Change collection") or _("New collection"),
        fields = {
            { description = _("Name"), text = name, hint = _("Tech news") },
            { description = _("Query"), text = query, hint = "tag:tech AND tag:news AND location:shortlist" },
        },
        buttons = buttons,
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Delete a document's local copy and its images.
function Readwise:deleteLocal(entry)
    self:getSync():removeLocal(entry)
    self.lib:flush()
end

function Readwise:hasToken()
    local token = self.lib:get("token")
    return token ~= nil and token ~= ""
end

function Readwise:requireToken()
    if self:hasToken() then return true end
    UIManager:show(InfoMessage:new{
        text = _("Set your Readwise access token first:\nReadwise menu › Settings › Access token.\n\nGet it at readwise.io/access_token"),
    })
    return false
end

function Readwise:currentEntry()
    if not self.ui.document then return nil end
    return self.lib:findByPath(self.ui.document.file)
end

function Readwise:getLastPercent()
    if self.ui.paging then return self.ui.paging:getLastPercent() end
    if self.ui.rolling then return self.ui.rolling:getLastPercent() end
    return nil
end

function Readwise:openFile(path)
    if self.ui.document then
        self.ui:switchDocument(path)
    else
        require("apps/reader/readerui"):showReader(path)
    end
end

function Readwise:refreshFileManager()
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then FileManager.instance:onRefresh() end
end

-- Menu --------------------------------------------------------------------

function Readwise:addToMainMenu(menu_items)
    local browse_items = {}
    for __, loc in ipairs(Sync.LOCATIONS) do
        table.insert(browse_items, {
            text = NAMES[loc],
            callback = function() self:browse(loc) end,
        })
    end

    local function moveItem(loc)
        return {
            text = T(_("Move to %1"), NAMES[loc]),
            enabled_func = function()
                local e = self:currentEntry()
                return e ~= nil and e.location ~= loc
            end,
            callback = function() self:moveCurrent(loc) end,
        }
    end

    local location_items = {}
    for __, loc in ipairs(Sync.LOCATIONS) do
        table.insert(location_items, {
            text = NAMES[loc],
            checked_func = function() return self.lib:get("locations")[loc] == true end,
            callback = function()
                local locs = self.lib:get("locations")
                locs[loc] = not locs[loc] or nil
                if locs[loc] and loc == "archive" then
                    UIManager:show(InfoMessage:new{
                        text = _("Archive can contain a lot of documents. The first sync may take a long time."),
                    })
                end
                self.lib:set("locations", locs)
            end,
        })
    end

    local cap_items = {}
    for __, n in ipairs({ 25, 50, 100, 200, 0 }) do
        table.insert(cap_items, {
            text = n == 0 and _("All (can be thousands)") or T(_("Newest %1"), n),
            radio = true,
            checked_func = function() return (self.lib:get("max_per_location") or 0) == n end,
            callback = function() self.lib:set("max_per_location", n) end,
        })
    end

    local function toggle(text, key)
        return {
            text = text,
            checked_func = function() return self.lib:get(key) == true end,
            callback = function() self.lib:set(key, not self.lib:get(key)) end,
        }
    end

    local items = {
        {
            text = _("Sync now"),
            callback = function() self:onReadwiseSync() end,
        },
        {
            text = _("Browse"),
            sub_item_table = browse_items,
        },
        {
            text = _("Current document"),
            enabled_func = function() return self:currentEntry() ~= nil end,
            sub_item_table = {
                {
                    text = _("Archive"),
                    enabled_func = function()
                        local e = self:currentEntry()
                        return e ~= nil and e.location ~= "archive"
                    end,
                    callback = function() self:moveCurrent("archive") end,
                },
                moveItem("later"),
                moveItem("shortlist"),
                moveItem("new"),
                {
                    text = _("Send progress and highlights now"),
                    callback = function() self:pushCurrent(true) end,
                },
            },
        },
        {
            part = "folder",
            text = _("Open Readwise folder"),
            callback = function() self:goToFolder() end,
        },
        {
            text = _("Duplicate EPUBs"),
            callback = function() self:showDuplicates() end,
        },
        {
            text = _("Check for updates"),
            keep_menu_open = true,
            callback = function() self:checkForUpdates() end,
        },
        {
            part = "settings",
            text = _("Settings"),
            sub_item_table = {
                {
                    text_func = function()
                        return self:hasToken() and _("Access token (set)") or _("Access token (not set)")
                    end,
                    keep_menu_open = true,
                    callback = function(touchmenu) self:editToken(touchmenu) end,
                },
                {
                    text = _("Test connection"),
                    callback = function() self:testConnection() end,
                },
                {
                    text = _("Locations to download"),
                    sub_item_table = location_items,
                },
                {
                    text_func = function()
                        local n = self.lib:get("max_per_location") or 0
                        return T(_("Documents per location: %1"), n == 0 and _("all") or n)
                    end,
                    sub_item_table = cap_items,
                },
                {
                    text_func = function() return T(_("Download folder: %1"), self.lib:getDirectory()) end,
                    keep_menu_open = true,
                    callback = function(touchmenu) self:chooseFolder(touchmenu) end,
                },
                {
                    text = _("Images"),
                    sub_item_table = {
                        toggle(_("Download images"), "images"),
                        {
                            text = _("Also in emails and newsletters"),
                            enabled_func = function() return self.lib:get("images") == true end,
                            checked_func = function() return self.lib:get("images_email") == true end,
                            callback = function()
                                local on = not self.lib:get("images_email")
                                self.lib:set("images_email", on)
                                if on then
                                    UIManager:show(InfoMessage:new{
                                        text = _("Images in newsletters often include trackers, which tell the sender when you opened it."),
                                    })
                                end
                            end,
                        },
                        toggle(_("Covers from Readwise"), "covers"),
                        {
                            text = _("Added at next sync, also to unopened ones"),
                            enabled = false,
                        },
                    },
                },
                {
                    text = _("KOReader collections"),
                    sub_item_table = {
                        {
                            text = _("Collection for each location"),
                            checked_func = function() return self.lib:get("collections") == true end,
                            callback = function()
                                self.lib:set("collections", not self.lib:get("collections"))
                                self:updateCollections()
                            end,
                        },
                        {
                            text = _("Collection for each tag"),
                            enabled_func = function() return self.lib:get("collections") == true end,
                            checked_func = function() return self.lib:get("tag_collections") == true end,
                            callback = function()
                                self.lib:set("tag_collections", not self.lib:get("tag_collections"))
                                self:updateCollections()
                            end,
                        },
                        {
                            text = _("Collection for books (PDFs and EPUBs)"),
                            enabled_func = function() return self.lib:get("collections") == true end,
                            checked_func = function() return self.lib:get("book_collection") == true end,
                            callback = function()
                                self.lib:set("book_collection", not self.lib:get("book_collection"))
                                self:updateCollections()
                            end,
                        },
                        {
                            text_func = function()
                                local n = #(self.lib:get("custom_collections") or {})
                                return n == 0 and _("Custom collections") or T(_("Custom collections: %1"), n)
                            end,
                            sub_item_table_func = function() return self:customCollectionItems() end,
                        },
                    },
                },
                toggle(_("Download PDFs and EPUBs"), "include_pdf_epub"),
                {
                    text = _("Download unfinished EPUBs from any location"),
                    help_text = _("EPUBs in your Readwise account that you haven't started or are still reading are downloaded at every sync, also from locations that aren't synced, except the archive. They stay on this device until you archive them."),
                    enabled_func = function() return self.lib:get("include_pdf_epub") == true end,
                    checked_func = function() return self.lib:get("unfinished_epubs") == true end,
                    callback = function() self.lib:set("unfinished_epubs", not self.lib:get("unfinished_epubs")) end,
                },
                toggle(_("Archive in Readwise when marked finished"), "archive_when_finished"),
                toggle(_("Delete local copy when archived"), "delete_when_archived"),
                toggle(_("Send progress and highlights on close"), "sync_on_close"),
                {
                    text = _("Re-download everything on next sync"),
                    keep_menu_open = true,
                    callback = function()
                        UIManager:show(ConfirmBox:new{
                            text = _("Forget the last sync time? The next sync will check all documents again. Files you already have are kept."),
                            ok_callback = function() self.lib:set("last_sync", nil) end,
                        })
                    end,
                },
            },
        },
    }
    local books = self:books()
    if books then self:addBooksToMenu(items, books) end
    menu_items.readwise = {
        text = books and _("Readwise") or _("Readwise Reader"),
        sorting_hint = "tools",
        sub_item_table = items,
    }
end

--- The Books to Readwise plugin, if it's there and its menu and sync can be part of this one.
-- KOReader names plugins after their folder, which was readwisebooks.koplugin up to 1.15.0.
function Readwise:books()
    for __, name in ipairs({ "bookstoreadwise", "readwisebooks" }) do
        local books = self.ui[name]
        if books and books.menuParts and books.runSync then return books end
    end
    return nil
end

--- Make the menu one for both plugins: syncs for both and each, Match books, and the settings
-- for articles and books in submenus (the token is shared).
function Readwise:addBooksToMenu(items, books)
    local parts = books:menuParts()
    table.insert(items, 2, { text = _("Sync articles only"), callback = function() self:onReadwiseSyncArticles() end })
    table.insert(items, 3, { text = _("Sync books only"), callback = function() books:syncNow() end, separator = true })
    local settings, at
    for i, item in ipairs(items) do
        if item.part == "folder" then at = i end
        if item.part == "settings" then settings = item end
    end
    table.insert(items, at + 1, parts.match)
    if parts.finished then table.insert(items, at + 2, parts.finished) end
    table.insert(items, parts.last_sync)
    local all = settings.sub_item_table
    settings.sub_item_table = {
        all[1], all[2], -- the token, and testing it
        { text = _("Articles"), sub_item_table = { unpack(all, 3) } },
        { text = _("Books"), sub_item_table = parts.settings },
    }
end

-- Settings ----------------------------------------------------------------

function Readwise:editToken(touchmenu)
    local dialog
    dialog = InputDialog:new{
        title = _("Readwise access token"),
        description = _("Get it at readwise.io/access_token"),
        input = self.lib:get("token") or "",
        buttons = {{
            {
                text = _("Cancel"), id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Save"), is_enter_default = true,
                callback = function()
                    local token = (dialog:getInputText() or ""):gsub("%s", "")
                    UIManager:close(dialog)
                    self.lib:set("token", token)
                    if touchmenu then touchmenu:updateItems() end
                    if token ~= "" then self:testConnection() end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Readwise:testConnection()
    if not self:requireToken() then return end
    NetworkMgr:runWhenOnline(function()
        local ok, code = API:new(self.lib:get("token")):checkAuth()
        UIManager:show(InfoMessage:new{
            text = ok and _("Connected to Readwise.")
                or T(_("Could not connect to Readwise (%1). Check the token."), tostring(code or "network error")),
        })
    end)
end

function Readwise:chooseFolder(touchmenu)
    require("ui/downloadmgr"):new{
        onConfirm = function(path)
            self.lib:set("directory", path .. "/Readwise")
            if touchmenu then touchmenu:updateItems() end
        end,
    }:chooseDir()
end

function Readwise:goToFolder()
    local dir = self.lib:getDirectory()
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(dir, "mode") ~= "directory" then
        UIManager:show(InfoMessage:new{ text = _("Nothing downloaded yet. Run Sync now first.") })
        return
    end
    if self.ui.document then self.ui:onClose() end
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then
        FileManager.instance:reinit(dir)
    else
        FileManager:showFiles(dir)
    end
end

-- Sync --------------------------------------------------------------------

--- The sync of articles, online and in Trapper:wrap.
-- @return the summary's lines, or nil, an error text and "aborted" if you stopped it
function Readwise:runSync()
    self.syncing = true
    local ok, stats, err = pcall(function()
        -- save any pending progress/highlights for the open document first
        if self:currentEntry() then self:collectCurrent() end
        return self:getSync():syncAll(function(text) return Trapper:info(text) end)
    end)
    self.syncing = nil
    if not ok then stats, err = nil, stats end
    Trapper:clear()
    if not stats then return nil, T(_("Readwise sync failed: %1"), tostring(err)), err end
    self:updateCollections()
    self:announceCovers()
    local lines = { T(_("Downloaded: %1"), stats.downloaded) }
    if (stats.images or 0) > 0 then table.insert(lines, T(_("Images added to: %1"), stats.images)) end
    if (stats.covers or 0) > 0 then table.insert(lines, T(_("Covers added: %1"), stats.covers)) end
    if (stats.times or 0) > 0 then table.insert(lines, T(_("Reading time added to covers: %1"), stats.times)) end
    if stats.sent > 0 then table.insert(lines, T(_("Changes sent: %1"), stats.sent)) end
    if stats.removed > 0 then table.insert(lines, T(_("Removed (archived): %1"), stats.removed)) end
    if (stats.trimmed or 0) > 0 then
        table.insert(lines, T(_("Older unread copies removed: %1"), stats.trimmed))
    end
    if (stats.copies_removed or 0) > 0 then
        table.insert(lines, T(_("Unopened duplicate EPUBs removed: %1"), stats.copies_removed))
    end
    if (stats.duplicates or 0) > 0 then
        table.insert(lines, T(_("Books with more than one EPUB: %1 (see Readwise › Duplicate EPUBs)"), stats.duplicates))
    end
    if (stats.sorted or 0) > 0 then table.insert(lines, T(_("Moved to their location's folder: %1"), stats.sorted)) end
    if stats.failed > 0 then table.insert(lines, T(_("Failed: %1"), stats.failed)) end
    local queued = #self.lib:queue()
    if queued > 0 then table.insert(lines, T(_("Still queued: %1"), queued)) end
    return table.concat(lines, "\n")
end

function Readwise:onReadwiseSyncArticles()
    if not self:requireToken() then return true end
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local text, err_text, err = self:runSync()
            if text then
                UIManager:show(InfoMessage:new{ text = _("Readwise sync complete") .. "\n\n" .. text, timeout = 4 })
                self:refreshFileManager()
            elseif err ~= "aborted" then
                UIManager:show(InfoMessage:new{ text = err_text })
            end
        end)
    end)
    return true
end

--- Sync now: books (quick) and then articles, or just articles without the Books plugin.
-- Trouble with one doesn't keep the other from syncing; stopping it stops both.
function Readwise:onReadwiseSync()
    local books = self:books()
    if not books then return self:onReadwiseSyncArticles() end
    if not self:requireToken() then return true end
    books:prepareSync(function()
        NetworkMgr:runWhenOnline(function()
            Trapper:wrap(function()
                local books_text, books_error, err = books:runSync()
                if err == "aborted" then return end
                local text, articles_error
                text, articles_error, err = self:runSync()
                if err == "aborted" then articles_error = _("Stopped.") end
                UIManager:show(InfoMessage:new{
                    text = _("Books") .. "\n" .. (books_text or books_error)
                        .. "\n\n" .. _("Articles") .. "\n" .. (text or articles_error),
                })
                if text then self:refreshFileManager() end
            end)
        end)
    end)
    return true
end

--- Send queued changes in the background if we're already online (never prompts for Wi-Fi).
function Readwise:flushIfOnline(show_result)
    if not self:hasToken() or #self.lib:queue() == 0 then return end
    if not NetworkMgr:isOnline() then
        if show_result then notify(_("Offline: changes queued for next sync")) end
        return
    end
    local lib, token = self.lib, self.lib:get("token")
    UIManager:scheduleIn(0.5, function()
        local ok, sent, err = pcall(function()
            return Sync:new(lib, API:new(token)):flushQueue()
        end)
        if not ok then logger.warn("Readwise: queue flush failed", sent) return end
        if show_result then
            if err then
                notify(_("Readwise: will retry at next sync"))
            else
                notify(T(_("Readwise: %1 change(s) sent"), sent))
            end
        end
    end)
end

-- Updates -----------------------------------------------------------------

local UPDATE_ERRORS = {
    network_error = _("Couldn't reach GitHub. Check Wi-Fi and try again."),
    rate_limited = _("GitHub is busy (rate limit). Try again later."),
    bad_download = _("The download was damaged. Nothing was changed; try again."),
    old_koreader = _("This version of KOReader can't unpack the update. Update KOReader first, or copy the plugins over USB."),
    linked = _("The plugins are links to another folder (a development setup), so they're not updated from here."),
    restore_failed = _("The update failed, and a plugin couldn't be put back. It's in the folder plugins/.readwise-update/old: copy the plugins over USB again before restarting KOReader."),
}
local PLUGIN_NAMES = {
    ["readwise.koplugin"] = _("Readwise Reader"),
    ["bookstoreadwise.koplugin"] = _("Books to Readwise"),
}

local function updateError(err)
    UIManager:show(InfoMessage:new{
        text = UPDATE_ERRORS[err] or T(_("The update failed: %1. Nothing was changed."), tostring(err)),
    })
end

--- Run `fn` while `text` is on screen; errors become (nil, message).
local function withMessage(text, fn)
    local info = InfoMessage:new{ text = text }
    UIManager:show(info)
    UIManager:forceRePaint()
    local ok, res, err = pcall(fn)
    UIManager:close(info)
    if not ok then
        logger.warn("Readwise: update failed", res)
        return nil, res
    end
    return res, err
end

function Readwise:checkForUpdates()
    local Update = require("readwiseupdate")
    local plugins_dir = self.path:match("^(.*)/[^/]+/?$")
    NetworkMgr:runWhenOnline(function()
        local release, err = withMessage(_("Checking for updates…"), Update.latest)
        if not release then return updateError(err) end
        local installed = Update.installed(plugins_dir)
        local lines = {}
        for i = #installed, 1, -1 do
            local p = installed[i]
            table.insert(lines, T("%1: %2", PLUGIN_NAMES[p.name], p.version or _("older version")))
        end
        local versions = table.concat(lines, "\n")
        if not Update.needed(installed, release.version) then
            UIManager:show(InfoMessage:new{ text = _("You have the latest version.") .. "\n\n" .. versions })
            return
        end
        local notes = release.notes:gsub("%*%*", ""):gsub("\r", "")
        if #notes > 700 then notes = util.fixUtf8(notes:sub(1, 700), "") .. "…" end
        UIManager:show(ConfirmBox:new{
            text = T(_("Version %1 is available."), release.version) .. "\n\n" .. _("Installed:") .. "\n" .. versions
                .. "\n\n" .. notes,
            ok_text = #installed > 1 and _("Update both") or _("Update"),
            ok_callback = function() self:installUpdate(plugins_dir, release) end,
        })
    end)
end

function Readwise:installUpdate(plugins_dir, release)
    local Update = require("readwiseupdate")
    local installed = Update.installed(plugins_dir)
    NetworkMgr:runWhenOnline(function()
        local ok, err = withMessage(T(_("Installing version %1…"), release.version), function()
            return Update.install(plugins_dir, release)
        end)
        if not ok then return updateError(err) end
        Update.carryDisabled(installed, G_reader_settings:readSetting("plugins_disabled"))
        UIManager:askForRestart(T(_("Updated to version %1. Restart KOReader to use it."), release.version))
    end)
end

-- Browse ------------------------------------------------------------------

local function progressText(entry)
    local parts = {}
    if entry.reading_progress and entry.reading_progress > 0.005 then
        table.insert(parts, string.format("%d%%", math.floor(entry.reading_progress * 100 + 0.5)))
    end
    if not Sync.fileExists(entry.file) then
        table.insert(parts, "\u{2B07}") -- not downloaded yet
    end
    return table.concat(parts, " ")
end

function Readwise:browse(location)
    if not self:requireToken() then return end
    if NetworkMgr:isOnline() then
        local info = InfoMessage:new{ text = T(_("Loading %1…"), NAMES[location]) }
        UIManager:show(info)
        UIManager:forceRePaint()
        local ok, err = self:getSync():refreshLocation(location)
        UIManager:close(info)
        if not ok then
            notify(T(_("Showing saved list (%1)"), tostring(err)))
        end
    end
    self:showList(location)
end

function Readwise:showList(location)
    local entries = self.lib:docsInLocation(location)
    local items = {}
    for __, entry in ipairs(entries) do
        local subtitle = entry.author or entry.site_name
        table.insert(items, {
            text = subtitle and (entry.title .. " — " .. subtitle) or entry.title,
            mandatory = progressText(entry),
            entry = entry,
        })
    end
    if #items == 0 then
        table.insert(items, { text = _("No documents. Run Sync now, or check your connection."), dim = true })
    end
    local menu
    menu = Menu:new{
        title = T(_("Readwise · %1 (%2)"), NAMES[location], #entries),
        item_table = items,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuSelect = function(_menu, item)
            if not item.entry then return end
            self:openEntry(item.entry, menu)
        end,
        onMenuHold = function(_menu, item)
            if not item.entry then return end
            self:showDocActions(item.entry, location, menu)
        end,
    }
    UIManager:show(menu)
end

function Readwise:showDocActions(entry, location, menu)
    local dialog
    local buttons = {
        {{ text = _("Open"), callback = function() UIManager:close(dialog); self:openEntry(entry, menu) end }},
    }
    for __, loc in ipairs(Sync.LOCATIONS) do
        if loc ~= entry.location then
            table.insert(buttons, {{
                text = loc == "archive" and _("Archive") or T(_("Move to %1"), NAMES[loc]),
                callback = function()
                    UIManager:close(dialog)
                    self:moveEntry(entry, loc)
                    UIManager:close(menu)
                    self:showList(location)
                end,
            }})
        end
    end
    if Sync.fileExists(entry.file) then
        table.insert(buttons, {{
            text = _("Delete local copy"),
            callback = function()
                UIManager:close(dialog)
                self:deleteLocal(entry)
                self:updateCollections()
                UIManager:close(menu)
                self:showList(location)
            end,
        }})
    end
    dialog = ButtonDialog:new{ title = entry.title, buttons = buttons }
    UIManager:show(dialog)
end

function Readwise:openEntry(entry, menu)
    local file = Sync.fileExists(entry.file) and entry.file or self:getSync():findCopy(entry)
    if file then
        if menu then UIManager:close(menu) end
        self:openFile(file)
        return
    end
    NetworkMgr:runWhenOnline(function()
        local info = InfoMessage:new{ text = T(_("Downloading…\n%1"), entry.title) }
        UIManager:show(info)
        UIManager:forceRePaint()
        local path, err = self:getSync():downloadDocument(entry.id)
        UIManager:close(info)
        if not path then
            local msg = err == "no_content" and _("This document has no readable content (e.g. a video).")
                or err == "skipped" and _("PDF/EPUB downloads are turned off in Settings.")
                or T(_("Download failed: %1"), tostring(err))
            UIManager:show(InfoMessage:new{ text = msg })
            return
        end
        self:updateCollections()
        self:announceCovers()
        if menu then UIManager:close(menu) end
        self:openFile(path)
    end)
end

-- Duplicate EPUBs ---------------------------------------------------------

--- What sets a copy of a book apart: where it is, how far you read, and its highlights.
function Readwise:describeCopy(copy)
    local parts = {}
    if copy.open then table.insert(parts, _("open now")) end
    if copy.opened then
        table.insert(parts, T(_("read %1%"), math.floor((copy.percent or 0) * 100 + 0.5)))
        if copy.last_read then table.insert(parts, os.date("%Y-%m-%d", copy.last_read)) end
        if (copy.highlights or 0) > 0 then table.insert(parts, T(_("highlights: %1"), copy.highlights)) end
    else
        table.insert(parts, _("never opened"))
    end
    table.insert(parts, copy.id and _("downloaded from Readwise") or _("your own file"))
    return copy.file .. "\n" .. table.concat(parts, " · ")
end

--- List the books with more than one EPUB; tap one to choose the copy to keep.
function Readwise:showDuplicates()
    local info = InfoMessage:new{ text = _("Looking for duplicate EPUBs…") }
    UIManager:show(info)
    UIManager:forceRePaint()
    local groups = self:getSync():duplicateEpubs()
    UIManager:close(info)
    if #groups == 0 then
        UIManager:show(InfoMessage:new{ text = _("No duplicates: there's only one copy of each EPUB on this device.") })
        return
    end
    local items = {}
    local menu
    for __, group in ipairs(groups) do
        table.insert(items, { text = group[1].title or group[1].file:match("[^/]+$"),
            mandatory = T(_("%1 copies"), #group), group = group })
    end
    menu = Menu:new{
        title = _("Duplicate EPUBs"),
        subtitle = _("Tap a book to choose the copy to keep"),
        item_table = items,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        onMenuSelect = function(_menu, item) self:chooseCopy(item.group, menu) end,
    }
    UIManager:show(menu)
end

function Readwise:chooseCopy(group, menu)
    local lines, buttons = { group[1].title or "" }, {}
    local dialog
    for i, copy in ipairs(group) do
        table.insert(lines, i .. ". " .. self:describeCopy(copy))
        table.insert(buttons, {{
            text = i == 1 and T(_("Keep %1 (suggested)"), i) or T(_("Keep %1"), i),
            callback = function()
                UIManager:close(dialog)
                self:keepCopy(group, copy, menu)
            end,
        }})
    end
    table.insert(buttons, {{ text = _("Keep all"), callback = function() UIManager:close(dialog) end }})
    dialog = ButtonDialog:new{ title = table.concat(lines, "\n\n"), buttons = buttons }
    UIManager:show(dialog)
end

--- Delete the other copies, after asking.
function Readwise:keepCopy(group, kept, menu)
    local others, highlights = {}, 0
    for __, copy in ipairs(group) do
        if copy ~= kept then
            if copy.open then
                UIManager:show(InfoMessage:new{ text = _("The other copy is open. Close it first.") })
                return
            end
            table.insert(others, copy)
            highlights = highlights + (copy.highlights or 0)
        end
    end
    local text = {}
    for __, copy in ipairs(others) do table.insert(text, copy.file) end
    text = T(_("Delete this from the device?\n\n%1\n\nIts reading position is deleted too. This can't be undone."), table.concat(text, "\n"))
    if highlights > 0 then
        text = text .. "\n\n" .. T(_("It has highlights that would be lost on this device: %1"), highlights)
    end
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Delete"),
        ok_callback = function()
            local sync = self:getSync()
            for __, copy in ipairs(others) do sync:removeCopy(copy, kept) end
            self.lib:flush()
            self:updateCollections()
            self:refreshFileManager()
            if menu then UIManager:close(menu) end
            self:showDuplicates()
        end,
    })
end

-- Finished books (used by the Books to Readwise plugin) --------------------

--- The books on this device: all EPUBs, and the PDFs this plugin downloaded.
-- @return list of { file, title, authors, from_reader }
function Readwise:bookFiles()
    local realpath = require("ffi/util").realpath
    local out, entries = {}, {}
    for __, entry in pairs(self.lib:allDocs()) do
        if (entry.category == "epub" or entry.category == "pdf") and Sync.fileExists(entry.file) then
            local file = realpath(entry.file) or entry.file
            entries[file] = true
            table.insert(out, { file = file, title = entry.title, authors = entry.author, from_reader = true })
        end
    end
    for __, e in ipairs(self:findEpubs()) do
        if not entries[e.file] then table.insert(out, { file = e.file, title = e.title, authors = e.authors }) end
    end
    return out
end

--- The document this file was downloaded for, or nil.
function Readwise:entryOf(file)
    local realpath = require("ffi/util").realpath
    for __, entry in pairs(self.lib:allDocs()) do
        if entry.file and (entry.file == file or realpath(entry.file) == file) then return entry end
    end
    return nil
end

--- A finished book's file was deleted at your request: syncs don't download it again.
-- @param book { title, authors, book_id = its id in Readwise Books }
-- @param entry its document, if this plugin downloaded it
function Readwise:bookCleared(book, entry)
    local cleared = self.lib:get("cleared_books") or {}
    table.insert(cleared, { title = entry and entry.title or book.title, authors = entry and entry.author or book.authors,
        id = entry and entry.id, book_id = book.book_id })
    if entry then self:getSync():forgetFile(entry) end
    self.lib:set("cleared_books", cleared)
end

--- Books that aren't finished any more may be downloaded again.
-- @param finished { [id in Readwise Books] = true }
function Readwise:keepCleared(finished)
    local cleared, left = self.lib:get("cleared_books") or {}, {}
    for __, book in ipairs(cleared) do
        if finished[book.book_id] then table.insert(left, book) end
    end
    if #left < #cleared then self.lib:set("cleared_books", left) end
end

-- Moving documents --------------------------------------------------------

function Readwise:moveEntry(entry, location)
    self.lib:queueUpdate(entry.id, { location = location })
    entry.location = location
    if location == "archive" and self.lib:get("delete_when_archived") and Sync.fileExists(entry.file)
            and not (self.ui.document and self.ui.document.file == entry.file) then
        self:getSync():removeLocal(entry)
    end
    self.lib:flush()
    if self:getSync():sortIntoFolders({ entry }) > 0 then self:refreshFileManager() end
    self:updateCollections()
    notify(T(_("Moved to %1"), NAMES[location]))
    self:flushIfOnline(false)
end

function Readwise:moveCurrent(location)
    local entry = self:currentEntry()
    if not entry then return end
    self:collectCurrent()
    self.lib:queueUpdate(entry.id, { location = location })
    entry.location = location
    self.lib:flush()
    self:updateCollections()
    notify(T(_("Moved to %1"), NAMES[location]))
    self:flushIfOnline(false)
end

function Readwise:onReadwiseArchiveCurrent()
    if self:currentEntry() then self:moveCurrent("archive") end
    return true
end

-- Reader hooks ------------------------------------------------------------

--- Queue progress, highlights and "finished → archive" for the open document.
function Readwise:collectCurrent()
    local entry = self:currentEntry()
    if not entry then return end

    local percent = self:getLastPercent()
    -- only send progress if a page was turned since opening or waking (opening alone can
    -- round the position a little, which shouldn't overwrite Readwise's value). One page is
    -- enough: the count starts again at each waking, so short stretches would never be sent.
    local gap = Sync.turnGap(self:pageCount())
    local moved = self.opened_percent == nil or percent == nil
        or math.abs(percent - self.opened_percent) >= gap
    if percent and moved and entry.category ~= "pdf" then
        percent = math.floor(percent * 10000 + 0.5) / 10000
        if math.abs(percent - (entry.reading_progress or 0)) >= gap then
            self.lib:queueUpdate(entry.id, { reading_progress = percent })
            entry.reading_progress = percent
        end
    end

    local annotations = self.ui.annotation and self.ui.annotation.annotations
    if annotations then
        self:getSync():queueAnnotations(entry, annotations)
    end

    if self.lib:get("archive_when_finished") and entry.location ~= "archive" then
        local summary = self.ui.doc_settings and self.ui.doc_settings:readSetting("summary")
        if summary and summary.status == "complete" then
            self.lib:queueUpdate(entry.id, { location = "archive" })
            entry.location = "archive"
        end
    end
    self.lib:flush()
end

function Readwise:pushCurrent(show_result)
    self:collectCurrent()
    if show_result and not NetworkMgr:isOnline() then
        NetworkMgr:runWhenOnline(function() self:flushIfOnline(true) end)
        return
    end
    self:flushIfOnline(show_result)
end

function Readwise:onReaderReady()
    local entry = self:currentEntry()
    if not entry then return end
    self:rememberOpenedPercent()
    if not entry.progress_applied then
        entry.progress_applied = true
        local local_percent = self.ui.doc_settings and self.ui.doc_settings:readSetting("percent_finished")
        local remote = entry.reading_progress or 0
        if not self.lib:queuedProgress(entry.id) then
            -- no local position to lose: resume without asking
            entry.progress_base = entry.reading_progress
        end
        if remote > 0.01 and remote < 0.99 and (not local_percent or local_percent < 0.01) then
            UIManager:nextTick(function()
                self:jumpTo(remote)
                notify(T(_("Resumed at %1 from Readwise"), math.floor(remote * 100) .. "%"))
            end)
        end
        self.lib:flush()
    end
    -- let the page show first; the check can take a moment
    UIManager:scheduleIn(1, function()
        if not self:checkPosition(true) then self:checkWhenOnline(1) end
    end)
end

--- Baseline position, taken after any jump has happened.
function Readwise:rememberOpenedPercent()
    UIManager:scheduleIn(0.5, function()
        if self.ui.document then self.opened_percent = self:getLastPercent() end
    end)
end

--- The open document's page count, or nil.
function Readwise:pageCount()
    local rolling = self.ui.rolling
    return rolling and self.ui.document.info.number_of_pages
        or self.ui.paging and self.ui.paging.number_of_pages or nil
end

--- The page that shows a position (0-1) in the open document, or nil when there are no
-- fixed pages to go by (EPUBs and articles in scroll mode).
-- @param landing true for the page to go to, see Sync.landingPage
function Readwise:pageAt(position, landing)
    local rolling = self.ui.rolling
    if rolling and self.ui.view.view_mode ~= "page" then return nil end
    local pages = self:pageCount()
    if not pages or pages < 1 then return nil end
    return (landing and Sync.landingPage or Sync.pageFor)(position, pages)
end

--- Is it on this page, or would going there lead to this page?
function Readwise:isOnScreen(position)
    local page = self:pageAt(position)
    local current = (self.ui.paging or self.ui.rolling).current_page
    return page ~= nil and (page == current or self:pageAt(position, true) == current)
end

function Readwise:goToPosition(position)
    local page = self:pageAt(position, true)
    if page then
        self.ui:handleEvent(Event:new("GotoPage", page))
    else
        self.ui:handleEvent(Event:new("GotoPercent", position * 100))
    end
end

--- Go to a position (0-1) that came from Readwise.
function Readwise:jumpTo(position)
    -- lets the Books to Readwise plugin know this isn't reading progress
    self.ui:handleEvent(Event:new("ReadwiseJump", self:getLastPercent()))
    self:goToPosition(position)
end

local function isOnline() return NetworkMgr:isConnected() and NetworkMgr:isOnline() end

--- Reader's position in `entry` right now, or nil if it can't be looked up.
function Readwise:fetchPosition(entry)
    if not self:hasToken() or not isOnline() then return nil end
    local ok, res = pcall(function() return API:new(self.lib:get("token")):getProgress(entry.id) end)
    if ok then return res end
    logger.warn("Readwise: position check failed", res)
    return nil
end

--- If you read on (or went back) in Reader or on another device, ask whether to go there.
-- @param opening true when the document was just opened. Otherwise (after waking or
--   reconnecting) the position here is sent too, once Reader's has been checked.
-- @return false if Reader's position couldn't be looked up, so it's worth trying again
function Readwise:checkPosition(opening)
    local entry = self:currentEntry()
    local books = self.ui.readwisebooks
    if not entry or self.asking or self.syncing or (books and books.asking) then return true end
    if not opening then self:collectCurrent() end
    local fetched = self:fetchPosition(entry)
    if not fetched then logger.info("Readwise: Reader's position couldn't be looked up") end
    if not opening and not fetched then return not self:hasToken() end
    if fetched then self.last_check = os.time() end

    local percent = self:getLastPercent()
    local base = entry.progress_base
    local remote = self:getSync():newerPosition(entry, percent, fetched, self:pageCount())
    if remote and self:isOnScreen(remote) then remote = nil end -- already on that page
    -- (KOReader's log then shows why you were asked, or weren't)
    logger.info("Readwise: position in Reader", tostring(fetched), "known", tostring(base), "here", tostring(percent),
        "pages", tostring(self:pageCount()), remote and "asking" or "not asking")
    if not opening then self.opened_percent = percent end
    local function send()
        if not opening and self.lib:get("sync_on_close") then self:flushIfOnline(false) end
    end
    local looked = fetched ~= nil or not self:hasToken()
    if not remote then
        send()
        return looked
    end

    -- two places in a long book can round to the same percent
    local format = math.floor(remote * 100 + 0.5) == math.floor(percent * 100 + 0.5) and "%.1f%%" or "%.0f%%"
    local function pct(v) return string.format(format, v * 100) end
    self.asking = true
    -- Reader's position counts as known only once you've answered: if the document closes or
    -- KOReader stops before that, the position here doesn't replace it, and you're asked again
    entry.progress_base = base or percent
    self.lib:flush()
    UIManager:show(ConfirmBox:new{
        dismissable = false, -- (a stray tap isn't an answer)
        text = T(_("Readwise Reader is at %1 in this document. You're at %2 here.\n\nGo to %1?"), pct(remote), pct(percent)),
        ok_text = _("Go"),
        cancel_text = _("Stay here"),
        ok_callback = function()
            self.asking = nil
            if self:currentEntry() ~= entry then return end
            entry.progress_base = remote
            self.lib:dropQueuedProgress(entry.id)
            entry.reading_progress = remote
            self.lib:flush()
            -- (answered: Books to Readwise needn't ask about the same position)
            self.ui:handleEvent(Event:new("ReadwiseStay", remote))
            self:jumpTo(remote)
            self:rememberOpenedPercent()
            send()
        end,
        cancel_callback = function()
            self.asking = nil
            entry.progress_base = remote
            self.lib:flush()
            -- so that the Books to Readwise plugin doesn't ask about the same position
            self.ui:handleEvent(Event:new("ReadwiseStay", remote))
            send()
        end,
    })
    return true
end

-- Sleep and wake ------------------------------------------------------------

-- Wi-Fi takes a while to come back after waking, and KOReader isn't always told when it
-- does (on Kindle the system reconnects by itself): seconds to wait before each look
local WAKE_WAITS = { 2, 3, 5, 10, 20, 30 }

function Readwise:cancelWakeCheck()
    if self.wake_check then
        UIManager:unschedule(self.wake_check)
        self.wake_check = nil
    end
end

function Readwise:checkWhenOnline(try)
    self:cancelWakeCheck()
    if not WAKE_WAITS[try] then return end
    self.wake_check = function()
        self.wake_check = nil
        if not self:currentEntry() then return end
        -- Wi-Fi can drop again for a few seconds just after waking: a failed look-up is repeated
        if not isOnline() then return self:checkWhenOnline(try + 1) end
        local started = os.time()
        if self:checkPosition() then return end
        -- KOReader stands still while it waits for an answer, so do that fewer times
        self:checkWhenOnline(try + (os.time() - started >= 4 and 2 or 1))
    end
    UIManager:scheduleIn(WAKE_WAITS[try], self.wake_check)
end

function Readwise:onSuspend()
    self:cancelWakeCheck()
    local entry = self:currentEntry()
    if not entry then return end
    -- the device may sleep any moment, so nothing here can be left for later
    local ok, err = pcall(function()
        self:collectCurrent()
        if self.asking or self.syncing or not self.lib:get("sync_on_close") then return end
        if self.lib:queuedProgress(entry.id) then
            self:getSync():sendPosition(entry, self:fetchPosition(entry), self:pageCount())
        end
    end)
    if not ok then logger.warn("Readwise: saving position before sleep failed", err) end
end

function Readwise:onResume()
    if self:currentEntry() then self:checkWhenOnline(1) end
end

function Readwise:onNetworkConnected()
    -- also sent at startup and after "Sync now" turned Wi-Fi on
    if self:currentEntry() and os.time() - (self.last_check or 0) > 20 then self:checkWhenOnline(1) end
end

function Readwise:onCloseDocument()
    self:cancelWakeCheck()
    if not self:currentEntry() then return end
    local ok, err = pcall(function() self:collectCurrent() end)
    if not ok then logger.warn("Readwise: collect on close failed", err) end
    if self.lib:get("sync_on_close") then
        self:flushIfOnline(false)
    end
end

return Readwise
