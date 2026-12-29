--[[--
Persistent state for the Readwise plugin: settings, the local document index,
and the queue of changes waiting to be sent to Readwise.

Shared (singleton) between the File Manager and Reader instances of the plugin.

@module readwise.library
]]

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")

local Library = {}

local DEFAULT_LOCATIONS = { new = true, later = true, shortlist = true, archive = false }

function Library:load()
    if self.store then return self end
    self.store = LuaSettings:open(DataStorage:getSettingsDir() .. "/readwise.lua")
    local d = self.store.data
    d.docs = d.docs or {}
    d.queue = d.queue or {}
    d.locations = d.locations or DEFAULT_LOCATIONS
    if d.archive_when_finished == nil then d.archive_when_finished = true end
    if d.sync_on_close == nil then d.sync_on_close = true end
    if d.delete_when_archived == nil then d.delete_when_archived = true end
    if d.include_pdf_epub == nil then d.include_pdf_epub = true end
    -- unfinished EPUBs from every location, also ones that aren't synced
    if d.unfinished_epubs == nil then d.unfinished_epubs = false end
    -- newest N documents kept per location; 0 = all
    if d.max_per_location == nil then d.max_per_location = 100 end
    if d.images == nil then d.images = true end
    -- images in emails/newsletters often include trackers that tell the sender you opened it
    if d.images_email == nil then d.images_email = false end
    if d.collections == nil then d.collections = true end
    if d.tag_collections == nil then d.tag_collections = true end
    if d.book_collection == nil then d.book_collection = true end
    if d.covers == nil then d.covers = true end
    return self
end

function Library:get(key) return self.store.data[key] end
function Library:set(key, value) self.store.data[key] = value; self:flush() end
function Library:flush() self.store:flush() end

function Library:getDirectory()
    local dir = self.store.data.directory
    if dir and dir ~= "" then return dir end
    local home = G_reader_settings and G_reader_settings:readSetting("home_dir")
    if not home or home == "" then
        home = require("device").home_dir or DataStorage:getDataDir()
    end
    return home .. "/Readwise"
end

-- Token file ----------------------------------------------------------------

Library.TOKEN_FILENAME = "readwise_token.txt"

--- Look for a token file copied over USB, save its token, and delete the file.
-- @param dirs list of folders to look in
-- @return "imported", "invalid" (path also returned), or nil if no file was found
function Library:importTokenFile(dirs)
    for _, dir in ipairs(dirs) do
        local path = dir .. "/" .. Library.TOKEN_FILENAME
        local fh = io.open(path, "rb")
        if fh then
            local content = fh:read("*a") or ""
            fh:close()
            -- accept the bare token, optionally with "Token " in front, plus any whitespace
            local token = content:gsub("^\239\187\191", "")           -- UTF-8 BOM (Windows Notepad)
                                 :gsub("^%s*[Tt]oken%s+", "")
                                 :gsub("%s", "")
            if token:match("^[%w_%-]+$") and #token >= 20 and #token <= 200 then
                self:set("token", token)
                os.remove(path)
                return "imported", path
            end
            return "invalid", path
        end
    end
    return nil
end

-- Documents ---------------------------------------------------------------

function Library:getDoc(id) return self.store.data.docs[id] end

function Library:allDocs() return self.store.data.docs end

--- Insert or update a document's metadata from an API result.
function Library:upsertFromApi(api_doc)
    local docs = self.store.data.docs
    local entry = docs[api_doc.id] or { id = api_doc.id, pushed = {} }
    local function s(v) if type(v) == "string" then return v end return nil end
    entry.title = s(api_doc.title) or entry.title or "Untitled"
    entry.author = s(api_doc.author) or entry.author
    entry.site_name = s(api_doc.site_name) or entry.site_name
    entry.url = s(api_doc.url) or entry.url
    entry.source_url = s(api_doc.source_url) or entry.source_url
    entry.category = s(api_doc.category) or entry.category
    entry.location = s(api_doc.location) or entry.location
    entry.updated_at = s(api_doc.updated_at) or entry.updated_at
    entry.saved_at = s(api_doc.saved_at) or entry.saved_at
    entry.word_count = type(api_doc.word_count) == "number" and api_doc.word_count or entry.word_count
    if api_doc.image_url ~= nil then -- present in the response (a string, or JSON null)
        entry.image_url = type(api_doc.image_url) == "string" and api_doc.image_url ~= "" and api_doc.image_url or nil
        entry.image_url_known = true
    end
    if type(api_doc.tags) == "table" then
        local tags = {}
        for key, tag in pairs(api_doc.tags) do
            local name = type(tag) == "table" and type(tag.name) == "string" and tag.name or key
            if type(name) == "string" and name ~= "" then table.insert(tags, name) end
        end
        table.sort(tags)
        entry.tags = tags
    end
    if type(api_doc.reading_progress) == "number" then
        entry.reading_progress = api_doc.reading_progress
    end
    docs[api_doc.id] = entry
    return entry
end

function Library:findByPath(path)
    if not path then return nil end
    for _, entry in pairs(self.store.data.docs) do
        if entry.file == path then return entry end
    end
    return nil
end

function Library:removeDoc(id)
    self.store.data.docs[id] = nil
end

--- Documents in a location, newest saved first.
function Library:docsInLocation(location)
    local list = {}
    for _, entry in pairs(self.store.data.docs) do
        if entry.location == location then table.insert(list, entry) end
    end
    table.sort(list, function(a, b) return (a.saved_at or "") > (b.saved_at or "") end)
    return list
end

-- Queue -------------------------------------------------------------------

--- Queue a document update. Updates to the same document are merged.
function Library:queueUpdate(id, fields)
    local queue = self.store.data.queue
    for _, item in ipairs(queue) do
        if item.op == "update" and item.id == id then
            for k, v in pairs(fields) do item.fields[k] = v end
            self:flush()
            return
        end
    end
    local copy = {}
    for k, v in pairs(fields) do copy[k] = v end
    table.insert(queue, { op = "update", id = id, fields = copy })
    self:flush()
end

--- The progress waiting to be sent for a document, or nil.
function Library:queuedProgress(id)
    for _, item in ipairs(self.store.data.queue) do
        if item.op == "update" and item.id == id then return item.fields.reading_progress end
    end
    return nil
end

--- Forget the progress waiting to be sent for a document (other changes stay queued).
function Library:dropQueuedProgress(id)
    local queue = self.store.data.queue
    for i = #queue, 1, -1 do
        local item = queue[i]
        if item.op == "update" and item.id == id then
            item.fields.reading_progress = nil
            if next(item.fields) == nil then table.remove(queue, i) end
        end
    end
    self:flush()
end

function Library:queueHighlight(id, key, text, note, datetime)
    local queue = self.store.data.queue
    for _, item in ipairs(queue) do
        if item.op == "highlight" and item.id == id and item.key == key then
            item.text, item.note = text, note
            self:flush()
            return
        end
    end
    table.insert(queue, { op = "highlight", id = id, key = key, text = text, note = note, datetime = datetime })
    self:flush()
end

--- Queue a link to be saved to Reader. `location` is nil for Reader's default.
function Library:queueSave(url, location)
    local queue = self.store.data.queue
    for _, item in ipairs(queue) do
        if item.op == "save" and item.url == url then
            item.location = location or item.location
            self:flush()
            return
        end
    end
    table.insert(queue, { op = "save", url = url, location = location })
    self:flush()
end

function Library:queue() return self.store.data.queue end

function Library:setQueue(q)
    self.store.data.queue = q
    self:flush()
end

return Library
