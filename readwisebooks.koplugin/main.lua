--[[--
Readwise Books for KOReader.

Sends the reading sessions KOReader records (Reading statistics) to Readwise Books, and
moves books to the Currently reading / Finished shelves. Uses the same access token as the
Readwise Reader plugin, if that's set up.

@module koplugin.readwisebooks
]]

local lfs = require("libs/libkoreader-lfs")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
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

local API = require("booksapi")
local Match = require("booksmatch")
local Stats = require("booksstats")
local Sync = require("bookssync")

local ReadwiseBooks = WidgetContainer:extend{
    name = "readwisebooks",
    is_doc_only = false,
}

-- Book formats KOReader opens (articles such as .html are left out)
ReadwiseBooks.FORMATS = {
    epub = true, pdf = true, mobi = true, azw3 = true, azw = true, prc = true, pdb = true,
    fb2 = true, fb3 = true, djvu = true, djv = true, cbz = true, cbr = true, cbt = true, cb7 = true,
    docx = true, odt = true, rtf = true, doc = true, chm = true, xps = true, oxps = true,
}

local function state()
    if not ReadwiseBooks.store then
        ReadwiseBooks.store = LuaSettings:open(DataStorage:getSettingsDir() .. "/readwisebooks.lua")
    end
    return ReadwiseBooks.store
end

function ReadwiseBooks:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function ReadwiseBooks:onDispatcherRegisterActions()
    Dispatcher:registerAction("readwise_books_sync", { category = "none", event = "ReadwiseBooksSync",
        title = _("Readwise Books: sync now"), general = true })
end

function ReadwiseBooks:onReadwiseBooksSync()
    self:syncNow()
    return true
end

--- The Readwise Reader plugin's settings, if it's installed and set up.
local function readerSettings()
    local path = DataStorage:getSettingsDir() .. "/readwise.lua"
    if lfs.attributes(path, "mode") ~= "file" then return nil end
    return LuaSettings:open(path)
end

function ReadwiseBooks:token()
    local own = state():readSetting("token")
    if own and own ~= "" then return own, "own" end
    local rs = readerSettings()
    local t = rs and rs:readSetting("token")
    if t and t ~= "" then return t, "reader" end
    return nil
end

--- Folder where the Readwise Reader plugin keeps articles (not books).
local function readerFolder()
    local rs = readerSettings()
    local dir = rs and rs:readSetting("directory")
    if dir and dir ~= "" then return dir end
    local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if not home or home == "" then home = Device.home_dir or DataStorage:getDataDir() end
    return home .. "/Readwise"
end

--- Books from KOReader's history: { md5, file, title, authors, isbns, complete, percent, from_reader, kind }
-- From the Readwise Reader folder, only EPUBs and PDFs count (articles are left out); they're
-- marked from_reader, so EPUBs are added to Readwise Books and PDFs synced only if already there.
function ReadwiseBooks:localBooks()
    local DocSettings = require("docsettings")
    local ReadHistory = require("readhistory")
    local skip_dir = readerFolder() .. "/"
    local out, seen = {}, {}
    for _, item in ipairs(ReadHistory.hist or {}) do
        local file = item.file
        local ext = file and util.getFileNameSuffix(file):lower()
        local from_reader = file and file:sub(1, #skip_dir) == skip_dir
        if file and not seen[file] and ReadwiseBooks.FORMATS[ext]
                and (not from_reader or ext == "epub" or ext == "pdf")
                and lfs.attributes(file, "mode") == "file" then
            seen[file] = true
            -- KOReader's statistics use the fingerprint saved in the book's settings when it was
            -- first opened (it stays the same if the file is replaced later)
            local ds = DocSettings:open(file)
            local md5 = ds:readSetting("partial_md5_checksum") or util.partialMD5(file)
            if md5 then
                local props = ds:readSetting("doc_props") or {}
                local summary = ds:readSetting("summary") or {}
                table.insert(out, {
                    md5 = md5, file = file,
                    title = props.display_title or props.title,
                    authors = props.authors and props.authors:gsub("\n", ", ") or nil,
                    isbns = Match.isbnsFrom(props.identifiers),
                    complete = summary.status == "complete",
                    percent = ds:readSetting("percent_finished"),
                    from_reader = from_reader or nil, kind = ext,
                })
            end
        end
    end
    return out
end

local function deviceInfo()
    local d = {}
    if Device:hasEinkScreen() then d.type = "E-Reader" end
    if Device:isKindle() then d.vendor = "Amazon"
    elseif Device:isKobo() then d.vendor = "Kobo"
    elseif Device:isPocketBook() then d.vendor = "PocketBook"
    elseif Device:isRemarkable() then d.vendor = "reMarkable"
    end
    if type(Device.model) == "string" and Device.model ~= "" then d.model = Device.model:sub(1, 100) end
    d.vendor = d.vendor or "KOReader"
    return d
end

--- Write the open book's latest page times to the statistics database.
function ReadwiseBooks:flushStats()
    local st = self.ui and self.ui.statistics
    if st and st.insertDB then pcall(st.insertDB, st) end
end

function ReadwiseBooks:newSync()
    local db = Stats.open(DataStorage:getSettingsDir() .. "/statistics.sqlite3")
    return Sync:new{
        api = API:new(self:token()), state = state(), db = db,
        local_books = self:localBooks(), device = deviceInfo(),
        update_shelves = state():readSetting("update_shelves") ~= false,
    }, db
end

local ERRORS = {
    no_token = _("No Readwise access token. Set one in Readwise Books › Settings, or in the Readwise Reader plugin."),
    unauthorized = _("Readwise didn't accept the access token."),
    forbidden = _("This Readwise account doesn't have Readwise Books."),
    network_error = _("Couldn't reach Readwise. Check Wi-Fi and try again."),
    rate_limited = _("Readwise is busy (rate limit). Try again in a minute."),
}
local function errorText(err)
    return ERRORS[err] or T(_("Readwise Books sync failed: %1"), tostring(err))
end

local function summary(stats)
    local lines = {}
    if stats.sessions > 0 then
        table.insert(lines, T(_("Sent %1 reading sessions for %2 books."), stats.sessions, stats.books))
    else
        table.insert(lines, _("No new reading sessions to send."))
    end
    if stats.matched > 0 then table.insert(lines, T(_("Matched %1 books to your library."), stats.matched)) end
    if #stats.added > 0 then
        table.insert(lines, T(_("Added to Readwise Books: %1"), table.concat(stats.added, ", ")))
    end
    if #stats.add_failed > 0 then
        table.insert(lines, T(_("Couldn't add to Readwise Books: %1"), table.concat(stats.add_failed, ", ")))
    end
    if stats.shelved > 0 then table.insert(lines, T(_("Moved %1 books to a new shelf."), stats.shelved)) end
    if #stats.missing > 0 then
        table.insert(lines, T(_("No longer in Readwise Books, matched again next time: %1"), table.concat(stats.missing, ", ")))
    end
    if #stats.unmatched > 0 then
        local titles = {}
        for i, b in ipairs(stats.unmatched) do if i <= 5 then table.insert(titles, b.title) end end
        table.insert(lines, T(_("\n%1 books aren't in your Readwise Books library yet: %2\nAdd or match them in Readwise Books › Match books."),
            #stats.unmatched, table.concat(titles, ", ") .. (#stats.unmatched > 5 and "…" or "")))
    end
    return table.concat(lines, "\n")
end

--- First sync: ask whether reading sessions from before now should be sent too.
function ReadwiseBooks:askHistory(on_done)
    local sync, db = self:newSync()
    local n = sync:countAll()
    if db then db:close() end
    if n == 0 then
        state():saveSetting("since", 0)
        state():flush()
        return on_done()
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("KOReader's reading statistics have %1 earlier reading sessions.\n\nSend them to Readwise Books too, or only sessions from now on?"), n),
        ok_text = _("Send them"),
        cancel_text = _("From now on"),
        ok_callback = function()
            state():saveSetting("since", 0)
            state():flush()
            on_done()
        end,
        cancel_callback = function()
            state():saveSetting("since", os.time())
            state():flush()
            on_done()
        end,
    })
end

function ReadwiseBooks:syncNow()
    if not self:token() then
        UIManager:show(InfoMessage:new{ text = ERRORS.no_token })
        return
    end
    self:flushStats()
    if state():readSetting("since") == nil then
        return self:askHistory(function() self:syncNow() end)
    end
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local sync, db = self:newSync()
            local stats, err = sync:run(function(text) return Trapper:info(text) end)
            if db then db:close() end
            Trapper:reset()
            if stats then
                UIManager:show(InfoMessage:new{ text = summary(stats) })
            elseif err ~= "aborted" then
                UIManager:show(InfoMessage:new{ text = errorText(err) })
            end
        end)
    end)
end

--- Quiet sync after closing a book, when Wi-Fi is already on.
function ReadwiseBooks:onCloseDocument()
    if not state():readSetting("sync_on_close", true) or state():readSetting("since") == nil then return end
    if not self:token() then return end
    local file = self.ui and self.ui.document and self.ui.document.file
    local ext = file and util.getFileNameSuffix(file):lower()
    if not ReadwiseBooks.FORMATS[ext] then return end
    self:flushStats()
    UIManager:scheduleIn(2, function()
        if not NetworkMgr:isOnline() then return end
        local sync, db = self:newSync()
        local ok, stats = pcall(sync.run, sync)
        if db then db:close() end
        if ok and stats and stats.sessions > 0 then
            Notification:notify(T(_("Readwise Books: sent %1 reading sessions"), stats.sessions))
        elseif not ok then
            logger.warn("Readwise Books: sync after closing failed", stats)
        end
    end)
end

-- Match books ---------------------------------------------------------------

function ReadwiseBooks:showMatches()
    local sync, db = self:newSync()
    local books = sync:books()
    if db then db:close() end
    if #books == 0 then
        UIManager:show(InfoMessage:new{ text = _("No books with reading statistics yet. Read a book in KOReader (with Reading statistics on) and it appears here.") })
        return
    end
    local links = state():readSetting("links") or {}
    local items = {}
    for _, b in ipairs(books) do
        local link = links[b.md5]
        local mandatory = not link and _("not matched") or link.skip and _("not synced") or "✓"
        table.insert(items, {
            text = b.title or b.file:match("[^/]+$"),
            mandatory = mandatory,
            callback = function() self:bookActions(b) end,
        })
    end
    self.match_menu = Menu:new{
        title = _("Readwise Books: match books"),
        item_table = items,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
    }
    UIManager:show(self.match_menu)
end

function ReadwiseBooks:refreshMatches()
    if self.match_menu then UIManager:close(self.match_menu) end
    self:showMatches()
end

function ReadwiseBooks:bookActions(book)
    local links = state():readSetting("links") or {}
    local link = links[book.md5]
    local sync = Sync:new{ api = API:new(self:token()), state = state() }
    local dialog
    local buttons = {}
    local function add(text, fn)
        table.insert(buttons, { { text = text, callback = function() UIManager:close(dialog); fn() end } })
    end
    local info
    if link and link.skip then
        info = _("This book isn't synced to Readwise Books.")
        add(_("Sync this book"), function() sync:unlink(book.md5); self:refreshMatches() end)
    else
        if link then
            info = T(_("Matched to “%1” in Readwise Books."), link.title or "?")
            add(_("Match to a different book…"), function() self:chooseFromLibrary(book, sync) end)
            add(_("Unmatch"), function() sync:unlink(book.md5); self:refreshMatches() end)
        else
            info = _("Not matched to a book in your Readwise Books library yet.")
            add(_("Choose from my Readwise Books library…"), function() self:chooseFromLibrary(book, sync) end)
            if not (book.from_reader and book.kind == "pdf") then add(_("Add to Readwise Books"), function()
                NetworkMgr:runWhenOnline(function()
                    local db = Stats.open(DataStorage:getSettingsDir() .. "/statistics.sqlite3")
                    sync.db = db
                    local ok, err = sync:addToBooks(book)
                    if db then db:close() end
                    if ok then
                        self:refreshMatches()
                    else
                        UIManager:show(InfoMessage:new{ text = errorText(err) })
                    end
                end)
            end) end
        end
        add(_("Don't sync this book"), function() sync:skip(book.md5); self:refreshMatches() end)
    end
    local isbn = book.isbns[1] and ("\nISBN " .. book.isbns[1]) or ""
    dialog = ButtonDialog:new{
        title = (book.title or "") .. (book.authors and ("\n" .. book.authors) or "") .. isbn .. "\n\n" .. info,
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function ReadwiseBooks:chooseFromLibrary(book, sync)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            Trapper:info(_("Reading your Readwise Books library…"))
            local ok, library = sync.api:listBooks()
            Trapper:reset()
            if not ok then
                UIManager:show(InfoMessage:new{ text = errorText(library) })
                return
            end
            local items = {}
            for _, lb in ipairs(library) do
                if lb.status ~= "deleted" then
                    table.insert(items, { text = lb.title or "?", mandatory = lb.author,
                        sort = (lb.title or ""):lower(), lb = lb })
                end
            end
            table.sort(items, function(a, b) return a.sort < b.sort end)
            local menu
            for _, it in ipairs(items) do
                it.callback = function()
                    UIManager:close(menu)
                    sync:link(book.md5, it.lb, "manual")
                    self:refreshMatches()
                end
            end
            menu = Menu:new{
                title = T(_("Match “%1” to"), book.title or ""),
                item_table = items, covers_fullscreen = true, is_borderless = true, is_popout = false,
            }
            UIManager:show(menu)
        end)
    end)
end

-- Menu ------------------------------------------------------------------------

function ReadwiseBooks:addToMainMenu(menu_items)
    menu_items.readwisebooks = {
        text = _("Readwise Books"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync now"),
                callback = function() self:syncNow() end,
            },
            {
                text = _("Match books"),
                callback = function() self:showMatches() end,
                separator = true,
            },
            {
                text = _("Settings"),
                sub_item_table = {
                    {
                        text = _("Move books to Currently reading / Finished"),
                        checked_func = function() return state():readSetting("update_shelves") ~= false end,
                        callback = function()
                            state():saveSetting("update_shelves", state():readSetting("update_shelves") == false)
                            state():flush()
                        end,
                    },
                    {
                        text = _("Sync after closing a book (when Wi-Fi is on)"),
                        checked_func = function() return state():readSetting("sync_on_close", true) end,
                        callback = function()
                            state():saveSetting("sync_on_close", not state():readSetting("sync_on_close", true))
                            state():flush()
                        end,
                    },
                    {
                        text_func = function()
                            local _t, src = self:token()
                            if src == "reader" then return _("Access token: from the Readwise Reader plugin") end
                            if src == "own" then return _("Access token: set") end
                            return _("Set access token")
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance) self:editToken(touchmenu_instance) end,
                    },
                },
            },
            {
                text_func = function()
                    local last = state():readSetting("last_sync")
                    return last and T(_("Last sync: %1"), os.date("%Y-%m-%d %H:%M", last)) or _("Not synced yet")
                end,
                enabled_func = function() return false end,
            },
        },
    }
end

function ReadwiseBooks:editToken(touchmenu_instance)
    local dialog
    dialog = InputDialog:new{
        title = _("Readwise access token"),
        description = _("From readwise.io/access_token. Leave empty to use the Readwise Reader plugin's token."),
        input = "",
        input_hint = _("token"),
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local t = dialog:getInputText():gsub("%s", "")
                state():saveSetting("token", t ~= "" and t or nil)
                state():flush()
                UIManager:close(dialog)
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

return ReadwiseBooks
