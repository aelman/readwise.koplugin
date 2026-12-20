--[[--
Sync logic: KOReader books ↔ Readwise Books library, sending reading sessions and shelf
changes. No UI here; the caller supplies the books and stores the state.

State (a LuaSettings-like store with readSetting/saveSetting/flush):
  links  = { [md5] = { book_id, title, how } | { skip = true } }
  sent   = { [md5] = end time (seconds) of the last session sent }
  since  = send only sessions that started after this (nil until you choose)
  shelved = { [md5] = "finished" } once marked finished, so it's done only once

@module readwisebooks.sync
]]

local Match = require("booksmatch")
local Stats = require("booksstats")

local Sync = {}
Sync.__index = Sync

local function iso(t) return os.date("!%Y-%m-%dT%H:%M:%SZ", t) end
Sync.iso = iso

--- @param opts { api, state, db (statistics db or nil), local_books = list of
--   { md5, file, title, authors, isbns, complete }, device = { type, vendor, model }, now }
function Sync:new(opts)
    local o = setmetatable({}, self)
    for k, v in pairs(opts) do o[k] = v end
    o.now = o.now or os.time()
    for _, key in ipairs{ "links", "sent", "shelved" } do
        if type(o.state:readSetting(key)) ~= "table" then o.state:saveSetting(key, {}) end
    end
    return o
end

function Sync:get(key) return self.state:readSetting(key) end

--- KOReader books that have reading statistics: local_books joined with the stats db.
function Sync:books()
    local stats_books = self.db and Stats.books(self.db) or {}
    local out = {}
    for _, b in ipairs(self.local_books or {}) do
        local s
        -- the record with this fingerprint; if several, the one with the book's title,
        -- else the one opened last
        for _, rec in ipairs(b.md5 and stats_books[b.md5] or {}) do
            local title_match = b.title and rec.title == b.title
            if not s or (title_match and s.title ~= b.title)
                    or ((title_match or s.title ~= b.title) and rec.last_open > s.last_open) then
                s = rec
            end
        end
        if s then
            local authors = b.authors
            if (not authors or authors == "") and s.authors ~= "N/A" then authors = s.authors end
            table.insert(out, { md5 = b.md5, file = b.file, stats_id = s.id,
                title = (b.title and b.title ~= "") and b.title or s.title, authors = authors,
                isbns = b.isbns or {}, complete = b.complete, from_reader = b.from_reader, kind = b.kind,
                percent = b.percent })
        end
    end
    table.sort(out, function(a, b) return (a.title or ""):lower() < (b.title or ""):lower() end)
    return out
end

--- Sessions of `book` not sent yet.
function Sync:pending(book)
    if not self.db then return {} end
    local after = math.max(self:get("since") or 0, self:get("sent")[book.md5] or 0)
    local sessions = Stats.group(Stats.rows(self.db, book.stats_id, after), book.percent)
    -- skip any that overlap one already sent (a session still going on when it was sent)
    local out = {}
    for _, s in ipairs(sessions) do
        if s.started_at > after then table.insert(out, s) end
    end
    return out
end

--- How many sessions all books have in total (for the first-sync question).
function Sync:countAll()
    if not self.db then return 0 end
    local n = 0
    for _, b in ipairs(self:books()) do
        n = n + #Stats.group(Stats.rows(self.db, b.stats_id, 0))
    end
    return n
end

function Sync:link(md5, lib_book, how)
    self:get("links")[md5] = { book_id = lib_book.id, title = lib_book.title, how = how or "manual" }
    self.state:flush()
end
function Sync:skip(md5)
    self:get("links")[md5] = { skip = true }
    self.state:flush()
end
function Sync:unlink(md5)
    self:get("links")[md5] = nil
    self.state:flush()
end

--- Add `book` to your Readwise Books library (by ISBN, or title and author) as Currently
-- reading, started when you first opened it, and link it.
-- If Readwise finds it's a book you already have (under another title), it updates that
-- book instead; its shelf and dates are then put back as they were.
-- @param by_id optional { [id] = library book } (fetched when not given)
-- @return the linked library book, or nil and an error
function Sync:addToBooks(book, by_id)
    if not by_id then
        local ok, library = self.api:listBooks()
        if not ok then return nil, library end
        by_id = {}
        for _, lb in ipairs(library) do by_id[lb.id] = lb end
    end
    local first = self.db and book.stats_id and Stats.rows(self.db, book.stats_id, 0)[1]
    local started = first and iso(first.start_time) or nil
    local product = book.isbns[1] and { isbn = book.isbns[1] } or { title = book.title, author = book.authors }
    local ok, results = self.api:createBooks({ { product = product, status = "currently_reading",
        started_reading_at = started } })
    local r = ok and results[1]
    if not (r and (r.status == "created" or r.status == "existing") and r.book_id) then
        return nil, (r and r.error) or results
    end
    local before = by_id[r.book_id]
    if before then
        local restore = { id = before.id }
        if before.status ~= "currently_reading" and before.status ~= "unsorted" then restore.status = before.status end
        if before.started_reading_at then restore.started_reading_at = before.started_reading_at end
        if restore.status or restore.started_reading_at then self.api:updateBooks({ restore }) end
        self:link(book.md5, before, "existing")
        return before
    end
    local lb = { id = r.book_id, title = book.title, status = "currently_reading", started_reading_at = started }
    by_id[lb.id] = lb
    self:link(book.md5, lb, "added")
    return lb
end

--- Link unlinked books that match a library book by ISBN or title and author.
-- @return number of new links
function Sync:autoMatch(books, library)
    local links, n = self:get("links"), 0
    for _, b in ipairs(books) do
        if not links[b.md5] then
            local lb, how = Match.find(b, library)
            if lb then
                links[b.md5] = { book_id = lb.id, title = lb.title, how = how }
                n = n + 1
            end
        end
    end
    return n
end

local START_SHELVES = { unsorted = true, interested = true, want_to_read = true, paused = true }

--- Sync everything.
-- @param progress optional function(text) -> false to abort
-- @return stats { sessions, books, shelved, matched, unmatched = {books}, missing = {titles} } or nil, error
function Sync:run(progress)
    progress = progress or function() return true end
    local books = self:books()
    if progress("Reading your Readwise Books library…") == false then return nil, "aborted" end
    local ok, library = self.api:listBooks()
    if not ok then return nil, library end
    local by_id = {}
    for _, lb in ipairs(library) do by_id[lb.id] = lb end

    local stats = { sessions = 0, books = 0, shelved = 0, unmatched = {}, missing = {}, added = {}, add_failed = {} }
    stats.matched = self:autoMatch(books, library)
    self.state:flush()

    local links, sent, shelved = self:get("links"), self:get("sent"), self:get("shelved")
    -- Readwise Reader EPUBs that aren't in Readwise Books yet are added to it
    for _, b in ipairs(books) do
        if b.from_reader and b.kind == "epub" and not links[b.md5] and #self:pending(b) > 0 then
            if progress(string.format("Adding to Readwise Books\n%s", b.title)) == false then return nil, "aborted" end
            local lb, err = self:addToBooks(b, by_id)
            if lb then
                table.insert(stats.added, b.title)
            else
                table.insert(stats.add_failed, b.title)
                if err == "network_error" then return nil, err end
            end
        end
    end
    local shelf_updates = {}
    for _, b in ipairs(books) do
        local link = links[b.md5]
        local lb = link and link.book_id and by_id[link.book_id]
        if not link then
            -- Readwise Reader PDFs are synced only when they're in Readwise Books already
            if not b.from_reader and #self:pending(b) > 0 then table.insert(stats.unmatched, b) end
        elseif link.skip then -- luacheck: ignore 542
            -- not synced
        elseif not lb then
            -- removed from Readwise Books: forget the link, it'll be matched again
            links[b.md5] = nil
            table.insert(stats.missing, b.title)
        elseif lb.status ~= "deleted" then
            local sessions = self:pending(b)
            if #sessions > 0 then
                if progress(string.format("Sending %d reading sessions\n%s", #sessions, b.title)) == false then
                    self.state:flush()
                    return nil, "aborted"
                end
                local items = {}
                for _, s in ipairs(sessions) do
                    table.insert(items, {
                        book_id = lb.id, format = "ebook",
                        started_at = iso(s.started_at), ended_at = iso(s.ended_at),
                        paused_seconds = s.paused_seconds,
                        percent_at_start = s.percent_at_start or 0,
                        percent_at_end = s.percent_at_end or s.percent_at_start or 0,
                        device = self.device,
                    })
                end
                local sent_ok, res, partial = self.api:createSessions(items)
                local results = sent_ok and res or partial or {}
                local done = 0
                for i, r in ipairs(results) do
                    if r.status == "created" or r.status == "existing" then
                        sent[b.md5] = sessions[i].ended_at
                        done = done + 1
                    else
                        break -- keep the order: the rest is retried next time
                    end
                end
                self.state:flush()
                stats.sessions = stats.sessions + done
                if done > 0 then stats.books = stats.books + 1 end
                if not sent_ok then return nil, res end
                if done > 0 and START_SHELVES[lb.status] and self.update_shelves ~= false then
                    table.insert(shelf_updates, { id = lb.id, status = "currently_reading",
                        started_reading_at = lb.started_reading_at == nil and iso(sessions[1].started_at) or nil })
                    lb.status = "currently_reading"
                end
            end
            if b.complete and self.update_shelves ~= false and lb.status ~= "finished" and not shelved[b.md5] then
                local last = sent[b.md5] or self.now
                -- replace a currently_reading update queued above
                for i = #shelf_updates, 1, -1 do
                    if shelf_updates[i].id == lb.id then table.remove(shelf_updates, i) end
                end
                table.insert(shelf_updates, { id = lb.id, status = "finished", finished_reading_at = iso(last),
                    started_reading_at = lb.started_reading_at == nil and iso(last) or nil, _md5 = b.md5 })
            end
        end
    end
    if #shelf_updates > 0 then
        local md5s = {}
        for i, u in ipairs(shelf_updates) do md5s[i] = u._md5; u._md5 = nil end
        local up_ok, res, partial = self.api:updateBooks(shelf_updates)
        for i, r in ipairs(up_ok and res or partial or {}) do
            if r.status == "updated" then
                stats.shelved = stats.shelved + 1
                if md5s[i] then shelved[md5s[i]] = "finished" end
            end
        end
        if not up_ok then return nil, res end
    end
    self.state:saveSetting("last_sync", self.now)
    self.state:flush()
    return stats
end

return Sync
