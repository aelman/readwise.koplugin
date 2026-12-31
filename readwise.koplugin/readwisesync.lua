--[[--
Sync engine: downloads documents, replays queued changes, and pushes highlights.
Has no UI code, so it can be tested outside KOReader.

@module readwise.sync
]]

local Epubs = require("readwiseepubs")
local Html = require("readwisehtml")
local Images = require("readwiseimages")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Sync = {}
Sync.__index = Sync

Sync.LOCATIONS = { "new", "later", "shortlist", "archive" }
Sync.LOCATION_NAMES = { new = "Inbox", later = "Later", shortlist = "Shortlist", archive = "Archive", feed = "Feed" }

-- @param lib  readwiselibrary singleton
-- @param api  readwiseapi instance
-- @param opts { is_open = function(path) -> bool, delete_file = function(path),
--   is_used = function(path) -> bool,
--   uploads = function() -> list of { title, file }: EPUBs on this device that the Books to Readwise
--     plugin uploaded, or found in Readwise already (so they aren't downloaded again next to the original),
--   epubs = function() -> list of all EPUBs on this device (see readwiseepubs), each with { file, size,
--     title, authors, open, opened, last_read, highlights },
--   same_content = function(a, b) -> true if two of those are the same file,
--   set_cover = function(doc_path, data, ext, info) -> "set", file_size | "exists" | nil (nil = failed);
--     data = nil draws a placeholder instead of the image;
--     info = { title, site, author, minutes = reading time,
--              replace = replace any existing cover (ours from 1.2/1.3),
--              ours_size = replace an existing cover only if it has this size (the one we wrote) },
--   stamp_cover = function(doc_path, minutes, ours_size) -> new file size, or nil: adds the reading
--     time to a cover we drew before,
--   move_file = function(from, to) -> true if the file was moved with KOReader's data for it,
--   files_moved = function(list of { from, to }) } called after a batch of moves
function Sync:new(lib, api, opts)
    opts = opts or {}
    return setmetatable({
        lib = lib,
        api = api,
        is_open = opts.is_open or function() return false end,
        -- true if the file has been opened in KOReader (has reading data/highlights)
        is_used = opts.is_used or function() return false end,
        delete_file = opts.delete_file or function(path) os.remove(path) end,
        set_cover = opts.set_cover,
        stamp_cover = opts.stamp_cover,
        uploads = opts.uploads or function() return {} end,
        epubs = opts.epubs or function() return {} end,
        same_content = opts.same_content or function() return false end,
        canonical = opts.canonical or function(path) return path end,
        move_file = opts.move_file or os.rename,
        files_moved = opts.files_moved or function() end,
    }, self)
end

local function fileExists(path)
    return path and lfs.attributes(path, "mode") == "file"
end
Sync.fileExists = fileExists

local function mkdirp(dir)
    if lfs.attributes(dir, "mode") == "directory" then return true end
    local path = ""
    for part in dir:gmatch("[^/]+") do
        path = path .. "/" .. part
        if lfs.attributes(path, "mode") ~= "directory" then
            local ok, err = lfs.mkdir(path)
            if not ok then return false, err end
        end
    end
    return true
end

local function normalizeText(text)
    return (tostring(text or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end
Sync.normalizeText = normalizeText

local function isoNow()
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

--- Convert KOReader's local "YYYY-MM-DD HH:MM:SS" into ISO-8601 UTC.
local function toIso(datetime)
    if type(datetime) ~= "string" then return isoNow() end
    local y, mo, d, h, mi, s = datetime:match("(%d+)-(%d+)-(%d+) (%d+):(%d+):(%d+)")
    if not y then return isoNow() end
    local t = os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
                       hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) }
    return os.date("!%Y-%m-%dT%H:%M:%SZ", t)
end
Sync.toIso = toIso

-- Folders: one per location in the download folder ---------------------------

local function dirName(path) return path:match("^(.*)/[^/]*$") end

--- The folder for a location's documents.
function Sync:folderFor(location)
    local name = Sync.LOCATION_NAMES[location]
    local dir = self.lib:getDirectory()
    return name and dir .. "/" .. name or dir
end

--- Is this document's file in another folder than its location's? Files outside the download
-- folder (it was changed later) stay where they are, and so does the open one for now.
function Sync:isMisplaced(entry)
    local file = entry.file
    if not file or not Sync.LOCATION_NAMES[entry.location] then return false end
    local root = self.lib:getDirectory() .. "/"
    return file:sub(1, #root) == root and dirName(file) ~= self:folderFor(entry.location)
        and not self.is_open(file) and fileExists(file)
end

--- Documents whose file belongs in another folder.
function Sync:misplaced()
    local list = {}
    for _, entry in pairs(self.lib:allDocs()) do
        if self:isMisplaced(entry) then table.insert(list, entry) end
    end
    return list
end

--- Move one document's file, and its images, which it refers to by relative path.
-- @return the new path, or nil if it stays where it is
function Sync:moveToFolder(entry)
    local from = entry.file
    local old_dir, new_dir = dirName(from), self:folderFor(entry.location)
    local to = new_dir .. "/" .. from:match("[^/]*$")
    if not mkdirp(new_dir) or lfs.attributes(to, "mode") then return nil end
    local old_images, new_images = Images.dirFor(old_dir, entry.id), Images.dirFor(new_dir, entry.id)
    local has_images = lfs.attributes(old_images, "mode") == "directory"
    if has_images then
        mkdirp(new_dir .. "/" .. Images.FOLDER)
        Images.remove(new_dir, entry.id) -- left over from an earlier copy
        if not os.rename(old_images, new_images) then return nil end
    end
    if not self.move_file(from, to) then
        if has_images then os.rename(new_images, old_images) end
        logger.warn("Readwise: could not move", from)
        return nil
    end
    entry.file = to
    return to
end

--- Move files to the folder of their location.
-- @param list documents, by default all that are misplaced
-- @param progress function(text) -> return false to stop; the rest is moved next time
-- @return number of files moved
function Sync:sortIntoFolders(list, progress)
    local moved = {}
    list = list or self:misplaced()
    for i, entry in ipairs(list) do
        if progress and i % 10 == 1
                and progress(string.format("Sorting into folders: %d of %d", i, #list)) == false then
            break
        end
        if self:isMisplaced(entry) then
            local from = entry.file
            local to = self:moveToFolder(entry)
            if to then table.insert(moved, { from = from, to = to }) end
        end
    end
    if #moved > 0 then
        self.lib:flush()
        self.files_moved(moved)
        lfs.rmdir(self.lib:getDirectory() .. "/" .. Images.FOLDER) -- (only goes if it's empty)
    end
    return #moved
end

function Sync:isWanted(location)
    return location and self.lib:get("locations")[location] == true
end

--- Write a document (from an API result that includes content) to disk.
-- @return path or nil, err
--- Should this document's images be downloaded?
function Sync:wantImages(entry)
    if not self.lib:get("images") then return false end
    if entry.category == "email" then return self.lib:get("images_email") == true end
    return true
end

Sync.COVER_FORMATS = { jpg = true, png = true, gif = true, webp = true } -- what KOReader can show as a cover
Sync.COVER_MIN_SIDE = 200
Sync.COVER_MAX_PIXELS = 4000000
Sync.COVER_MAX_BYTES = 2 * 1024 * 1024
-- entry.cover: nil = none yet, 0 = none (versions before 1.4), 1 = plain image (1.2),
-- 2 = image with title, 3 = placeholder with title (no usable preview image).
-- entry.cover_noimage: the preview image URL that turned out unusable ("" = there was none), so
-- the placeholder stays until Readwise has a different image.
-- entry.cover_size: size of the cover file we wrote, to tell it from one you chose later.
-- entry.cover_minutes: the reading time on the cover; nil = none yet, false = it can't be added.
Sync.COVER_VERSION = 2
Sync.COVER_PLACEHOLDER = 3
Sync.COVER_TRIES = 3

--- Should this document get a cover from us at all?
function Sync:wantCover(entry)
    if not self.set_cover or not self.lib:get("covers") then return false end
    if entry.category == "pdf" or entry.category == "epub" then return false end -- they have their own
    return true
end

--- May the cover use Readwise's preview image? (Email images can be trackers.)
function Sync:wantImageCover(entry)
    if not self:wantCover(entry) then return false end
    if entry.category == "email" then return self.lib:get("images_email") == true end
    return true
end

--- Could a preview image still replace the placeholder?
function Sync:imageCoverPossible(entry)
    if not self:wantImageCover(entry) then return false end
    if entry.image_url then return entry.image_url ~= entry.cover_noimage end
    return not entry.image_url_known
end

--- Does this document need a (new) cover?
function Sync:needsCover(entry)
    if not (fileExists(entry.file) and self:wantCover(entry)) then return false end
    if entry.cover == Sync.COVER_VERSION then return false end
    if entry.cover == Sync.COVER_PLACEHOLDER then
        return self:imageCoverPossible(entry) and entry.image_url ~= nil
    end
    return true -- nil, 0 (before placeholders) or 1 (plain image)
end

--- Is the reading time still missing on a cover we drew (before 1.16.0, or before Readwise knew it)?
function Sync:needsTime(entry)
    return self.stamp_cover ~= nil and entry.cover_minutes == nil and entry.cover_size ~= nil
        and self:wantCover(entry) and Html.readingMinutes(entry.word_count) ~= nil and fileExists(entry.file)
end

--- Add the reading time to the cover that's there, without fetching the image again.
-- @return true if it was added
function Sync:addTime(entry)
    local minutes = Html.readingMinutes(entry.word_count)
    local size = self.stamp_cover(entry.file, minutes, entry.cover_size)
    entry.cover_minutes = size and minutes or false
    if size then entry.cover_size = size end
    return size ~= nil
end

--- Set the cover: Readwise's preview image with the title, or a placeholder with the
-- title when there's no usable image. Records the outcome in entry.cover; a custom cover
-- you chose yourself is kept and counts as done.
-- Image download failures are retried at the next syncs, up to 3 tries; meanwhile the
-- document has the placeholder.
-- @return true if a cover was set
function Sync:fetchCover(entry)
    local data, ext
    if self:imageCoverPossible(entry) then
        if not entry.image_url then
            entry.cover_noimage = ""
        else
            data = self.api.fetchBytes and self.api.fetchBytes(entry.image_url, Sync.COVER_MAX_BYTES)
            if not data then
                entry.cover_tries = (entry.cover_tries or 0) + 1
                if entry.cover_tries >= Sync.COVER_TRIES then
                    entry.cover_noimage, entry.cover_tries = entry.image_url, nil
                end
            else
                local w, h
                ext, w, h = Images.sniff(data)
                if not ext or not Sync.COVER_FORMATS[ext] or (w and h and (w < Sync.COVER_MIN_SIDE
                        or h < Sync.COVER_MIN_SIDE or w * h > Sync.COVER_MAX_PIXELS)) then
                    data, ext = nil, nil
                    entry.cover_noimage = entry.image_url
                end
            end
        end
    end
    if not data and entry.cover == Sync.COVER_PLACEHOLDER then return false end -- nothing better yet
    local minutes = Html.readingMinutes(entry.word_count)
    local res, size = self.set_cover(entry.file, data, ext, {
        minutes = minutes,
        title = entry.title, site = entry.site_name, author = entry.author,
        -- replace a cover of ours: any from 1.2/1.3, or the one whose size we recorded
        replace = entry.cover == 1 or entry.cover == Sync.COVER_VERSION,
        ours_size = entry.cover_size,
    })
    if res == "set" or res == "exists" then
        entry.cover = res == "set" and not data and Sync.COVER_PLACEHOLDER or Sync.COVER_VERSION
        entry.cover_size = res == "set" and size or nil
        entry.cover_minutes = res == "set" and minutes or nil
        if data then entry.cover_tries, entry.cover_noimage = nil, nil end
        return res == "set"
    end
    return false
end

local plainTitle = Epubs.plain

--- Are unfinished EPUBs downloaded from every location?
function Sync:wantsAnyEpub()
    return self.lib:get("unfinished_epubs") == true and self.lib:get("include_pdf_epub") == true
end

--- Does this document stay on the device although its location isn't synced? (EPUBs, also once
-- you've finished them, until they're archived.)
function Sync:staysAnywhere(entry)
    return entry.category == "epub" and entry.location ~= "archive" and self:wantsAnyEpub()
end

--- Is this uploaded EPUB's book on the Finished or Did not finish shelf in Readwise Books? The
-- file's own position can't tell when the book was finished elsewhere.
function Sync:isFinishedBook(entry)
    if not self.finished_books then
        local ok, titles = self.api:listFinishedUploads()
        if not ok then logger.warn("Readwise: finished books unknown, going by position", titles) end
        self.finished_books = {}
        for _, title in ipairs(ok and titles or {}) do self.finished_books[plainTitle(title)] = true end
        self.finished_books[""] = nil
    end
    return self.finished_books[plainTitle(entry.title)] == true
end

--- Download the EPUBs you haven't finished, wherever they are in Readwise except the archive:
-- the newest N, as for a location.
-- @return true and { [id] = true } of those EPUBs, or nil and an error
function Sync:downloadUnfinishedEpubs(stats, progress)
    local keep = {}
    if not self:wantsAnyEpub() then return true, keep end
    if progress("Fetching unfinished EPUBs…") == false then return nil, "aborted" end
    local cap, listed, count = self:getCap(), 0, 0
    local ok, err = self.api:listDocuments({ category = "epub", withRawSourceUrl = true, limit = 50 }, function(results)
        for _, doc in ipairs(results) do
            local progress_there = type(doc.reading_progress) == "number" and doc.reading_progress or 0
            if type(doc.parent_id) ~= "string" and doc.location ~= "archive" and progress_there < 0.99 then
                if cap and listed >= cap then return "stop" end
                local entry = self.lib:upsertFromApi(doc)
                local missing = not fileExists(entry.file) and not self:findCopy(entry)
                -- Readwise has no file for some; the shelves are only looked up when there's
                -- something to download
                local wanted = not missing
                    or not self:isCleared(entry) and type(doc.raw_source_url) == "string" and not self:isFinishedBook(entry)
                if wanted then
                    listed = listed + 1
                    keep[doc.id] = true
                end
                if missing and wanted then
                    count = count + 1
                    if progress(string.format("Unfinished EPUBs: downloading %d\n%s", count, entry.title)) == false then
                        return false
                    end
                    local path, werr = self:writeDocument(entry, doc)
                    if path then
                        stats.downloaded = stats.downloaded + 1
                    elseif werr ~= "skipped" and werr ~= "no_content" then
                        stats.failed = stats.failed + 1
                        logger.warn("Readwise: could not save", entry.id, werr)
                    end
                end
            end
        end
        self.lib:flush()
    end)
    if not ok then return nil, err end
    return true, keep
end

--- Is this an EPUB that was uploaded from this device, with the original still here?
function Sync:isOwnUpload(entry)
    if entry.category ~= "epub" then return false end
    if not self.own_uploads then
        self.own_uploads = {}
        for _, up in ipairs(self.uploads()) do
            if fileExists(up.file) then self.own_uploads[plainTitle(up.title)] = true end
        end
        self.own_uploads[""] = nil
    end
    return self.own_uploads[plainTitle(entry.title)] == true
end

--- The file of another copy of this EPUB on the device: your own, or the download of the same book
-- saved to Readwise twice. nil if there's none.
function Sync:findCopy(entry)
    if entry.category ~= "epub" then return nil end
    if fileExists(entry.copy) then return entry.copy end
    entry.copy = nil
    if self:isOwnUpload(entry) then
        for _, up in ipairs(self.uploads()) do
            if fileExists(up.file) and plainTitle(up.title) == plainTitle(entry.title) then return up.file end
        end
    end
    self.all_epubs = self.all_epubs or self.epubs()
    local book = { title = entry.title, authors = entry.author }
    local mine = entry.file and self.canonical(entry.file)
    for _, e in ipairs(self.all_epubs) do
        if e.file ~= mine and Epubs.sameBook(book, e) and fileExists(e.file) then return e.file end
    end
    return nil
end

--- Books with more than one EPUB on the device, best copy first (see Epubs.rank). Copies this
-- plugin downloaded have `id`, their document's.
function Sync:duplicateEpubs()
    local list, by_file = self.epubs(), {}
    self.all_epubs = list
    for id, entry in pairs(self.lib:allDocs()) do
        if entry.category == "epub" and fileExists(entry.file) then
            by_file[self.canonical(entry.file) or entry.file] = id
        end
    end
    for _, e in ipairs(list) do
        e.id = by_file[e.file]
        local entry = e.id and self.lib:getDoc(e.id)
        if entry then e.title, e.authors = entry.title, entry.author or e.authors end
    end
    local groups = Epubs.groups(list, self.same_content)
    for _, group in ipairs(groups) do Epubs.rank(group) end
    return groups
end

--- Delete one copy of a book, remembering for its document which copy is there instead (so it
-- isn't downloaded again while that one exists).
-- @return true if it's gone
function Sync:removeCopy(copy, kept)
    local entry = copy.id and self.lib:getDoc(copy.id)
    if entry then
        self:removeLocal(entry)
        entry.copy = kept.file
    else
        self.delete_file(copy.file)
    end
    return not fileExists(copy.file)
end

--- Delete downloads of books the device has another copy of, if they were never opened. The rest
-- is yours to decide (see the plugin's Duplicate EPUBs).
-- @return number removed, number of books that still have more than one copy
function Sync:removeUnusedCopies()
    local removed, left = 0, 0
    for _, group in ipairs(self:duplicateEpubs()) do
        local remaining = #group
        for i = #group, 2, -1 do -- the first one stays
            local copy = group[i]
            if copy.id and not copy.opened and not copy.open and self:removeCopy(copy, group[1]) then
                removed, remaining = removed + 1, remaining - 1
            end
        end
        if remaining > 1 then left = left + 1 end
    end
    if removed > 0 then self.lib:flush() end
    return removed, left
end

--- Delete a document's local file and images.
function Sync:removeLocal(entry)
    if entry.file then
        self.delete_file(entry.file)
        Images.remove(dirName(entry.file), entry.id)
    end
    self:forgetFile(entry)
end

--- Note that a document's local file is gone.
function Sync:forgetFile(entry)
    entry.file = nil
    entry.images = nil
    -- the cover lives with KOReader's data for the file, which is deleted with it
    entry.cover, entry.cover_size, entry.cover_tries, entry.cover_noimage = nil, nil, nil, nil
    entry.cover_minutes = nil
end

local function writeFile(path, data)
    local fh = io.open(path, "wb")
    if not fh then return false end
    fh:write(data)
    fh:close()
    return true
end

--- Save one document's file.
-- @param opts { image_deadline = os.time() after which no more images are fetched }
function Sync:writeDocument(entry, api_doc, opts)
    -- rewriting an existing article (e.g. to add images): keep its file name and folder
    local existing = fileExists(entry.file) and entry.file:match("%.html$") and entry.file or nil
    local dir = existing and dirName(existing) or self:folderFor(entry.location)
    local ok, err = mkdirp(dir)
    if not ok then return nil, "mkdir failed: " .. tostring(err) end

    local base = Html.safeName(entry.title) .. " [" .. tostring(entry.id):sub(-8) .. "]"
    local category = entry.category
    local raw = api_doc.raw_source_url
    if (category == "pdf" or category == "epub") and type(raw) == "string" then
        if not self.lib:get("include_pdf_epub") then return nil, "skipped" end
        local path = dir .. "/" .. base .. "." .. category
        local dl_ok, dl_err = self.api.downloadFile(raw, path)
        if not dl_ok then return nil, dl_err end
        entry.file = path
        return path
    end

    local html = api_doc.html_content
    if type(html) ~= "string" or html == "" then
        return nil, "no_content"
    end
    local path = existing or (dir .. "/" .. base .. ".html")
    local images
    local want = self:wantImages(entry)
    if want then
        local idir = Images.dirFor(dir, entry.id)
        Images.remove(dir, entry.id)
        images = function(content)
            mkdirp(dir .. "/" .. Images.FOLDER)
            mkdirp(idir)
            local out, stats = Images.localize(content, {
                dir = idir,
                rel = Images.FOLDER .. "/" .. tostring(entry.id) .. "/",
                fetch = function(url, max_bytes)
                    return self.api.fetchBytes and self.api.fetchBytes(url, max_bytes)
                end,
                write = writeFile,
                deadline = opts and opts.image_deadline,
            })
            if stats.saved == 0 then Images.remove(dir, entry.id) end
            logger.dbg("Readwise: images for", entry.id, stats.saved, "saved", stats.skipped, "skipped", stats.failed, "failed")
            return out
        end
    end
    if not writeFile(path, Html.build(entry, html, images)) then return nil, "cannot write " .. path end
    entry.file = path
    entry.relative_sizes = true
    entry.images = want and 1 or 0
    return path
end

--- Emails downloaded before 1.15.0 have text in tiny fixed sizes: change those in the files.
-- Articles don't have them, Reader leaves their styles out.
-- @return number of files changed
function Sync:fixFontSizes()
    local n = 0
    for _, entry in pairs(self.lib:allDocs()) do
        if not entry.relative_sizes and entry.category ~= "article" and entry.file
                and entry.file:match("%.html$") and fileExists(entry.file) and not self.is_open(entry.file) then
            local fh = io.open(entry.file, "rb")
            local html = fh and fh:read("*a")
            if fh then fh:close() end
            local fixed = html and Html.relativeSizes(html)
            local ok = fixed ~= nil
            if fixed and fixed ~= html then
                local tmp = entry.file .. ".tmp"
                ok = writeFile(tmp, fixed) and os.rename(tmp, entry.file)
                if ok then n = n + 1 else os.remove(tmp) end
            end
            entry.relative_sizes = ok and true or nil
        end
    end
    if n > 0 then logger.info("Readwise: font sizes changed in", n, "files") end
    return n
end

--- Is this a finished book whose file you removed from the device (with Finished books in the
-- Books to Readwise plugin)? It's only downloaded again when you ask for it.
function Sync:isCleared(entry)
    if entry.category ~= "epub" and entry.category ~= "pdf" then return false end
    local book = { title = entry.title, authors = entry.author }
    for _, cleared in ipairs(self.lib:get("cleared_books") or {}) do
        if cleared.id == entry.id or Epubs.sameBook(book, cleared) then return true end
    end
    return false
end

--- You asked for this document: it isn't cleared any more.
function Sync:uncleared(entry)
    local left = {}
    for _, cleared in ipairs(self.lib:get("cleared_books") or {}) do
        if cleared.id ~= entry.id and not Epubs.sameBook({ title = entry.title, authors = entry.author }, cleared) then
            table.insert(left, cleared)
        end
    end
    self.lib:set("cleared_books", left)
end

--- Download one document by id (fetching content from the API).
function Sync:downloadDocument(id)
    local ok, doc = self.api:getDocument(id)
    if not ok then return nil, doc end
    local entry = self.lib:upsertFromApi(doc)
    local path, err = self:writeDocument(entry, doc)
    if path and self:isCleared(entry) then self:uncleared(entry) end
    if path and self:needsCover(entry) then self:fetchCover(entry) end
    self.lib:flush()
    return path, err
end

function Sync:getCap()
    local cap = tonumber(self.lib:get("max_per_location")) or 0
    return cap > 0 and cap or nil
end

--- Refresh document metadata for one location (no content).
-- With a cap, only the newest documents are listed (at least 200, so Browse can
-- reach a bit further back than what is downloaded).
function Sync:refreshLocation(location)
    local cap = self:getCap()
    local limit = cap and math.max(cap, 200) or nil
    local count = 0
    local ok, docs = self.api:listDocuments({ location = location, limit = limit and math.min(limit, 100) },
        limit and function(results)
            count = count + #results
            if count >= limit then return "stop" end
        end or nil)
    if not ok then return false, docs end
    local seen = {}
    for i, doc in ipairs(docs) do
        if limit and i > limit then break end
        self.lib:upsertFromApi(doc)
        seen[doc.id] = true
    end
    -- documents we thought were here but aren't any more have moved elsewhere
    -- (only knowable when we listed the whole location)
    local complete = not limit or #docs < limit
    for id, entry in pairs(self.lib:allDocs()) do
        if entry.location == location and not seen[id] and complete then
            entry.location = nil
        end
    end
    self.lib:flush()
    return true, #docs
end

--- Remove local copies of documents in `location` that are older than the newest N
-- (`keep`), unless they are open or you've started reading them.
-- Their metadata stays, so they still show in Browse and can be re-downloaded.
-- @return number of files removed
function Sync:trimLocation(location, keep)
    local removed = 0
    for id, entry in pairs(self.lib:allDocs()) do
        if entry.location == location and not keep[id] and fileExists(entry.file)
                and not self.is_open(entry.file) and not self.is_used(entry.file)
                and not (entry.reading_progress and entry.reading_progress > 0.01) then
            self:removeLocal(entry)
            removed = removed + 1
        end
    end
    if removed > 0 then self.lib:flush() end
    return removed
end

--- The page (1-based) that shows a position (0-1) in a document of `pages` pages.
-- KOReader gives a page's position as page/pages, i.e. its end, so this rounds up; its own
-- "go to percent" rounds down and lands a page early. The bit taken off first is for
-- positions Readwise has rounded, so a page's own position leads back to that page.
function Sync.pageFor(position, pages)
    local page = math.ceil(position * pages - math.min(0.05 + pages * 0.00005, 0.5))
    return math.max(1, math.min(page, pages))
end

--- The page to go to for a position (0-1) from another device, where a position is the end of
-- the page that was open. With other page sizes that's usually in the middle of a page here,
-- and the text being read starts on the page before.
function Sync.landingPage(position, pages)
    local at = position * pages
    local whole = math.floor(at + 0.5)
    -- (the same page sizes, apart from rounding: exactly that page)
    local page = math.abs(at - whole) <= math.min(0.05 + pages * 0.00005, 0.5) and whole or math.floor(at)
    return math.max(1, math.min(page, pages))
end

--- How far apart (0-1) two positions must be to count as different places: more than two
-- pages. In a long book that's a small fraction, in a short document at most 2%.
-- @param pages the document's page count, if known
function Sync.placeGap(pages)
    if not pages or pages < 1 then return 0.02 end
    return math.min(0.02, math.max(0.0005, 2.5 / pages))
end

--- Is `remote` far enough from where you are to ask about it? One page further on is enough;
-- further back, it takes more than two, as turning back a page to look isn't reading.
function Sync.worthAsking(remote, percent, pages)
    if remote < percent then return percent - remote >= Sync.placeGap(pages) end
    local page = pages and pages > 0 and 0.98 / pages or 0.02 -- (positions are rounded)
    return remote - percent >= math.min(0.02, math.max(0.0005, page))
end

--- The smallest move (0-1) that counts as turning a page, or as a change of position: half a
-- page, or 0.5% in a short document.
function Sync.turnGap(pages)
    if not pages or pages < 1 then return 0.005 end
    return math.min(0.005, math.max(0.0002, 0.5 / pages))
end

--- Reader's position, if it changed somewhere else since this device last knew it.
-- `entry.progress_base` is the last Reader position this device sent, applied or asked
-- about, so each new position is reported once.
-- @param percent current position on this device (0-1)
-- @param fetched Reader's position if just fetched; nil uses the one from the last sync
-- @param pages the open document's page count
-- @return Reader's position (0-1), or nil if there's nothing new
function Sync:newerPosition(entry, percent, fetched, pages)
    local queued = self.lib:queuedProgress(entry.id)
    local remote = fetched
    if not remote then
        -- with unsent progress, entry.reading_progress is this device's own position
        if queued then return nil end
        remote = entry.reading_progress
    end
    if not remote then return nil end
    local base = entry.progress_base
    if not queued then entry.reading_progress = remote end
    -- (the old base is kept then, so that several small steps add up to a change)
    local unchanged = base and math.abs(remote - base) < Sync.turnGap(pages)
    if not unchanged then entry.progress_base = remote end
    self.lib:flush()
    if unchanged or remote <= 0.01 or not percent then return nil end
    -- never compared before (older plugin version): unsent progress here is probably newer
    if not base and queued then return nil end
    return Sync.worthAsking(remote, percent, pages) and remote or nil
end

--- Send only this document's queued position (before the device sleeps), unless Reader's
-- position changed somewhere else: then it stays queued, and you're asked after waking.
-- @param fetched Reader's position, just fetched
-- @param pages the open document's page count
-- @return true if it was sent
function Sync:sendPosition(entry, fetched, pages)
    local queued = self.lib:queuedProgress(entry.id)
    if not queued or not fetched then return false end
    if entry.progress_base and math.abs(fetched - entry.progress_base) >= Sync.turnGap(pages) then
        return false
    end
    if not self.api:updateDocument(entry.id, { reading_progress = queued }, "quick") then return false end
    entry.reading_progress = queued
    entry.progress_base = queued
    self.lib:dropQueuedProgress(entry.id)
    return true
end

Sync.POSITION_CHECKS = 10 -- positions looked up before sending, at most (Readwise allows 20 a minute)

--- Has someone read further on in Reader, or on another device, than the queued position?
-- Then it isn't sent, and you're asked when you open the document here.
-- @return Reader's position, or nil to go ahead (also when it can't be looked up)
function Sync:furtherInReader(item)
    local entry, queued = self.lib:getDoc(item.id), item.fields.reading_progress
    if not queued or not entry or not entry.progress_base then return nil end
    local there = self.api:getProgress(item.id)
    if there and there < 0.99 and there > queued + 0.0005 and math.abs(there - entry.progress_base) >= 0.0005 then
        return there
    end
    return nil
end

--- Send queued updates and highlights.
-- @return sent_count, err (err is set when we stopped because of a network problem)
function Sync:flushQueue()
    local queue = self.lib:queue()
    local remaining = {}
    local sent = 0
    local stop_err
    local checks = 0
    for _, item in ipairs(queue) do
        if not stop_err and item.op == "update" and item.fields.reading_progress and checks < Sync.POSITION_CHECKS then
            checks = checks + 1
            local there = self:furtherInReader(item)
            if there then
                item.fields.reading_progress = nil
                self.lib:getDoc(item.id).reading_progress = there
            end
        end
        if stop_err then
            table.insert(remaining, item)
        elseif item.op == "update" and next(item.fields) == nil then -- luacheck: ignore 542
            -- only had a position that's not to be sent
        elseif item.op == "update" then
            local ok, err, code = self.api:updateDocument(item.id, item.fields)
            if ok then
                sent = sent + 1
                local entry = self.lib:getDoc(item.id)
                if entry then
                    if item.fields.location then entry.location = item.fields.location end
                    if item.fields.reading_progress then
                        entry.reading_progress = item.fields.reading_progress
                        entry.progress_base = item.fields.reading_progress
                    end
                end
            elseif err == "http_error" and code and code >= 400 and code < 500 and code ~= 429 then
                logger.warn("Readwise: dropping update for", item.id, "HTTP", code)
            else
                stop_err = err
                table.insert(remaining, item)
            end
        elseif item.op == "highlight" then
            local done, err = self:pushHighlight(item)
            if done then
                sent = sent + 1
            elseif err then
                stop_err = err
                table.insert(remaining, item)
            end
        elseif item.op == "save" then
            local result, err = self:saveLink(item.url, item.location)
            if result then
                sent = sent + 1
            elseif err == "refused" then
                logger.warn("Readwise: Reader didn't accept a link, dropped")
            else
                stop_err = err
                table.insert(remaining, item)
            end
        end
    end
    self.lib:setQueue(remaining)
    return sent, stop_err
end

--- Save a link to Reader and, with a location, move it there. Doing it again is harmless:
-- Reader uses the document it already has.
-- @param mode see API:request
-- @return "added", "exists" (it was already in Reader) or "not_moved" (saved, but Reader
--   refused the move); or nil + "refused" (trying again won't help) or another error
function Sync:saveLink(url, location, mode)
    -- a wrong token (401, 403) can be put right, so the link is worth keeping
    local function isFinal(err, code)
        return err == "http_error" and code and code >= 400 and code < 500
            and code ~= 401 and code ~= 403 and code ~= 408 and code ~= 429
    end
    local ok, doc, code = self.api:saveUrl(url, mode)
    if not ok then return nil, isFinal(doc, code) and "refused" or doc end
    local result = code == 200 and "exists" or "added"
    local entry = type(doc.id) == "string" and self.lib:getDoc(doc.id) or nil
    -- saving a link again moves its document to Reader's default location: put it back if
    -- it was in the shortlist
    if not location and result == "exists" and entry and entry.location == "shortlist" then
        location = "shortlist"
    end
    if not location then return result end
    if type(doc.id) ~= "string" then return "not_moved" end
    local moved, err, move_code = self.api:updateDocument(doc.id, { location = location }, mode)
    if not moved then
        if isFinal(err, move_code) then return "not_moved" end
        return nil, err
    end
    if entry then
        entry.location = location
        self.lib:flush()
    end
    return result
end

--- Push one queued highlight. Returns true when sent (or permanently failed),
-- false + err for retryable errors.
function Sync:pushHighlight(item)
    local entry = self.lib:getDoc(item.id)
    if not entry then return true end -- document gone; nothing to attach to
    if entry.pushed and entry.pushed[item.key] then return true end
    local text = normalizeText(item.text)
    if text == "" then return true end
    local note = item.note and normalizeText(item.note) or nil
    if note == "" then note = nil end

    -- 1. attach directly to the Reader document
    local ok, err, code = self.api:createReaderHighlight(item.id, text, note)
    if not ok and (err == "network_error" or code == 429 or (code and code >= 500)) then
        return false, err
    end
    if not ok then
        -- 2. text didn't match the Reader document exactly: fall back to the v2 highlights API
        logger.info("Readwise: Reader highlight rejected (HTTP", code, "), using v2 API")
        local hl = {
            text = text:sub(1, 8191),
            note = note and note:sub(1, 8191) or nil,
            title = entry.title and entry.title:sub(1, 511) or nil,
            author = entry.author and entry.author:sub(1, 1024) or nil,
            source_url = entry.source_url or entry.url,
            source_type = "koreader_readwise",
            category = "articles",
            highlighted_at = toIso(item.datetime),
        }
        ok, err, code = self.api:createV2Highlights({ hl })
        if not ok then
            if err == "network_error" or code == 429 or (code and code >= 500) then
                return false, err
            end
            logger.warn("Readwise: highlight dropped, HTTP", code)
            return true
        end
    end
    entry.pushed = entry.pushed or {}
    entry.pushed[item.key] = true
    return true
end

--- Queue highlights from a KOReader annotation list that haven't been sent yet.
-- @return number queued
function Sync:queueAnnotations(entry, annotations)
    local n = 0
    for _, a in ipairs(annotations or {}) do
        if a.drawer and a.text and a.text ~= "" then -- highlights only, not page bookmarks
            local key = tostring(a.datetime) .. "|" .. tostring(a.pos0)
            if not (entry.pushed and entry.pushed[key]) then
                self.lib:queueHighlight(entry.id, key, a.text, a.note, a.datetime)
                n = n + 1
            end
        end
    end
    return n
end

--- Full sync: replay queue, download wanted documents, and handle documents moved away.
-- @param progress function(text) -> return false to abort
-- @return stats table, or nil + err
function Sync:syncAll(progress)
    progress = progress or function() return true end
    local stats = { sent = 0, downloaded = 0, removed = 0, failed = 0 }

    if progress("Sending changes to Readwise…") == false then return nil, "aborted" end
    local sent, qerr = self:flushQueue()
    stats.sent = sent
    if qerr == "network_error" then return nil, qerr end

    local started = isoNow()
    -- adding images to articles already on the device is limited per sync; new
    -- downloads always get theirs
    local backfill_until = os.time() + (self.backfill_seconds or 300)
    stats.images = 0
    stats.covers = 0
    stats.times = 0
    local last_sync = self.lib:get("last_sync")

    -- 0. Unfinished EPUBs from any location
    local got, unfinished = self:downloadUnfinishedEpubs(stats, progress)
    if not got then return nil, unfinished end

    -- 1. Download new/updated documents for each wanted location
    local keeps = {}
    for _, location in ipairs(Sync.LOCATIONS) do
        if self:isWanted(location) then
            local name = Sync.LOCATION_NAMES[location]
            if progress("Fetching " .. name .. "…") == false then return nil, "aborted" end
            local count = 0
            local cap = self:getCap()
            local listed = 0
            local keep = {}
            for id in pairs(unfinished) do keep[id] = true end
            local ok, err = self.api:listDocuments({
                location = location,
                -- with a cap we always look at the newest N (cheap: 1-2 pages);
                -- without one, only what changed since the last sync
                updatedAfter = not cap and last_sync or nil,
                withHtmlContent = true,
                withRawSourceUrl = self.lib:get("include_pdf_epub") or nil,
                limit = cap and math.min(cap, 50) or 50,
            }, function(results)
                for _, doc in ipairs(results) do
                    local is_doc = doc.parent_id == nil or type(doc.parent_id) ~= "string"
                    if is_doc and cap then
                        if listed >= cap then return "stop" end
                        listed = listed + 1
                        keep[doc.id] = true
                    end
                    if is_doc then
                        local entry = self.lib:upsertFromApi(doc)
                        if not fileExists(entry.file) and self:findCopy(entry) then
                            logger.dbg("Readwise: already on this device, not downloaded", entry.id)
                        elseif not fileExists(entry.file) and self:isCleared(entry) then
                            logger.dbg("Readwise: finished and removed from this device, not downloaded", entry.id)
                        elseif not fileExists(entry.file) then
                            count = count + 1
                            if progress(string.format("%s: downloading %d\n%s", name, count, entry.title)) == false then
                                return false
                            end
                            local path, werr = self:writeDocument(entry, doc)
                            if path then
                                stats.downloaded = stats.downloaded + 1
                            elseif werr ~= "skipped" and werr ~= "no_content" then
                                stats.failed = stats.failed + 1
                                logger.warn("Readwise: could not save", entry.id, werr)
                            end
                        elseif self:wantImages(entry) and entry.images ~= 1 and entry.file:match("%.html$")
                                and os.time() < backfill_until
                                and not self.is_open(entry.file) and not self.is_used(entry.file) then
                            -- downloaded before images were on, and not opened yet: rewrite with images
                            if progress(string.format("%s: adding images\n%s", name, entry.title)) == false then
                                return false
                            end
                            if self:writeDocument(entry, doc, { image_deadline = backfill_until }) then
                                stats.images = stats.images + 1
                            end
                        end
                    end
                end
                self.lib:flush()
                if cap and listed >= cap then return "stop" end
            end)
            if not ok then return nil, err end
            if cap then keeps[location] = keep end
        end
    end
    -- only now, when documents that moved to another of these locations are known to be there
    for location, keep in pairs(keeps) do
        stats.trimmed = (stats.trimmed or 0) + self:trimLocation(location, keep)
    end

    -- 1b. Articles kept on the device but not in the lists above (older ones you've
    -- started): fetch them one by one to add images, while there's time left
    for _, entry in pairs(self.lib:allDocs()) do
        if os.time() >= backfill_until then break end
        local needs_images = entry.images ~= 1 and fileExists(entry.file) and entry.file:match("%.html$")
            and self:wantImages(entry) and not self.is_open(entry.file) and not self.is_used(entry.file)
        local needs_cover_url = self:needsCover(entry) and self:wantImageCover(entry)
            and not entry.image_url_known
        if self:isWanted(entry.location) and (needs_images or needs_cover_url) then
            local what = needs_images and "Adding images" or "Looking up cover"
            if progress(string.format("%s\n%s", what, entry.title)) == false then return nil, "aborted" end
            local ok, doc = self.api:getDocument(entry.id)
            if ok and type(doc) == "table" then
                self.lib:upsertFromApi(doc)
                if needs_images and self:writeDocument(entry, doc, { image_deadline = backfill_until }) then
                    stats.images = stats.images + 1
                end
            else
                if needs_images then entry.images = 0 end -- try again next sync
                if doc == "network_error" then break end
            end
        end
    end
    self.lib:flush()

    -- 1c. Covers: Readwise's preview image for each document on the device
    if self.set_cover and self.lib:get("covers") then
        local cover_until = os.time() + (self.cover_seconds or 180)
        local n = 0
        for _, entry in pairs(self.lib:allDocs()) do
            if os.time() >= cover_until then break end
            if self:needsCover(entry) and (entry.image_url or entry.image_url_known
                    or not self:wantImageCover(entry)) then
                n = n + 1
                if n % 5 == 1 and progress(string.format("Adding covers\n%s", entry.title)) == false then
                    return nil, "aborted"
                end
                if self:fetchCover(entry) then stats.covers = stats.covers + 1 end
            elseif self:needsTime(entry) then
                n = n + 1
                if n % 5 == 1 and progress(string.format("Adding reading times to covers\n%s", entry.title)) == false then
                    return nil, "aborted"
                end
                if self:addTime(entry) then stats.times = stats.times + 1 end
            end
        end
        self.lib:flush()
    end

    -- 2. Documents that moved out of the wanted locations (e.g. archived elsewhere)
    if last_sync then
        if progress("Checking for moved documents…") == false then return nil, "aborted" end
        local ok, docs = self.api:listDocuments({ updatedAfter = last_sync })
        if not ok then return nil, docs end
        for _, doc in ipairs(docs) do
            local entry = self.lib:getDoc(doc.id)
            if entry then
                self.lib:upsertFromApi(doc)
            end
        end
    end
    for id, entry in pairs(self.lib:allDocs()) do
        if entry.location and not self:isWanted(entry.location) and not self:staysAnywhere(entry)
                and fileExists(entry.file)
                and self.lib:get("delete_when_archived") and not self.is_open(entry.file) then
            self:removeLocal(entry)
            stats.removed = stats.removed + 1
        end
        -- forget documents that are neither on disk nor in a wanted location
        if not fileExists(entry.file) and not self:isWanted(entry.location) then
            self.lib:removeDoc(id)
        end
    end

    self.lib:set("last_sync", started)

    self:fixFontSizes()
    self.lib:flush()

    -- 3. A folder for each location: move what's in another one
    stats.sorted = self:sortIntoFolders(nil, progress)

    -- 4. One copy of each EPUB
    if self.lib:get("include_pdf_epub") then
        if progress("Looking for duplicate EPUBs…") == false then return stats end
        stats.copies_removed, stats.duplicates = self:removeUnusedCopies()
    end
    return stats
end

return Sync
