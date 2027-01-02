--[[--
Books to Readwise for KOReader (called Readwise Books up to version 1.15.0).

Sends the reading sessions KOReader records (Reading statistics) to Readwise Books, and
moves books to the Currently reading / Finished shelves. Uses the same access token as the
Readwise Reader plugin, if that's set up.

The next line also tells our own copies from another author's plugin: keep it as it is.
@module koplugin.readwisebooks
]]

-- before anything else: only one copy may run (see booksfolder.lua)
local Folder = require("booksfolder")
local may_run, why_not = Folder.claim(debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$"))
if not may_run then
    local gettext = require("gettext")
    local text = ({
        old_copy = gettext("There's an older copy of Books to Readwise, called Readwise Books, and it couldn't be set aside. The older one is used for now.\n\nTo use the new one, delete the folder plugins/readwisebooks.koplugin and restart KOReader."),
        other_plugin = gettext("Books to Readwise is off, because another plugin, Readwise Books, sends your reading to Readwise too.\n\nTo use Books to Readwise, turn the other one off in the plugin manager and restart KOReader."),
    })[why_not]
    if text then
        require("ui/uimanager"):scheduleIn(1, function()
            require("ui/uimanager"):show(require("ui/widget/infomessage"):new{ text = text })
        end)
    end
    return { disabled = true }
end

local lfs = require("libs/libkoreader-lfs")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local FFIUtil = require("ffi/util")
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
local socket = require("socket")
local util = require("util")
local _ = require("gettext")
local T = FFIUtil.template

local API = require("booksapi")
local Banner = require("booksbanner")
local Epub = require("booksepub")
local Finished = require("booksfinished")
local Match = require("booksmatch")
local Stats = require("booksstats")
local Sync = require("bookssync")

-- The names inside (settings files, actions, events, menu item) are still the old ones, so that
-- settings, gestures and what was already sent carry over.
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
    -- KOReader names plugins after their folder; Readwise Reader up to 1.15.0 looks for this one
    if self.ui.readwisebooks == nil then self.ui.readwisebooks = self end
    UIManager:scheduleIn(1, function() self:checkFolder() end)
end

--- Move to the new folder, or ask about an older copy that was set aside.
function ReadwiseBooks:checkFolder()
    if Folder.switch() then
        if Device:canRestart() then
            UIManager:askForRestart(_("Readwise Books is now called Books to Readwise. Your settings and matches are kept.\n\nRestart KOReader to finish the change."))
        else
            UIManager:show(InfoMessage:new{ text = _("Readwise Books is now called Books to Readwise. Your settings and matches are kept.\n\nTo finish the change, close KOReader and open it again.") })
        end
    elseif Folder.aside then
        local aside = Folder.aside
        Folder.aside = nil -- ask once
        UIManager:show(ConfirmBox:new{
            text = T(_("Books to Readwise replaces Readwise Books, so the old copy was turned off. Its folder is now:\n\n%1\n\nDelete that folder? Your settings and matches are kept."), aside),
            ok_text = _("Delete"),
            cancel_text = _("Keep"),
            ok_callback = function()
                local ok, err = FFIUtil.purgeDir(aside)
                if not ok then
                    UIManager:show(InfoMessage:new{ text = T(_("Couldn't delete the folder: %1"), tostring(err)) })
                end
            end,
        })
    end
end

function ReadwiseBooks:onDispatcherRegisterActions()
    Dispatcher:registerAction("readwise_books_sync", { category = "none", event = "ReadwiseBooksSync",
        title = _("Readwise: sync books only"), general = true })
    Dispatcher:registerAction("readwise_books_finished", { category = "none", event = "ReadwiseFinishedBooks",
        title = _("Readwise: finished books"), general = true })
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

--- Tells which files belong to the Readwise Reader plugin: those it has a record of, wherever
-- they are (its folder may have changed since), and anything in its folder.
-- @return function(file) -> bool
local function readerFiles()
    local folder, files = readerFolder() .. "/", {}
    local rs = readerSettings()
    for _, entry in pairs(rs and rs:readSetting("docs") or {}) do
        if type(entry) == "table" and entry.file then files[entry.file] = true end
    end
    return function(file) return files[file] == true or file:sub(1, #folder) == folder end
end

--- The open book's position (0-1), or nil.
function ReadwiseBooks:currentPercent()
    if not (self.ui and self.ui.document) then return nil end
    local view = self.ui.paging or self.ui.rolling
    return view and view:getLastPercent()
end

--- The open document's page count, or nil.
function ReadwiseBooks:pageCount()
    local rolling = self.ui.rolling
    return rolling and self.ui.document.info.number_of_pages
        or self.ui.paging and self.ui.paging.number_of_pages or nil
end

--- The page that shows a position (0-1) in the open document, or nil when there are no
-- fixed pages to go by (EPUBs and articles in scroll mode).
-- @param landing true for the page to go to, see Sync.landingPage
function ReadwiseBooks:pageAt(position, landing)
    local rolling = self.ui.rolling
    if rolling and self.ui.view.view_mode ~= "page" then return nil end
    local pages = self:pageCount()
    if not pages or pages < 1 then return nil end
    return (landing and Sync.landingPage or Sync.pageFor)(position, pages)
end

--- Is it on this page, or would going there lead to this page?
function ReadwiseBooks:isOnScreen(position)
    local page = self:pageAt(position)
    local current = (self.ui.paging or self.ui.rolling).current_page
    return page ~= nil and (page == current or self:pageAt(position, true) == current)
end

function ReadwiseBooks:goToPosition(position)
    local page = self:pageAt(position, true)
    if page then
        self.ui:handleEvent(Event:new("GotoPage", page))
    else
        self.ui:handleEvent(Event:new("GotoPercent", position * 100))
    end
end

function ReadwiseBooks:openFile()
    return self.ui and self.ui.document and self.ui.document.file
end

--- One book file as { md5, file, title, authors, ... } (see localBooks), or nil if it isn't
-- one we sync.
-- @param is_readers see readerFiles
function ReadwiseBooks:localBook(file, is_readers)
    local ext = file and util.getFileNameSuffix(file):lower()
    local from_reader = file and is_readers(file)
    if not file or not ReadwiseBooks.FORMATS[ext]
            or (from_reader and ext ~= "epub" and ext ~= "pdf")
            or lfs.attributes(file, "mode") ~= "file" then
        return nil
    end
    local open = file == self:openFile()
    -- KOReader's statistics use the fingerprint saved in the book's settings when it was
    -- first opened (it stays the same if the file is replaced later)
    local ds = open and self.ui.doc_settings or require("docsettings"):open(file)
    local md5 = ds:readSetting("partial_md5_checksum") or util.partialMD5(file)
    if not md5 then return nil end
    local props = ds:readSetting("doc_props") or {}
    local summary = ds:readSetting("summary") or {}
    return {
        md5 = md5, file = file,
        title = props.display_title or props.title,
        authors = props.authors and props.authors:gsub("\n", ", ") or nil,
        isbns = Match.isbnsFrom(props.identifiers),
        complete = summary.status == "complete",
        on_hold = summary.status == "abandoned" or nil,
        size = lfs.attributes(file, "size"),
        percent = open and self:currentPercent() or ds:readSetting("percent_finished"),
        from_reader = from_reader or nil, kind = ext,
        annotations = open and self.ui.annotation and self.ui.annotation.annotations
            or ds:readSetting("annotations"),
    }
end

--- Books from KOReader's history: { md5, file, title, authors, isbns, complete, percent, from_reader, kind }
-- From the Readwise Reader folder, only EPUBs and PDFs count (articles are left out); they're
-- marked from_reader, so EPUBs are added to Readwise Books and PDFs synced only if already there.
function ReadwiseBooks:localBooks()
    local ReadHistory = require("readhistory")
    local is_readers = readerFiles()
    local out, seen = {}, {}
    for _, item in ipairs(ReadHistory.hist or {}) do
        local file = item.file
        if file and not seen[file] then
            seen[file] = true
            table.insert(out, self:localBook(file, is_readers)) -- (nil adds nothing)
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

--- Whether KOReader's own export of highlights sends to Readwise too.
local function exporterUsed()
    local exporter = G_reader_settings and G_reader_settings:readSetting("exporter")
    return exporter and exporter.readwise and exporter.readwise.enabled and true or false
end

--- @param manual true for Sync now: uploads EPUBs too, if that's turned on, and checks that
--   positions set earlier are still there
function ReadwiseBooks:newSync(manual)
    ReadwiseBooks.collectUpload()
    local db = Stats.open(DataStorage:getSettingsDir() .. "/statistics.sqlite3")
    return Sync:new{
        api = API:new(self:token()), state = state(), db = db,
        local_books = self:localBooks(), device = deviceInfo(),
        upload = manual and state():readSetting("upload_epubs") == true, recheck = manual,
        busy = ReadwiseBooks.upload_job and ReadwiseBooks.upload_job.md5,
        check_epub = Epub.check, sleep = socket.sleep,
        update_shelves = state():readSetting("update_shelves") ~= false,
        highlights = state():readSetting("send_highlights") == true,
        highlight_limit = not manual and 10 or nil, separate_highlights = exporterUsed(),
    }, db
end

local ERRORS = {
    no_token = _("No Readwise access token. Set one in the Settings of the Readwise menu."),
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
    if stats.highlights > 0 then table.insert(lines, T(_("Highlights sent: %1"), stats.highlights)) end
    if stats.highlights_left then
        table.insert(lines, _("Some highlights couldn't be sent. They're tried again at the next sync."))
    end
    if stats.matched > 0 then table.insert(lines, T(_("Matched %1 books to your library."), stats.matched)) end
    if #stats.added > 0 then
        table.insert(lines, T(_("Added to Readwise Books: %1"), table.concat(stats.added, ", ")))
    end
    if #stats.add_failed > 0 then
        table.insert(lines, T(_("Couldn't add to Readwise Books: %1"), table.concat(stats.add_failed, ", ")))
    end
    local function books(list, text)
        if #list > 0 then table.insert(lines, T(text, table.concat(list, ", "))) end
    end
    books(stats.refused, _("Readwise refused some reading sessions of: %1\nSync now tries them again."))
    books(stats.given_up, _("Readwise kept refusing some reading sessions, so they aren't tried again: %1"))
    books(stats.future, _("Some reading wasn't sent, because its date is in the future: %1\nCheck the date and time on this device."))
    books(stats.uploaded, _("Uploaded to Readwise: %1"))
    books(stats.processing, _("Uploaded, and Readwise is still processing: %1\nTheir reading is sent at a later sync."))
    books(stats.upload_failed, _("Couldn't upload: %1"))
    books(stats.locked, _("Not uploaded, copy-protected: %1"))
    books(stats.unreadable, _("Not uploaded, the EPUB couldn't be read: %1"))
    books(stats.too_large, _("Not uploaded, larger than 100 MB: %1"))
    if stats.upload_limit then
        table.insert(lines, _("Readwise allows 10 uploads an hour. The rest are uploaded at a later sync."))
    end
    books(stats.placed, _("Position updated for the Readwise apps: %1\nIf an app still opens the book at the old place, close the app completely and reopen it."))
    if stats.shelved > 0 then table.insert(lines, T(_("Moved %1 books to a new shelf."), stats.shelved)) end
    if (stats.finished or 0) > 0 then
        table.insert(lines, T(_("Finished in Readwise and still on this device: %1\nRemove them with Finished books in the Readwise menu."), stats.finished))
    end
    if #stats.missing > 0 then
        table.insert(lines, T(_("No longer in Readwise Books, matched again next time: %1"), table.concat(stats.missing, ", ")))
    end
    if #stats.unmatched > 0 then
        local titles = {}
        for i, b in ipairs(stats.unmatched) do if i <= 5 then table.insert(titles, b.title) end end
        table.insert(lines, T(_("\n%1 books aren't in your Readwise Books library yet: %2\nAdd or match them with Match books in the Readwise menu."),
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

--- Ask once whether highlights should be sent, when there are any.
-- @return true if it's asking (on_done is called after the answer)
function ReadwiseBooks:askHighlights(on_done)
    if state():readSetting("send_highlights") ~= nil then return false end
    local sync, db = self:newSync()
    if db then db:close() end
    local highlights, books = 0, 0
    for _i, b in ipairs(sync.local_books) do
        local n = #sync:pendingHighlights(b)
        highlights, books = highlights + n, books + (n > 0 and 1 or 0)
    end
    if highlights == 0 then return false end
    local function answer(value)
        state():saveSetting("send_highlights", value)
        state():flush()
        on_done()
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Send the highlights and notes in your EPUBs to Readwise?\n\nHighlights to send now: %1 (in %2 books)\n\nFrom now on, new ones are sent automatically with your reading. You can change this in the Settings of the Readwise menu."), highlights, books),
        ok_text = _("Send"),
        cancel_text = _("Don't send"),
        dismissable = false,
        ok_callback = function() answer(true) end,
        cancel_callback = function() answer(false) end,
    })
    return true
end

--- Ask once whether EPUBs should be uploaded, when there are any to upload.
-- @return true if it's asking (on_done is called after the answer)
function ReadwiseBooks:askUpload(on_done)
    if state():readSetting("upload_epubs") ~= nil then return false end
    local sync, db = self:newSync()
    local books = db and sync:uploadCandidates() or {}
    if db then db:close() end
    if #books == 0 then return false end
    self:showUploadQuestion(books, on_done)
    return true
end

function ReadwiseBooks:showUploadQuestion(books, on_done)
    local titles = {}
    for i, b in ipairs(books) do if i <= 5 then table.insert(titles, b.title) end end
    titles = table.concat(titles, "\n") .. (#books > 5 and "\n…" or "")
    local text, cancel_text
    -- uploading at Sync now may have been agreed to before
    local agreed = state():readSetting("upload_epubs") == true
    if agreed then
        text = T(_("Upload EPUBs automatically while you read them?\n\n%1\n\nUntil now, this happened only with Sync now. The whole file is sent to your Readwise account, in the background and when Wi-Fi is on, for each EPUB you're reading that isn't copy-protected. You can change this in the Settings of the Readwise menu."), titles)
        cancel_text = _("Only with Sync now")
    else
        text = T(_("Upload the EPUBs you're reading to your Readwise account?\n\n%1\n\nThe whole file is sent, and the book then appears in Readwise Reader and Readwise Books. From now on, this happens automatically for each EPUB you're reading that isn't copy-protected, when Wi-Fi is on. You can change this in the Settings of the Readwise menu."), titles)
        cancel_text = _("Don't upload")
    end
    local function answer(value)
        if not agreed then state():saveSetting("upload_epubs", value) end
        state():saveSetting("upload_auto", value)
        state():flush()
        on_done()
    end
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Upload"),
        cancel_text = cancel_text,
        dismissable = false, -- it can appear while you're turning pages
        ok_callback = function() answer(true) end,
        cancel_callback = function() answer(false) end,
    })
end

--- Ask what has to be asked before a sync (each only once), then call on_ready.
function ReadwiseBooks:prepareSync(on_ready)
    self:flushStats()
    local function again() self:prepareSync(on_ready) end
    if state():readSetting("since") == nil then return self:askHistory(again) end
    if self:askHighlights(again) or self:askUpload(again) then return end
    on_ready()
end

--- The sync itself, online and in Trapper:wrap.
-- @return the summary's text, or nil, an error text and "aborted" if you stopped it
function ReadwiseBooks:runSync()
    if not self:token() then return nil, ERRORS.no_token end
    self.syncing = true
    local db, sync
    local ok, stats, err = pcall(function()
        sync, db = self:newSync(true)
        return sync:run(function(text, how)
            -- "update"/"busy": redraw the message in place; "busy" also skips looking for taps
            return Trapper:info(text, how ~= nil, how == "busy")
        end)
    end)
    self.syncing = nil
    if not ok then stats, err = nil, stats end
    if db then db:close() end
    if stats then
        stats.banners = self:updateFinished(sync, function(book)
            return Trapper:info(T(_("Adding Finished banners\n%1"), book.title or ""))
        end)
        stats.finished = #self:finishedBooks()
    end
    Trapper:reset()
    if stats then return summary(stats) end
    return nil, errorText(err), err
end

function ReadwiseBooks:syncNow()
    if not self:token() then
        UIManager:show(InfoMessage:new{ text = ERRORS.no_token })
        return
    end
    self:prepareSync(function()
        NetworkMgr:runWhenOnline(function()
            Trapper:wrap(function()
                local text, err_text, err = self:runSync()
                if text or err ~= "aborted" then
                    UIManager:show(InfoMessage:new{ text = text or err_text })
                end
            end)
        end)
    end)
end

--- Quiet sync after closing a book, when Wi-Fi is already on.
function ReadwiseBooks:onCloseDocument()
    self:cancelWakeCheck()
    self:cancelUploadCheck()
    local closed = self:openFile()
    -- (after the quiet sync below)
    if closed then UIManager:scheduleIn(5, function() self:autoUpload(closed) end) end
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
        if ok and stats then self:updateFinished(sync) end
        if ok and stats and stats.highlights > 0 then
            Notification:notify(T(_("Readwise: sent %1 reading sessions and %2 highlights"), stats.sessions, stats.highlights))
        elseif ok and stats and stats.sessions > 0 then
            Notification:notify(T(_("Readwise Books: sent %1 reading sessions"), stats.sessions))
        elseif not ok then
            logger.warn("Readwise Books: sync after closing failed", stats)
        end
    end)
end

local function isOnline() return NetworkMgr:isConnected() and NetworkMgr:isOnline() end

-- Uploading the EPUB you're reading, in the background --------------------------
--
-- The upload runs in a process of its own, so reading goes on meanwhile. That process keeps
-- what it finds out in its own small file, which is taken over into our state when it ends (or
-- the next time KOReader runs, if it was closed first).

local UPLOAD_FIRST_CHECK, UPLOAD_NEXT_CHECK = 20, 120 -- seconds after opening or waking, and between checks
local UPLOAD_RETRY = 3600 -- seconds before a book is tried again by itself
local upload_tried = {}   -- [md5] = time

local function uploadStatePath() return DataStorage:getSettingsDir() .. "/readwisebooks_upload.lua" end

--- Take over the result of a background upload that has ended.
-- @return true if one is still running
function ReadwiseBooks.collectUpload()
    local job = ReadwiseBooks.upload_job
    if job and not FFIUtil.isSubProcessDone(job.pid) then return true end
    ReadwiseBooks.upload_job = nil
    local path = uploadStatePath()
    if lfs.attributes(path, "mode") == "file" then
        Sync:new{ state = state() }:absorbUpload(LuaSettings:open(path), not job)
        os.remove(path)
        os.remove(path .. ".old")
    end
    if job then
        local up = state():readSetting("uploads")[job.md5]
        logger.info("Readwise Books: background upload ended:", up and up.state or "not uploaded")
        if up and up.state == "done" then
            Notification:notify(T(_("Uploaded to Readwise: %1"), job.title))
        end
    end
    return false
end

local function watchUpload()
    if ReadwiseBooks.collectUpload() then UIManager:scheduleIn(5, watchUpload) end
end

function ReadwiseBooks:startUpload(book)
    upload_tried[book.md5] = os.time()
    local path, token = uploadStatePath(), self:token()
    local seed = Sync:new{ state = state() }:uploadState(book.md5)
    local update_shelves = state():readSetting("update_shelves") ~= false
    local pid, err = FFIUtil.runInSubProcess(function()
        local own = LuaSettings:open(path)
        for k, v in pairs(seed) do own:saveSetting(k, v) end
        local db = Stats.open(DataStorage:getSettingsDir() .. "/statistics.sqlite3")
        local stats, run_err = Sync:new{
            api = API:new(token), state = own, db = db, local_books = { book },
            upload = true, check_epub = Epub.check, sleep = socket.sleep, update_shelves = update_shelves,
        }:runUploads()
        if db then db:close() end
        if not stats then logger.warn("Readwise Books: background upload failed", run_err) end
    end)
    if not pid then
        logger.warn("Readwise Books: couldn't start the background upload", err)
        return
    end
    ReadwiseBooks.upload_job = { pid = pid, md5 = book.md5, title = book.title or book.file:match("[^/]+$") }
    UIManager:scheduleIn(5, watchUpload)
end

--- Upload a book in the background if it's an EPUB you're reading that isn't in Readwise yet.
-- The first time, it asks.
-- @return true if it's worth looking again in a while
function ReadwiseBooks:autoUpload(file)
    local s = state()
    if s:readSetting("upload_epubs") == false or s:readSetting("upload_auto") == false
            or s:readSetting("since") == nil or not self:token()
            or util.getFileNameSuffix(file):lower() ~= "epub" then
        return false
    end
    if ReadwiseBooks.collectUpload() or self.syncing or self.asking or not isOnline() then return true end
    local book = self:localBook(file, readerFiles())
    if not book or book.from_reader then return false end
    local up = (s:readSetting("uploads") or {})[book.md5]
    if up and (up.state == "done" or up.state == "have") then return false end
    if os.time() - (upload_tried[book.md5] or 0) < UPLOAD_RETRY then return true end
    if file == self:openFile() then self:flushStats() end
    local db = Stats.open(DataStorage:getSettingsDir() .. "/statistics.sqlite3")
    if not db then return false end
    local todo = Sync:new{ state = s, db = db, local_books = { book } }:uploadCandidates()[1]
    db:close()
    if todo then
        if (book.size or 0) > Sync.MAX_UPLOAD or Epub.check(file) ~= "ok" then return false end
        book.title = todo.title
        if s:readSetting("upload_auto") ~= true then
            self.asking = true
            self:showUploadQuestion({ book }, function()
                self.asking = nil
                self:autoUpload(file)
            end)
            return false
        end
    elseif not (up and (up.state == "started" or up.state == "processing")) then
        return true -- not read for a minute yet
    elseif s:readSetting("upload_auto") ~= true then
        return false
    end
    self:startUpload(book)
    return true
end

function ReadwiseBooks:cancelUploadCheck()
    if self.upload_check then
        UIManager:unschedule(self.upload_check)
        self.upload_check = nil
    end
end

function ReadwiseBooks:checkUploadLater(seconds)
    self:cancelUploadCheck()
    self.upload_check = function()
        self.upload_check = nil
        local file = self:openFile()
        if file and self:autoUpload(file) then self:checkUploadLater(UPLOAD_NEXT_CHECK) end
    end
    UIManager:scheduleIn(seconds, self.upload_check)
end

-- Position from Readwise Books, sleep and wake ---------------------------------

--- Whether reading may be sent without you asking for a sync.
local function autoSend()
    return state():readSetting("sync_on_close", true) and state():readSetting("since") ~= nil
end

--- The Readwise Reader plugin asks about positions in the documents it downloaded. Readwise
-- keeps two positions for those, Reader's and Readwise Books', and one can be behind: this
-- plugin asks too, when Readwise Books' is further on and the other didn't ask.
function ReadwiseBooks:readerPluginAsks()
    local reader = self.ui.readwise
    return reader and reader.currentEntry and reader:currentEntry() ~= nil
end

--- The open book, if it's matched to one in Readwise Books: its fingerprint and link.
function ReadwiseBooks:openLink()
    local file = self:openFile()
    if not file or not ReadwiseBooks.FORMATS[util.getFileNameSuffix(file):lower()] then return nil end
    local md5 = self.ui.doc_settings and self.ui.doc_settings:readSetting("partial_md5_checksum")
    local link = md5 and (state():readSetting("links") or {})[md5]
    if link and link.book_id then return md5, link end
    return nil
end

--- Compare the open book with Readwise Books, and send its new reading.
-- @param when "open": only ask about a newer position; "wake": send, then ask;
--   "sleep": send, unless the position changed elsewhere (then you're asked after waking)
-- @return false if Readwise Books couldn't be asked, so it's worth trying again
function ReadwiseBooks:checkBook(when)
    local md5, link = self:openLink()
    if not md5 or self.asking or self.syncing or not self:token() then return true end
    if not isOnline() then return false end
    local readers = self:readerPluginAsks()
    local ask = when ~= "sleep" and not (readers and self.ui.readwise.asking)
    local send = when ~= "open" and autoSend()
    if not ask and not send then return true end
    if send or when == "open" then self:flushStats() end

    local db = Stats.open(DataStorage:getSettingsDir() .. "/statistics.sqlite3")
    local file = self:openFile()
    local remote, percent
    local looked = true
    local ok, err = pcall(function()
        local sync = Sync:new{
            api = API:new(self:token(), true), state = state(), db = db, device = deviceInfo(),
            local_books = { self:localBook(file, readerFiles()) },
            update_shelves = state():readSetting("update_shelves") ~= false,
        }
        local book = sync:books()[1] -- nil without reading statistics
        local here = book or { md5 = md5 }
        here.pages = self:pageCount() or here.pages
        local got, lb = sync.api:getBook(link.book_id)
        looked = got
        if not got or not lb or lb.status == "deleted" then return end
        self.last_check = os.time()
        percent = self:currentPercent()
        if when == "sleep" and not readers and sync:movedElsewhere(here, lb) then return end
        local base = sync:get("positions")[md5]
        if ask then remote = sync:newerPosition(here, lb, percent) end
        if readers and remote and remote < percent then remote = nil end
        -- (KOReader's log then shows why you were asked, or weren't)
        logger.info("Readwise Books:", when, "position there", tostring(lb.progress), "known", tostring(base), "here", tostring(percent),
            "pages", tostring(here.pages), remote and "asking" or "not asking")
        if remote and not self:isOnScreen(remote) then
            -- it counts as known only once you've answered: if the book closes or KOReader stops
            -- before that, an old page here doesn't replace it, and you're asked again
            sync:get("positions")[md5] = base or percent
            state():flush()
        end
        -- (while you're being asked where to go on, nothing is sent: it could replace the newer
        -- position. It goes with the next reading.)
        if send and book and not remote and not (readers and self.ui.readwise.asking) and #sync:pending(book) > 0 then
            sync:sendBook(book, lb)
        end
    end)
    if db then db:close() end
    if not ok then logger.warn("Readwise Books: checking the open book failed", err) end
    if ok and remote and not self:isOnScreen(remote) then self:askPosition(file, remote, percent) end
    return looked
end

--- The open book, when it has highlights that weren't sent yet.
function ReadwiseBooks:openBookToHighlight()
    local file = self:openFile()
    if not file or util.getFileNameSuffix(file):lower() ~= "epub" or not autoSend()
            or state():readSetting("send_highlights") ~= true then
        return nil
    end
    local book = self:localBook(file, readerFiles())
    if book and #Sync:new{ state = state() }:pendingHighlights(book) > 0 then return book end
    return nil
end

--- Send the open book's new highlights around sleep: only a few, and nothing that takes long.
function ReadwiseBooks:sendOpenHighlights()
    if self.syncing or not self:token() or not isOnline() then return end
    local ok, err = pcall(function()
        local book = self:openBookToHighlight()
        if not book then return end
        local _sent, send_err = Sync:new{
            api = API:new(self:token(), true), state = state(),
            busy = ReadwiseBooks.upload_job and ReadwiseBooks.upload_job.md5,
            highlight_limit = 5, separate_highlights = exporterUsed(),
        }:sendBookHighlights(book)
        if send_err then logger.info("Readwise Books: highlights left for later:", send_err) end
    end)
    if not ok then logger.warn("Readwise Books: sending highlights failed", err) end
end

function ReadwiseBooks:askPosition(file, remote, percent)
    -- two places in a long book can round to the same percent
    local format = math.floor(remote * 100 + 0.5) == math.floor(percent * 100 + 0.5) and "%.1f%%" or "%.0f%%"
    local function pct(v) return string.format(format, v * 100) end
    self.asking = true
    local md5 = self:openLink()
    local function answered()
        self.asking = nil
        if not md5 then return end
        Sync:new{ state = state() }:get("positions")[md5] = remote
        state():flush()
    end
    UIManager:show(ConfirmBox:new{
        dismissable = false, -- (a stray tap isn't an answer)
        text = T(_("Readwise Books is at %1 in this book. You're at %2 here.\n\nGo to %1?"), pct(remote), pct(percent)),
        ok_text = _("Go"),
        cancel_text = _("Stay here"),
        ok_callback = function()
            self.asking = nil
            if self:openFile() ~= file then return end
            answered()
            self:onReadwiseJump(self:currentPercent())
            self:goToPosition(remote)
        end,
        cancel_callback = answered,
    })
end

--- About to jump to a position from Readwise (also sent by the Readwise Reader plugin).
function ReadwiseBooks:onReadwiseJump(percent)
    local md5 = self.ui.doc_settings and self.ui.doc_settings:readSetting("partial_md5_checksum")
    if md5 and percent and self:openFile() and ReadwiseBooks.FORMATS[util.getFileNameSuffix(self:openFile()):lower()] then
        Sync:new{ state = state() }:addJump(md5, percent)
    end
end

--- The Readwise Reader plugin asked about a position, and you answered (either way).
function ReadwiseBooks:onReadwiseStay(position)
    local md5 = self:openLink()
    if not md5 then return end
    Sync:new{ state = state() }:get("stay")[md5] = position
    state():flush()
end

-- Wi-Fi takes a while to come back after waking, and KOReader isn't always told when it
-- does (on Kindle the system reconnects by itself): seconds to wait before each look
local WAKE_WAITS = { 3, 3, 5, 10, 20, 30 }

function ReadwiseBooks:cancelWakeCheck()
    if self.wake_check then
        UIManager:unschedule(self.wake_check)
        self.wake_check = nil
    end
end

function ReadwiseBooks:worthChecking()
    return self:openLink() ~= nil or self:openBookToHighlight() ~= nil
end

function ReadwiseBooks:checkWhenOnline(try)
    self:cancelWakeCheck()
    if not WAKE_WAITS[try] then return end
    self.wake_check = function()
        self.wake_check = nil
        if not self:worthChecking() then return end
        -- (the Readwise Reader plugin looks first)
        if not isOnline() or (self:readerPluginAsks() and self.ui.readwise.wake_check) then
            return self:checkWhenOnline(try + 1)
        end
        -- Wi-Fi can drop again for a few seconds just after waking
        local started = os.time()
        if not self:checkBook("wake") then
            -- (KOReader stands still while it waits for an answer, so do that fewer times)
            return self:checkWhenOnline(try + (os.time() - started >= 4 and 2 or 1))
        end
        self:sendOpenHighlights()
    end
    UIManager:scheduleIn(WAKE_WAITS[try], self.wake_check)
end

function ReadwiseBooks:onReaderReady()
    -- let the page show first, and the Readwise Reader plugin look; the check can take a moment
    if self:openLink() then
        UIManager:scheduleIn(2, function()
            if not self:checkBook("open") then self:checkWhenOnline(1) end
        end)
    end
    self:checkUploadLater(UPLOAD_FIRST_CHECK)
end

function ReadwiseBooks:onSuspend()
    self:cancelWakeCheck()
    self:cancelUploadCheck()
    -- the device may sleep any moment, so this can't be left for later
    if self:openLink() then self:checkBook("sleep") end
    self:sendOpenHighlights()
end

function ReadwiseBooks:onResume()
    if self:openFile() then self:checkUploadLater(UPLOAD_FIRST_CHECK) end
    if self:worthChecking() then self:checkWhenOnline(1) end
end

function ReadwiseBooks:onNetworkConnected()
    -- also sent at startup and after "Sync now" turned Wi-Fi on
    if os.time() - (self.last_check or 0) > 20 and self:worthChecking() then self:checkWhenOnline(1) end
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
    for _i, b in ipairs(books) do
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

-- Finished books --------------------------------------------------------------

local function realPath(file) return FFIUtil.realpath(file) or file end
local function fileExists(file) return lfs.attributes(file, "mode") == "file" end

--- The Readwise Reader plugin, if it's there and knows about finished books.
function ReadwiseBooks:readerPlugin()
    local reader = self.ui.readwise
    return reader and reader.bookFiles and reader.bookCleared and reader or nil
end

function ReadwiseBooks:isOpen(file)
    -- (after closing a book, another one can be open already, in a reader of its own)
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local reading = ReaderUI and ReaderUI.instance and ReaderUI.instance.document
    for _i, open in pairs({ self:openFile(), reading and reading.file }) do
        if realPath(open) == realPath(file) then return true end
    end
    return false
end

--- What Finished.update needs to work with files and covers.
function ReadwiseBooks:finishedOps()
    return {
        exists = fileExists,
        is_open = function(file) return self:isOpen(file) end,
        cover = Banner.size,
        draw = Banner.draw,
        uncover = function(file)
            Banner.remove(file)
            local ds = self:isOpen(file) and self.ui.doc_settings
            if ds and ds.getCustomCoverFile then ds:getCustomCoverFile(true) end -- (it remembers)
        end,
    }
end

--- Make the file browser, history and collections pick up changed covers.
local function announceCovers(files)
    if #files == 0 then return end
    for _i, file in ipairs(files) do
        UIManager:broadcastEvent(Event:new("InvalidateMetadataCache", file))
    end
    UIManager:broadcastEvent(Event:new("BookMetadataChanged"))
end

--- After a sync: find the finished books on this device, and put the banner on their covers.
-- Trouble here doesn't affect the sync.
-- @param sync the Sync that ran
-- @param progress function(book) -> false to stop. Without it (in a quiet sync), only books in
--   KOReader's history are looked at, and a few covers drawn
-- @return number of banners added
function ReadwiseBooks:updateFinished(sync, progress)
    if not sync.library then return 0 end
    local ok, result = pcall(function()
        local books, seen = {}, {}
        local function add(b)
            local file = realPath(b.file)
            if seen[file] then return end
            seen[file] = true
            table.insert(books, { file = file, title = b.title, authors = b.authors, isbns = b.isbns, md5 = b.md5,
                from_reader = b.from_reader })
        end
        for _i, b in ipairs(sync.local_books) do add(b) end
        local reader = self:readerPlugin()
        if reader then
            -- also books that were never opened here
            for _i, b in ipairs(progress and reader:bookFiles() or {}) do add(b) end
            local finished = {}
            for _i, lb in ipairs(sync.library) do finished[lb.id] = lb.status == "finished" or nil end
            reader:keepCleared(finished)
        end
        return Finished.update(state(), sync.library, books, self:finishedOps(), {
            banners = state():readSetting("finished_banner") ~= false, style = Banner.STYLE,
            limit = not progress and 3 or nil, progress = progress,
        })
    end)
    if not ok then
        logger.warn("Readwise Books: looking for finished books failed", result)
        return 0
    end
    local changed = {}
    for _i, list in ipairs({ result.drawn, result.removed }) do
        for _j, file in ipairs(list) do table.insert(changed, file) end
    end
    announceCovers(changed)
    return #result.drawn
end

--- Take off all banners (when they're turned off in the settings).
function ReadwiseBooks:removeBanners()
    local changed, ops = {}, self:finishedOps()
    for file, rec in pairs(state():readSetting("finished") or {}) do
        if Finished.removeBanner(rec, file, ops) then table.insert(changed, file) end
    end
    state():flush()
    announceCovers(changed)
end

function ReadwiseBooks:finishedBooks() return Finished.list(state(), fileExists) end

function ReadwiseBooks:onReadwiseFinishedBooks()
    self:showFinished()
    return true
end

--- List the finished books on this device, to remove them in one go. Those that came from
-- Readwise are ticked; your own files can't be downloaded again, so you tick those yourself.
function ReadwiseBooks:showFinished()
    local books = self:finishedBooks()
    if #books == 0 then
        UIManager:show(InfoMessage:new{ text = _("None of the books on this device were on your Finished shelf in Readwise Books at the last sync.") })
        return
    end
    local menu
    for _i, b in ipairs(books) do
        b.size = lfs.attributes(b.file, "size") or 0
        b.open = self:isOpen(b.file)
        b.ticked = b.from_reader == true and not b.open
    end
    local function ticked()
        local out, size = {}, 0
        for _i, b in ipairs(books) do
            if b.ticked then
                table.insert(out, b)
                size = size + b.size
            end
        end
        return out, util.getFriendlySize(size)
    end
    local items
    function items()
        local chosen, size = ticked()
        local out = { {
            text = #chosen > 0 and T(_("Remove ticked books from this device: %1"), #chosen) or _("Tick the books to remove"),
            mandatory = #chosen > 0 and size or nil,
            bold = true, dim = #chosen == 0 or nil,
            callback = function()
                if #chosen > 0 then self:confirmClear(chosen, size, menu) end
            end,
        } }
        local all = true
        for _i, b in ipairs(books) do all = all and (b.ticked or b.open) end
        table.insert(out, {
            text = all and _("Untick all") or _("Tick all"),
            callback = function()
                for _i, b in ipairs(books) do b.ticked = not all and not b.open end
                menu:switchItemTable(nil, items(), -1)
            end,
        })
        for _i, b in ipairs(books) do
            table.insert(out, {
                text = (b.ticked and "☑ " or "☐ ") .. b.title,
                mandatory = b.open and _("open now") or b.from_reader and _("from Readwise") or _("your own file"),
                dim = b.open or nil,
                callback = function()
                    if b.open then return end
                    b.ticked = not b.ticked
                    menu:switchItemTable(nil, items(), -1)
                end,
            })
        end
        return out
    end
    menu = Menu:new{
        title = _("Finished in Readwise"),
        subtitle = _("Tap a book to tick or untick it"),
        item_table = items(),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
    }
    -- (the usual handler closes some menus after a tap)
    menu.onMenuSelect = function(_menu, item)
        if item.callback then item.callback() end
        return true
    end
    UIManager:show(menu)
end

function ReadwiseBooks:confirmClear(books, size, menu)
    local titles, own = {}, 0
    for i, b in ipairs(books) do
        if i <= 8 then table.insert(titles, "• " .. b.title) end
        if not b.from_reader then own = own + 1 end
    end
    if #books > 8 then table.insert(titles, T(_("… and %1 more"), #books - 8)) end
    local text = T(_("Delete the files of these finished books from this device (%1)?\n\n%2\n\nNothing changes in Readwise. Your reading positions and highlights stay on this device."),
        size, table.concat(titles, "\n"))
    if own > 0 then
        text = text .. "\n\n" .. T(_("Your own files, not downloaded from Readwise: %1. This can't be undone, so make sure you have a copy if you may want them again."), own)
    end
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Delete"),
        ok_callback = function()
            UIManager:close(menu)
            local failed = self:clearBooks(books)
            local done = T(_("Finished books removed from this device: %1"), #books - #failed)
            if #failed > 0 then done = done .. "\n\n" .. T(_("Couldn't delete:\n%1"), table.concat(failed, "\n")) end
            UIManager:show(InfoMessage:new{ text = done })
        end,
    })
end

--- Delete the files of these books. KOReader's data for books you opened (position, highlights)
-- stays, so it's there again if the file comes back.
-- @return list of files that couldn't be deleted
function ReadwiseBooks:clearBooks(books)
    local ReadHistory, ReadCollection = require("readhistory"), require("readcollection")
    local records, reader, ops = state():readSetting("finished") or {}, self:readerPlugin(), self:finishedOps()
    local failed, gone = {}, {}
    for _i, b in ipairs(books) do
        local file = b.file
        -- (looked up while the file is there: paths can't be resolved later)
        local entry = reader and reader:entryOf(file)
        if self:isOpen(file) or not os.remove(file) then
            table.insert(failed, file)
        else
            table.insert(gone, file)
            if records[file] then Finished.removeBanner(records[file], file, ops) end
            records[file] = nil
            local ok, err = pcall(function()
                local has_list, BookList = pcall(require, "ui/widget/booklist")
                if has_list and BookList.resetBookInfoCache then BookList.resetBookInfoCache(file) end
                ReadHistory:fileDeleted(file)
                ReadCollection:removeItem(file)
            end)
            if not ok then logger.warn("Readwise Books: history or collections not updated", err) end
            if reader then reader:bookCleared(b, entry) end
        end
    end
    state():flush()
    if reader then reader:updateCollections() end
    announceCovers(gone)
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then FileManager.instance:onRefresh() end
    return failed
end

-- Menu ------------------------------------------------------------------------

--- Menu items for books, also used by the Readwise Reader plugin, which shows one menu for both.
function ReadwiseBooks:menuParts()
    return {
        match = {
            text = _("Match books"),
            callback = function() self:showMatches() end,
        },
        finished = {
            text_func = function()
                local n = #self:finishedBooks()
                return n > 0 and T(_("Finished books: %1"), n) or _("Finished books")
            end,
            callback = function() self:showFinished() end,
        },
        last_sync = {
            text_func = function()
                local last = state():readSetting("last_sync")
                return last and T(_("Books last synced: %1"), os.date("%Y-%m-%d %H:%M", last)) or _("Books not synced yet")
            end,
            enabled_func = function() return false end,
        },
        settings = {
            {
                text = _("Move books to Currently reading / Finished"),
                checked_func = function() return state():readSetting("update_shelves") ~= false end,
                callback = function()
                    state():saveSetting("update_shelves", state():readSetting("update_shelves") == false)
                    state():flush()
                end,
            },
            {
                text = _("Finished banner on covers"),
                help_text = _("Books on this device that are on your Finished shelf in Readwise Books get a banner on their cover. It's updated at every sync."),
                checked_func = function() return state():readSetting("finished_banner") ~= false end,
                callback = function()
                    local on = state():readSetting("finished_banner") == false
                    state():saveSetting("finished_banner", on)
                    state():flush()
                    if on then
                        UIManager:show(InfoMessage:new{ text = _("The banners are added at the next sync.") })
                    else
                        self:removeBanners()
                    end
                end,
            },
            {
                text = _("Upload EPUBs I'm reading to Readwise"),
                checked_func = function() return state():readSetting("upload_epubs") == true end,
                callback = function()
                    state():saveSetting("upload_epubs", state():readSetting("upload_epubs") ~= true)
                    state():flush()
                end,
            },
            {
                text = _("Upload them automatically while I read (when Wi-Fi is on)"),
                enabled_func = function() return state():readSetting("upload_epubs") == true end,
                checked_func = function() return state():readSetting("upload_auto") == true end,
                callback = function()
                    state():saveSetting("upload_auto", state():readSetting("upload_auto") ~= true)
                    state():flush()
                end,
            },
            {
                text = _("Send highlights and notes from EPUBs"),
                checked_func = function() return state():readSetting("send_highlights") == true end,
                callback = function()
                    state():saveSetting("send_highlights", state():readSetting("send_highlights") ~= true)
                    state():flush()
                end,
            },
            {
                text = _("Sync after closing a book and before sleep (when Wi-Fi is on)"),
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
    }
end

function ReadwiseBooks:addToMainMenu(menu_items)
    local reader = self.ui.readwise
    if reader and reader.has_books_menu then return end -- it's in that plugin's menu
    local parts = self:menuParts()
    parts.finished.separator = true
    menu_items.readwisebooks = {
        text = _("Books to Readwise"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Sync now"), callback = function() self:syncNow() end },
            parts.match,
            parts.finished,
            { text = _("Settings"), sub_item_table = parts.settings },
            parts.last_sync,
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
