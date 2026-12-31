--[[--
Sync logic: KOReader books ↔ Readwise Books library, sending reading sessions and shelf
changes. No UI here; the caller supplies the books and stores the state.

State (a LuaSettings-like store with readSetting/saveSetting/flush):
  links  = { [md5] = { book_id, title, how } | { skip = true } }
  sent   = { [md5] = end time (seconds) of the last session sent }
  since  = send only sessions that started after this (nil until you choose)
  positions = { [md5] = Readwise Books' position (0-1) this device last sent or saw }
  unsure = { [md5] = { {started, ended}, ... } } sent without getting an answer
  refused = { [md5] = { {item, tries}, ... } } sessions Readwise refused, to try again
  stay   = { [md5] = position } you answered the Reader plugin's question about it
  jumps  = { [md5] = { {time, percent}, ... } } jumps to a position from Readwise
  shelved = { [md5] = "finished" } once marked finished, so it's done only once
  uploads = { [md5] = { state, id, title, file, tries, lost, wait_until } } EPUBs sent to
            Readwise; state is "started", "processing", "done", "failed", or "have" (Readwise
            had a file already); lost = transfers that broke off; wait_until = leave it alone
            until then
  highlights = { [md5] = { [key] = note or "" if it's in the book's Reader document, or true if
            it was sent as a separate highlight } } highlights sent (see highlightKey)
  reader_docs = { [md5] = id } the book's file in Readwise Reader
  finished = books on this device that are finished in Readwise (see booksfinished.lua)
  file_positions = { [md5] = position } last one dealt with for that file (see syncFilePosition)

@module readwisebooks.sync
]]

local logger = require("logger")
local Match = require("booksmatch")
local Stats = require("booksstats")

local Sync = {}
Sync.__index = Sync

Sync.FUTURE_SLACK = 600        -- reading dated further ahead than this had a wrong clock
Sync.EARLIEST_NOW = 1735689600 -- 2025: a clock before this was reset
Sync.REFUSED_TRIES = 3         -- times a refused session is sent again, at Sync now

local function iso(t) return os.date("!%Y-%m-%dT%H:%M:%SZ", t) end
Sync.iso = iso

--- Seconds for Readwise's UTC time "YYYY-MM-DDTHH:MM:SS…", or nil.
local function fromIso(text)
    local y, mo, d, h, mi, sec = tostring(text):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
    if not y then return nil end
    y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
    -- days since 1970, with years that start in March
    if mo <= 2 then y, mo = y - 1, mo + 12 end
    local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
        + math.floor((153 * (mo - 3) + 2) / 5) + d - 719469
    return days * 86400 + h * 3600 + mi * 60 + sec
end
Sync.fromIso = fromIso

--- @param opts { api, state, db (statistics db or nil), local_books = list of
--   { md5, file, title, authors, isbns, complete }, device = { type, vendor, model }, now,
--   upload = true to upload EPUBs, check_epub = function(file) -> "ok"|"locked"|"unreadable",
--   highlights = true to send highlights (from local_books' annotations), highlight_limit =
--   how many to add to a Reader document per book, separate_highlights = true to never do that,
--   busy = md5 of a book being uploaded in the background (its upload is left alone),
--   sleep = function(seconds), recheck = true to look at file positions already dealt with }
function Sync:new(opts)
    local o = setmetatable({}, self)
    for k, v in pairs(opts) do o[k] = v end
    o.now = o.now or os.time()
    o.recorded = {} -- [md5] = sessions Readwise has, see fetchRecorded
    o.future = {}   -- [md5] = true if there's reading dated in the future, see pending
    for _, key in ipairs{ "refused", "links", "sent", "shelved", "positions", "unsure", "jumps", "stay", "uploads",
            "reader_docs", "file_positions", "highlights" } do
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
                title = (b.title and b.title ~= "") and b.title or s.title, authors = authors, pages = s.pages,
                isbns = b.isbns or {}, complete = b.complete, from_reader = b.from_reader, kind = b.kind,
                percent = b.percent, on_hold = b.on_hold, size = b.size, last_open = s.last_open })
        end
    end
    table.sort(out, function(a, b) return (a.title or ""):lower() < (b.title or ""):lower() end)
    return out
end

--- Is this moment within a session Readwise has already?
local function isRecorded(recorded, time)
    for _, r in ipairs(recorded or {}) do
        if time >= r.started and time < r.ended then return true end
    end
    return false
end

--- Sessions of `book` not sent yet. Leaves out reading dated in the future, and reading that
-- another device sent, once fetchRecorded has looked for that.
-- @return sessions; and if all there was is in Readwise already, the time it goes up to
function Sync:pending(book)
    if not self.db then return {} end
    -- "- 1": a page that starts the second the last session ended isn't sent yet
    local sent = self:get("sent")[book.md5] or 0
    local latest = self.now + Sync.FUTURE_SLACK
    -- something was sent while the clock was wrong: look at all reading again (what Readwise
    -- has isn't sent twice)
    if sent > latest then sent = 0 end
    local after = math.max(self:get("since") or 0, sent - 1)
    local rows, covered_to, last_covered = {}, nil, false
    self.future[book.md5] = nil
    for _, row in ipairs(Stats.rows(self.db, book.stats_id, after)) do
        if row.start_time > latest or self.now < Sync.EARLIEST_NOW then
            self.future[book.md5] = true
        elseif isRecorded(self.recorded[book.md5], row.start_time) then
            covered_to, last_covered = math.max(covered_to or 0, row.start_time + row.duration), true
        else
            table.insert(rows, row)
            last_covered = false
        end
    end
    -- jumps to a position from Readwise split the reading: the part before ends where you were
    local sessions, first = {}, 1
    local function add(last, percent)
        local part = {}
        for i = first, last do table.insert(part, rows[i]) end
        for _, s in ipairs(Stats.group(part, percent)) do table.insert(sessions, s) end
        first = last + 1
    end
    for _, jump in ipairs(self:get("jumps")[book.md5] or {}) do
        local last = first - 1
        while rows[last + 1] and rows[last + 1].start_time <= jump.time do last = last + 1 end
        if last >= first then add(last, jump.percent) end
    end
    add(#rows, not last_covered and book.percent or nil)
    -- skip any that overlap one already sent (a session still going on when it was sent)
    local out = {}
    for _, s in ipairs(sessions) do
        if s.started_at > after then table.insert(out, s) end
    end
    return out, #rows == 0 and covered_to or nil
end

--- Ask Readwise which sessions it has of these books since their first unsent one: another
-- device with the same reading statistics may have sent them.
-- @param list { { book, library book }, ... }
-- @return true, or nil and an error
function Sync:fetchRecorded(list)
    local ids, md5s, first = {}, {}, nil
    for _, pair in ipairs(list) do
        local b, lb = pair[1], pair[2]
        local pending = self:pending(b)
        local start = pending[1] and pending[1].started_at
        for _, r in ipairs(self.recheck and self:get("refused")[b.md5] or {}) do
            local t = fromIso(r.item.started_at)
            start = math.min(start or t, t)
        end
        if start then
            first = math.min(first or start, start)
            if not md5s[lb.id] then
                md5s[lb.id] = {}
                table.insert(ids, lb.id)
            end
            table.insert(md5s[lb.id], b.md5)
        end
    end
    if #ids == 0 then return true end
    -- (a session that started up to a day earlier can reach into this one)
    local ok, sessions = self.api:listSessions(ids, iso(first - Stats.MAX_LENGTH - 1))
    if not ok then return nil, sessions end
    for _, list_of_md5 in pairs(md5s) do
        for _, md5 in ipairs(list_of_md5) do self.recorded[md5] = {} end
    end
    for _, s in ipairs(sessions) do
        local started, ended = fromIso(s.started_at), fromIso(s.ended_at)
        -- only what a plugin sent: sessions from Kindle or Readwise's own app are other reading
        if started and ended and (s.origin == nil or s.origin == "api") then
            for _, md5 in ipairs(md5s[s.book_id] or {}) do
                table.insert(self.recorded[md5], { started = started, ended = ended })
            end
        end
    end
    return true
end

--- Send sessions. If Readwise refuses a whole request, they go one by one, to find the one
-- it's about.
-- @return results in order, as many as were answered; and an error if it broke off
function Sync:postSessions(items)
    local ok, res, partial, code = self.api:createSessions(items)
    if ok then return res end
    local results = partial or {}
    if code ~= 400 and code ~= 422 then return results, res end
    for i = #results + 1, #items do
        ok, res, partial, code = self.api:createSessions({ items[i] })
        if ok then
            results[i] = res[1] or { status = "error" }
        elseif code == 400 or code == 422 then
            results[i] = { status = "error", error = res }
        else
            return results, res
        end
    end
    return results
end

local function isIn(result) return result.status == "created" or result.status == "existing" end

--- Send the sessions Readwise refused before once more (at Sync now).
-- @return true, or nil and an error
function Sync:retryRefused(b, lb, stats)
    local refused = self:get("refused")[b.md5]
    if not refused or not self.recheck then return true end
    local todo, items = {}, {}
    for _, r in ipairs(refused) do
        if not isRecorded(self.recorded[b.md5], fromIso(r.item.started_at)) then
            r.item.book_id = lb.id
            table.insert(todo, r)
            table.insert(items, r.item)
        end
    end
    local results, err = {}, nil
    if #items > 0 then results, err = self:postSessions(items) end
    local left, sent, given_up = {}, 0, false
    for i, r in ipairs(todo) do
        if results[i] and isIn(results[i]) then
            sent = sent + 1
        else
            if results[i] then r.tries = r.tries + 1 end
            if r.tries >= Sync.REFUSED_TRIES then given_up = true else table.insert(left, r) end
        end
    end
    self:get("refused")[b.md5] = #left > 0 and left or nil
    self.state:flush()
    stats.sessions = stats.sessions + sent
    if given_up then table.insert(stats.given_up, b.title) end
    if err then return nil, err end
    return true, sent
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

--- After a send without an answer: count the sessions Readwise did record as sent
-- (sending a session again would record it twice).
-- @return true, or nil and an error if it can't be checked now
function Sync:settleUnsure(b, lb)
    local unsure = self:get("unsure")[b.md5]
    if not unsure then return true end
    local ok, list = self.api:listSessions(lb.id, iso(unsure[1].started - 1))
    if not ok then return nil, list end
    local recorded = {}
    for _, s in ipairs(list) do
        if type(s.started_at) == "string" then recorded[s.started_at:sub(1, 19)] = true end
    end
    local sent = self:get("sent")
    for _, u in ipairs(unsure) do
        if recorded[iso(u.started):sub(1, 19)] then sent[b.md5] = math.max(sent[b.md5] or 0, u.ended) end
    end
    self:get("unsure")[b.md5] = nil
    self.state:flush()
    return true
end

--- Send a linked book's new sessions, and note the shelf it should move to.
-- @return true, or nil and an error
function Sync:syncLinked(b, lb, stats, shelf_updates, progress)
    local sent, shelved = self:get("sent"), self:get("shelved")
    local checked, check_err = self:settleUnsure(b, lb)
    if not checked then return nil, check_err end
    if not self.recorded[b.md5] then
        local fetched, fetch_err = self:fetchRecorded({ { b, lb } })
        if not fetched then return nil, fetch_err end
    end
    local retried, retry_result = self:retryRefused(b, lb, stats)
    if not retried then return nil, retry_result end
    local done = retry_result or 0
    local sessions, covered_to = self:pending(b)
    if covered_to then
        sent[b.md5] = covered_to
        self.state:flush()
    end
    if #sessions > 0 and not self:mustWait(b, lb, sessions) then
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
        -- if the answer never arrives, they may have been recorded: remember to check
        local unsure = {}
        for _, s in ipairs(sessions) do table.insert(unsure, { started = s.started_at, ended = s.ended_at }) end
        self:get("unsure")[b.md5] = unsure
        self.state:flush()
        local results, send_err = self:postSessions(items)
        if not send_err then self:get("unsure")[b.md5] = nil end
        for i, r in ipairs(results) do
            sent[b.md5] = sessions[i].ended_at
            if isIn(r) then
                self:get("positions")[b.md5] = items[i].percent_at_end
                done = done + 1
                stats.sessions = stats.sessions + 1
            else
                -- kept apart, so that it doesn't hold up the reading after it
                logger.warn("Readwise Books: session refused", items[i].started_at, r.error)
                local refused = self:get("refused")
                refused[b.md5] = refused[b.md5] or {}
                table.insert(refused[b.md5], { item = items[i], tries = 0 })
            end
        end
        self.state:flush()
        if send_err then
            if done > 0 then stats.books = stats.books + 1 end
            return nil, send_err
        end
        if done > 0 and START_SHELVES[lb.status] and self.update_shelves ~= false then
            table.insert(shelf_updates, { id = lb.id, status = "currently_reading",
                started_reading_at = lb.started_reading_at == nil and iso(sessions[1].started_at) or nil })
            lb.status = "currently_reading"
        end
    end
    if done > 0 then stats.books = stats.books + 1 end
    if b.complete and self.update_shelves ~= false and lb.status ~= "finished" and not shelved[b.md5] then
        local last = math.min(sent[b.md5] or self.now, self.now)
        -- replace a currently_reading update queued above
        for i = #shelf_updates, 1, -1 do
            if shelf_updates[i].id == lb.id then table.remove(shelf_updates, i) end
        end
        table.insert(shelf_updates, { id = lb.id, status = "finished", finished_reading_at = iso(last),
            started_reading_at = lb.started_reading_at == nil and iso(last) or nil, _md5 = b.md5 })
    end
    return true
end

--- @param by_id optional { [id] = library book }, to note the new shelves in
-- @return true, or nil and an error
function Sync:applyShelves(shelf_updates, stats, by_id)
    local shelved = self:get("shelved")
    if #shelf_updates > 0 then
        local md5s = {}
        for i, u in ipairs(shelf_updates) do md5s[i] = u._md5; u._md5 = nil end
        local up_ok, res, partial = self.api:updateBooks(shelf_updates)
        for i, r in ipairs(up_ok and res or partial or {}) do
            if r.status == "updated" then
                stats.shelved = stats.shelved + 1
                if md5s[i] then shelved[md5s[i]] = "finished" end
                local lb = by_id and by_id[shelf_updates[i].id]
                if lb then lb.status = shelf_updates[i].status end
            end
        end
        if not up_ok then return nil, res end
    end
    return true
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

--- The smallest change (0-1) that isn't rounding: half a page, or 0.5% in a short document.
function Sync.turnGap(pages)
    if not pages or pages < 1 then return 0.005 end
    return math.min(0.005, math.max(0.0002, 0.5 / pages))
end

--- Readwise Books' position in a book, if it changed somewhere else since this device last
-- knew it (state `positions`), so each new position is reported once.
-- @param lb the library book, just fetched
-- @param percent current position on this device (0-1)
-- @return 0-1, or nil if there's nothing new
function Sync:newerPosition(b, lb, percent)
    local remote = lb.progress
    if type(remote) ~= "number" then return nil end
    local positions = self:get("positions")
    local base = positions[b.md5]
    -- (the old one is kept then, so that several small steps add up to a change)
    local unchanged = base and math.abs(remote - base) < Sync.turnGap(b.pages)
    if unchanged then return nil end
    positions[b.md5] = remote
    local stay = self:get("stay")[b.md5]
    self:get("stay")[b.md5] = nil
    self.state:flush()
    if stay and math.abs(remote - stay) < Sync.placeGap(b.pages) then return nil end
    -- not started, or finished: no place to go to
    if remote <= 0.01 or remote >= 0.99 or not percent then return nil end
    -- never compared before: reading here that wasn't sent yet is probably newer
    if not base and #self:pending(b) > 0 then return nil end
    return Sync.worthAsking(remote, percent, b.pages) and remote or nil
end

--- True if Readwise Books' position changed somewhere else (without marking it as known).
function Sync:movedElsewhere(b, lb)
    local base = self:get("positions")[b.md5]
    return base ~= nil and type(lb.progress) == "number" and math.abs(lb.progress - base) >= Sync.turnGap(b.pages)
end

--- Should these sessions wait? Readwise takes the end of the last one as your place in the
-- book, so an old place would replace a newer one:
-- - you went to Readwise's position after them, and haven't read there yet; or
-- - you've read further on another device, and here a page or two was just left open.
-- They're sent with your next reading.
function Sync:mustWait(b, lb, sessions)
    local last = sessions[#sessions]
    if not last then return false end
    local jumps = self:get("jumps")[b.md5] or {}
    local jump = jumps[#jumps]
    if jump and last.started_at <= jump.time then return true end
    local ended = last.percent_at_end
    if not self:movedElsewhere(b, lb) or lb.progress >= 0.99 or not ended then return false end
    local gap = Sync.placeGap(b.pages)
    -- (a session starts at the end of the page before)
    local page = b.pages and b.pages > 0 and 1 / b.pages or 0
    return lb.progress > ended and Sync.worthAsking(lb.progress, ended, b.pages)
        and ended - (sessions[1].percent_at_start or ended) <= gap + page
end

-- (unlike Match.normTitle this keeps subtitles, which can be all that tells volumes apart)
local function plainTitle(t)
    t = (t or ""):lower():gsub("‘", "'"):gsub("’", "'"):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    return t
end

--- The Reader document of a book's file: { id, reading_progress }.
-- @param search true to search for it in a quick sync too
-- @return ok, document (nil if there's none, or several it could be) or error
function Sync:readerDoc(b, search)
    local ids = self:get("reader_docs")
    if ids[b.md5] then
        local ok, doc = self.api:getReaderDoc(ids[b.md5])
        if not ok then return false, doc end
        if doc then return true, doc end
        ids[b.md5] = nil -- deleted: look for another
    end
    -- a quick sync searches only for a file that's known to be there
    local up = self:get("uploads")[b.md5]
    if self.api.quick and not search and not (up and (up.state == "done" or up.state == "have")) then return false, "not_looked_up" end
    if not self.reader_epubs then
        local ok, list = self.api:listReaderEpubs()
        if not ok then return false, list end
        self.reader_epubs = list
    end
    local found
    for _, doc in ipairs(self.reader_epubs) do
        if doc.parent_id == nil and plainTitle(doc.title) == plainTitle(b.title) then
            if found then return true, nil end
            found = doc
        end
    end
    if found then ids[b.md5] = found.id end
    return true, found
end

--- Readwise Books keeps a book's progress apart from the position in its uploaded file, and
-- the apps open the book at the latter: bring it to the position this device sent.
-- Trouble here is only logged; it's tried again at the next sync. With `recheck`, positions
-- set before are looked at too: an app that still had the old one may have put it back.
-- @return true if it was set
function Sync:syncFilePosition(b)
    -- the Readwise Reader plugin sends the positions of its own documents
    if b.kind ~= "epub" or b.from_reader then return end
    local position, handled = self:get("positions")[b.md5], self:get("file_positions")
    local before = handled[b.md5]
    if type(position) ~= "number" or position <= 0.01 then return end
    if position == before and not (self.recheck and (b.last_open or 0) > self.now - Sync.UPLOAD_DAYS * 86400) then
        return
    end
    local ok, doc = self:readerDoc(b)
    if not ok then
        if doc ~= "not_looked_up" then logger.warn("Readwise Books: looking up the file's position failed", doc) end
        return
    end
    local set
    if doc then
        local there = type(doc.reading_progress) == "number" and doc.reading_progress or 0
        -- further on than here, and not because we put it there: read in Reader, leave it
        local read_there = there > position + 0.02 and there < 0.99
            and not (before and math.abs(there - before) < 0.005)
        if not read_there and math.abs(there - position) >= 0.005 then
            local sent, err = self.api:setReaderProgress(doc.id, position)
            if not sent then
                logger.warn("Readwise Books: setting the file's position failed", err)
                return
            end
            set = true
        end
    end
    handled[b.md5] = position
    self.state:flush()
    return set
end

--- True if this device's position is the book's latest, going by the library book just
-- fetched (before anything is sent).
function Sync:isLatestHere(b, lb)
    if type(lb.progress) ~= "number" or lb.progress <= 0.01 then return true end
    local base = self:get("positions")[b.md5]
    return base ~= nil and math.abs(lb.progress - base) < Sync.turnGap(b.pages)
end

--- Send one linked book's sessions and shelf change.
-- @return stats, or nil and an error
function Sync:sendBook(b, lb)
    local stats, shelf_updates = { sessions = 0, books = 0, shelved = 0, given_up = {} }, {}
    local latest = self:isLatestHere(b, lb)
    local ok, err = self:syncLinked(b, lb, stats, shelf_updates, function() return true end)
    if not ok then return nil, err end
    ok, err = self:applyShelves(shelf_updates, stats)
    if not ok then return nil, err end
    if latest then self:syncFilePosition(b) end
    self.state:flush()
    return stats
end

--- You jumped from `percent` to another position (at Readwise's suggestion): reading before
-- that ends at `percent`, so the jump doesn't count as progress.
function Sync:addJump(md5, percent)
    local jumps, sent = self:get("jumps"), self:get("sent")[md5] or 0
    local keep = {}
    for _, j in ipairs(jumps[md5] or {}) do
        if j.time >= sent then table.insert(keep, j) end
    end
    table.insert(keep, { time = self.now, percent = percent })
    jumps[md5] = keep
    self.state:flush()
end

-- Highlights -------------------------------------------------------------------

Sync.HIGHLIGHT_BATCH = 100

local function trim(text)
    return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end
local function oneLine(text) return trim((tostring(text or ""):gsub("%s+", " "))) end

--- At most `max` bytes, without splitting a letter.
local function cut(text, max)
    if #text <= max then return text end
    while max > 0 and text:byte(max + 1) >= 0x80 and text:byte(max + 1) < 0xC0 do max = max - 1 end
    return text:sub(1, max)
end

--- KOReader's local "YYYY-MM-DD HH:MM:SS" as ISO time, or nil.
local function localToIso(datetime)
    local y, mo, d, h, mi, s = tostring(datetime):match("(%d+)-(%d+)-(%d+) (%d+):(%d+):(%d+)")
    if not y then return nil end
    return iso(os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) })
end

local function highlightKey(a) return tostring(a.datetime) .. "|" .. tostring(a.pos0) end

--- Highlights in `b` (with b.annotations, KOReader's list) that weren't sent yet, or whose note
-- changed since, where Readwise can take that. Only EPUBs, and not those from the Readwise
-- folder: the Readwise Reader plugin sends theirs.
function Sync:pendingHighlights(b)
    local link = self:get("links")[b.md5]
    if b.kind ~= "epub" or b.from_reader or (link and link.skip) then return {} end
    local sent, out = self:get("highlights")[b.md5] or {}, {}
    for _, a in ipairs(b.annotations or {}) do
        if a.drawer and trim(a.text) ~= "" then -- (the others are page bookmarks)
            local before = sent[highlightKey(a)]
            if before == nil or (type(before) == "string" and before ~= oneLine(a.note)) then
                table.insert(out, a)
            end
        end
    end
    return out
end

--- Send one book's new highlights: into its Reader document if it has one, else (or if the text
-- isn't found there) as separate highlights.
-- @param on_each optional function(number done) -> false to stop
-- @return number sent, and an error if some are left for later ("aborted" if stopped)
function Sync:sendBookHighlights(b, on_each)
    local pending = self:pendingHighlights(b)
    if #pending == 0 then return 0 end
    local up = self:get("uploads")[b.md5]
    if b.md5 == self.busy or (up and (up.state == "started" or up.state == "processing")) then
        return 0, "uploading" -- its document will be there soon
    end
    local all = self:get("highlights")
    all[b.md5] = all[b.md5] or {}
    local sent, count, separate = all[b.md5], 0, {}

    local doc
    -- KOReader's own export to Readwise can't use the document: adding to it as well would show
    -- the ones sent that way twice
    if not self.separate_highlights then
        local ok, found = self:readerDoc(b, true)
        if not ok then return 0, found end
        doc = found
    end
    local tried, err = 0, nil
    for _, a in ipairs(pending) do
        local before = sent[highlightKey(a)]
        if not doc then
            if before == nil then table.insert(separate, a) else sent[highlightKey(a)] = true end
        else
            -- one request each, so quiet syncs do only a few
            if self.highlight_limit and tried >= self.highlight_limit then err = "later" break end
            tried = tried + 1
            local note = oneLine(a.note)
            local ok, res, code = self.api:createReaderHighlight(doc.id, oneLine(a.text),
                (note ~= "" or before) and cut(note, 8191) or nil)
            if ok then
                sent[highlightKey(a)] = note
                count = count + 1
                self.state:flush()
            elseif code == 400 or code == 404 or code == 413 or code == 422 then
                if before then sent[highlightKey(a)] = true else table.insert(separate, a) end
            else
                err = res
                break
            end
            if on_each and on_each(count) == false then err = "aborted" break end
        end
    end

    -- the same details as KOReader's export sends, so Readwise recognizes those
    local function item(a)
        local note = trim(a.note)
        local authors = b.authors and b.authors ~= "" and cut(b.authors, 1024) or nil
        return { text = cut(trim(a.text), 8191), note = note ~= "" and cut(note, 8191) or nil,
            title = cut(b.title or b.file:match("[^/]+$"):gsub("%.[^.]*$", ""), 511), author = authors,
            source_type = "koreader", category = "books",
            location = type(a.pageno) == "number" and math.floor(a.pageno) or nil, location_type = "order",
            highlighted_at = localToIso(a.datetime) }
    end
    local function send(list)
        local items = {}
        for i, a in ipairs(list) do items[i] = item(a) end
        local ok, res, code = self.api:createHighlights(items)
        if ok then
            for _, a in ipairs(list) do sent[highlightKey(a)] = true end
            count = count + #list
        elseif code == 400 or code == 413 or code == 422 then
            if #list == 1 then
                logger.warn("Readwise Books: highlight refused, HTTP", code)
                sent[highlightKey(list[1])] = true -- it would be refused again
            else -- find the one it's about
                for _, a in ipairs(list) do
                    local one_err = send({ a })
                    if one_err then return one_err end
                end
            end
        else
            return res or "http_error"
        end
        self.state:flush()
    end
    if err ~= "aborted" then
        for i = 1, #separate, Sync.HIGHLIGHT_BATCH do
            local part = {}
            for j = i, math.min(i + Sync.HIGHLIGHT_BATCH - 1, #separate) do table.insert(part, separate[j]) end
            local send_err = send(part)
            if send_err then err = send_err break end
        end
    end
    self.state:flush()
    return count, err
end

--- Send the new highlights of all local_books. Trouble here doesn't stop the rest of the sync.
-- @return false if you stopped it
function Sync:sendHighlights(stats, progress)
    if not self.highlights then return true end
    for _, b in ipairs(self.local_books or {}) do
        local n = #self:pendingHighlights(b)
        if n > 0 then
            local function text(done) return string.format("Sending highlights: %d of %d\n%s", done, n, b.title or "") end
            if progress(text(0)) == false then return false end
            local sent, err = self:sendBookHighlights(b, function(done) return progress(text(done), "update") end)
            stats.highlights = stats.highlights + sent
            if err == "aborted" then return false end
            if err and err ~= "uploading" then
                stats.highlights_left = true
                if err ~= "later" then
                    logger.warn("Readwise Books: sending highlights failed", err)
                    break
                end
            end
        end
    end
    return true
end

-- Uploading EPUBs ------------------------------------------------------------

Sync.UPLOAD_DAYS = 30                    -- "reading": opened in the last 30 days
Sync.MAX_UPLOAD = 100 * 1024 * 1024
local UPLOAD_TRIES = 2
local LOST_TRIES = 5 -- transfers that broke off (Wi-Fi gone, device asleep) don't count as tries
local UPLOAD_WAITS = { 3, 4, 5, 8, 10, 15, 15 } -- seconds between looks at the processing
local HAS_FILE = { upload = true, purchase = true, bookwise = true }
local SHELVES = { interested = true, want_to_read = true, currently_reading = true, paused = true,
    finished = true, did_not_finish = true }

--- EPUBs you're reading that weren't uploaded yet: opened lately, read for at least one
-- session, not finished, on hold or left out of syncing. EPUBs from the Readwise folder
-- came from Readwise, so they're there already.
function Sync:uploadCandidates(books)
    local uploads, links, out = self:get("uploads"), self:get("links"), {}
    for _, b in ipairs(books or self:books()) do
        local up, link = uploads[b.md5], links[b.md5]
        local todo = not up or (up.state == "failed" and (up.tries or 0) < UPLOAD_TRIES)
        if todo and b.md5 ~= self.busy and b.kind == "epub" and not b.from_reader and not b.complete and not b.on_hold
                and not (link and link.skip)
                and (b.last_open or 0) > self.now - Sync.UPLOAD_DAYS * 86400
                and #Stats.group(Stats.rows(self.db, b.stats_id, 0)) > 0 then
            table.insert(out, b)
        end
    end
    return out
end

--- Upload one EPUB, up to where Readwise starts processing it.
-- @return "processing" | "have" | "locked" | "unreadable" | "too_large", or nil and an error
-- @param on_percent optional function(0-100) while the file is being sent
function Sync:uploadBook(b, by_id, on_percent)
    local uploads = self:get("uploads")
    local link = self:get("links")[b.md5]
    local lb = link and link.book_id and by_id[link.book_id]
    if lb then
        local ok, full = self.api:getBook(lb.id, true)
        if not ok then return nil, full end
        for _, e in ipairs(full and type(full.editions) == "table" and full.editions or {}) do
            if HAS_FILE[e.kind] then
                uploads[b.md5] = { state = "have", title = b.title, file = b.file }
                self.state:flush()
                return "have"
            end
        end
    end
    local checked = self.check_epub(b.file)
    if checked ~= "ok" then return checked end
    if not b.size or b.size < 1 then return "unreadable" end
    if b.size > Sync.MAX_UPLOAD then return "too_large" end

    local name = b.file:match("[^/]+$"):gsub("%.[^.]*$", "")
    if #name > 200 then name = "book" end -- (cutting it could split a letter; Readwise reads the title inside)
    local ok, res = self.api:createUpload(name .. ".epub", b.size)
    if not ok then return nil, res end
    local up = { state = "started", id = res.upload.id, title = b.title, file = b.file,
        tries = ((uploads[b.md5] or {}).tries or 0) + 1, lost = (uploads[b.md5] or {}).lost }
    -- the shelf it's on now, or Currently reading for a new one
    up.shelf = lb and SHELVES[lb.status] and lb.status
        or self.update_shelves ~= false and "currently_reading" or "want_to_read"
    uploads[b.md5] = up
    self.state:flush()
    local err
    ok, err = self.api:putFile(res.upload_url, res.upload_headers, b.file, b.size,
        on_percent and function(sent) on_percent(math.min(100, math.floor(sent / b.size * 100))) end)
    if ok then ok, err = self.api:completeUpload(up.id, up.shelf) end
    if not ok then
        -- a "started" upload is looked at again next time: its last step may have worked
        return nil, err
    end
    up.state = "processing"
    self.state:flush()
    return "processing"
end

--- Readwise made `new` from an uploaded file: link it, or if the book was linked to another
-- one before (say, added without a file), merge the two so it isn't there twice.
-- @return true, or nil and an error
function Sync:adoptUpload(b, new, by_id)
    local link = self:get("links")[b.md5]
    if link and link.skip then return true end
    local old = link and link.book_id and by_id[link.book_id]
    if old and old.status ~= "deleted" then
        if old.id == new.id then return true end
        local ok, full = self.api:getBook(new.id, true)
        if not ok then return nil, full end
        local editions = full and full.status ~= "deleted" and type(full.editions) == "table" and full.editions or {}
        -- only when it holds just this file; otherwise Readwise grouped it with something else
        if #editions == 1 and editions[1].kind == "upload" then
            local moved, err = self.api:moveEdition(editions[1].id, old.id)
            if not moved and err ~= "refused" then return nil, err end
        end
        return true
    end
    by_id[new.id] = new
    self:link(b.md5, new, "uploaded")
    if self.update_shelves ~= false and new.started_reading_at == nil then
        local first = Stats.rows(self.db, b.stats_id, 0)[1]
        if first then
            new.started_reading_at = iso(first.start_time)
            self.api:updateBooks({ { id = new.id, started_reading_at = new.started_reading_at } })
        end
    end
    return true
end

--- Look at uploads Readwise hadn't finished processing.
-- @return how many are still processing, or nil and an error
function Sync:checkUploads(books, by_id, stats)
    local uploads, ids, open = self:get("uploads"), {}, {}
    for _, b in ipairs(books) do
        local up = uploads[b.md5]
        if up and b.md5 ~= self.busy and (up.wait_until or 0) <= self.now and (up.state == "started" or up.state == "processing") then
            table.insert(ids, up.id)
            table.insert(open, b)
        end
    end
    if #ids == 0 then return 0 end
    local ok, found = self.api:getUploads(ids)
    if not ok then return nil, found end
    local waiting = 0
    for _, b in ipairs(open) do
        local up = uploads[b.md5]
        local u = found[up.id]
        local status = u and u.upload_status
        if status == "ready" and u.book then
            local done, err = self:adoptUpload(b, u.book, by_id)
            if not done then return nil, err end
            up.state = "done"
            self:get("file_positions")[b.md5] = nil -- there's a file now
            table.insert(stats.uploaded, b.title)
        elseif status == "processing" or status == "ready" then
            up.state = "processing"
            waiting = waiting + 1
        else
            local completed, err
            if status == "pending" then completed, err = self.api:completeUpload(up.id, up.shelf) end
            if completed then
                up.state = "processing"
                waiting = waiting + 1
            elseif not err or err == "refused" then
                -- failed, or the file never arrived
                up.state = "failed"
                if status == "pending" and (up.lost or 0) < LOST_TRIES then
                    up.lost, up.tries = (up.lost or 0) + 1, up.tries - 1
                end
                if up.tries >= UPLOAD_TRIES then table.insert(stats.upload_failed, b.title) end
            else
                return nil, err -- couldn't ask: look again next time
            end
        end
    end
    self.state:flush()
    return waiting
end

--- Upload the EPUBs you're reading and wait a little for Readwise to process them.
-- Trouble here doesn't stop the rest of the sync.
-- @return false if you stopped it
function Sync:uploadEpubs(books, by_id, stats, progress)
    local waiting, err = self:checkUploads(books, by_id, stats)
    if not waiting then logger.warn("Readwise Books: checking uploads failed", err) return true end
    if not self.upload then return true end
    local sent = 0
    for _, b in ipairs(self:uploadCandidates(books)) do
        local function text(percent)
            return string.format("Uploading: %d%% of %.1f MB\n%s", percent, (b.size or 0) / 1048576, b.title)
        end
        if progress(text(0)) == false then return false end
        local last_time, last_percent = os.time(), 0
        local result, up_err = self:uploadBook(b, by_id, function(percent)
            -- at most once a second, so drawing doesn't slow the upload down
            if percent > last_percent and (os.time() ~= last_time or percent == 100) then
                last_time, last_percent = os.time(), percent
                progress(text(percent), "busy")
            end
        end)
        if result == "processing" then
            sent = sent + 1
        elseif result == "locked" or result == "unreadable" or result == "too_large" then
            table.insert(stats[result], b.title)
        elseif not result then
            logger.warn("Readwise Books: upload failed", up_err)
            if up_err == "rate_limited" then stats.upload_limit = true break end
            table.insert(stats.upload_failed, b.title)
            if up_err == "network_error" then break end
        end
    end
    if sent == 0 then return true end
    local waited = 0
    local function waitText() return string.format("Readwise is processing the upload… %d s", waited) end
    if progress(waitText()) == false then return false end
    for _, seconds in ipairs(UPLOAD_WAITS) do
        -- in short steps, so the message keeps moving and a tap is noticed
        while seconds > 0 do
            local step = math.min(seconds, 2)
            self.sleep(step)
            seconds, waited = seconds - step, waited + step
            if progress(waitText(), "update") == false then return false end
        end
        waiting = self:checkUploads(books, by_id, stats)
        if waiting == 0 or not waiting then break end
    end
    return true
end

local function newStats()
    return { sessions = 0, books = 0, shelved = 0, highlights = 0, unmatched = {}, missing = {}, added = {}, add_failed = {},
        uploaded = {}, upload_failed = {}, processing = {}, locked = {}, unreadable = {}, too_large = {},
        placed = {}, refused = {}, given_up = {}, future = {} }
end

--- Only upload (or finish uploading) the EPUBs in local_books, sending no reading. Made for a
-- background process, with a state of its own (see absorbUpload).
-- @return stats as from run, or nil and an error
function Sync:runUploads()
    local books = self:books()
    local ok, library = self.api:listBooks()
    if not ok then return nil, library end
    local by_id = {}
    for _, lb in ipairs(library) do by_id[lb.id] = lb end
    local stats = newStats()
    self:autoMatch(books, library) -- a book that has a file there isn't uploaded again
    self:uploadEpubs(books, by_id, stats, function() return true end)
    self.state:flush()
    return stats
end

--- What a background upload of one book needs to know, for a state of its own.
function Sync:uploadState(md5)
    local out = {}
    for _, key in ipairs{ "links", "uploads" } do
        out[key] = { [md5] = self:get(key)[md5] }
    end
    return out
end

--- Take over what a background upload found out.
-- @param from its state
-- @param cut_off true if it isn't known to have ended (KOReader was closed meanwhile)
function Sync:absorbUpload(from, cut_off)
    for md5, up in pairs(from:readSetting("uploads") or {}) do
        if cut_off and up.state == "started" then up.wait_until = self.now + 600 end
        if up.state == "done" then self:get("file_positions")[md5] = nil end
        self:get("uploads")[md5] = up
    end
    local links = self:get("links")
    for md5, link in pairs(from:readSetting("links") or {}) do
        if not links[md5] then links[md5] = link end -- (you may have chosen one meanwhile)
    end
    self.state:flush()
end

--- Sync everything.
-- @param progress optional function(text, how) -> false to abort; `how` is nil for a new
--   message, "update" to change the one on screen, "busy" to do that in the middle of a
--   transfer (it can't be stopped or yield then)
-- @return stats { sessions, books, shelved, matched, unmatched = {books}, missing = {titles} } or nil, error
function Sync:run(progress)
    progress = progress or function() return true end
    local books = self:books()
    if progress("Reading your Readwise Books library…") == false then return nil, "aborted" end
    local ok, library = self.api:listBooks()
    if not ok then return nil, library end
    self.library = library -- (also for looking up finished books afterwards)
    local by_id = {}
    for _, lb in ipairs(library) do by_id[lb.id] = lb end

    local stats = newStats()
    stats.matched = self:autoMatch(books, library)
    self.state:flush()

    if self:uploadEpubs(books, by_id, stats, progress) == false then
        self.state:flush()
        return nil, "aborted"
    end

    local links, uploads = self:get("links"), self:get("uploads")
    for _, b in ipairs(books) do
        if uploads[b.md5] and uploads[b.md5].state == "processing" then table.insert(stats.processing, b.title) end
    end
    -- Readwise Reader EPUBs that aren't in Readwise Books yet are added to it, unless one there
    -- could be it: then you choose, with Match books
    local similar = {}
    for _, b in ipairs(books) do
        if b.from_reader and b.kind == "epub" and not links[b.md5] then
            local _lb, how = Match.find(b, library)
            similar[b.md5] = how == "unsure"
        end
        if b.from_reader and b.kind == "epub" and not links[b.md5] and not similar[b.md5]
                and #self:pending(b) > 0 then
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
    -- one request for all books: Readwise allows only 20 of these a minute
    local linked = {}
    for _, b in ipairs(books) do
        local link = links[b.md5]
        local lb = link and link.book_id and by_id[link.book_id]
        if lb and lb.status ~= "deleted" then table.insert(linked, { b, lb }) end
    end
    local fetched, fetch_err = self:fetchRecorded(linked)
    if not fetched then return nil, fetch_err end
    local shelf_updates = {}
    for _, b in ipairs(books) do
        local link = links[b.md5]
        local lb = link and link.book_id and by_id[link.book_id]
        if not link then
            -- Readwise Reader PDFs are synced only when they're in Readwise Books already
            local coming = b.md5 == self.busy or uploads[b.md5] and uploads[b.md5].state == "processing"
            if (not b.from_reader or similar[b.md5]) and not coming and #self:pending(b) > 0 then table.insert(stats.unmatched, b) end
        elseif link.skip then -- luacheck: ignore 542
            -- not synced
        elseif not lb then
            -- removed from Readwise Books: forget the link, it'll be matched again
            links[b.md5] = nil
            table.insert(stats.missing, b.title)
        elseif lb.status ~= "deleted" then
            local latest = self:isLatestHere(b, lb)
            local done, err = self:syncLinked(b, lb, stats, shelf_updates, progress)
            if not done then return nil, err end
            if latest and self:syncFilePosition(b) then table.insert(stats.placed, b.title) end
            if self:get("refused")[b.md5] then table.insert(stats.refused, b.title) end
            if self.future[b.md5] then table.insert(stats.future, b.title) end
        end
    end
    local up_ok, up_err = self:applyShelves(shelf_updates, stats, by_id)
    if not up_ok then return nil, up_err end
    if self:sendHighlights(stats, progress) == false then return nil, "aborted" end
    self.state:saveSetting("last_sync", self.now)
    self.state:flush()
    return stats
end

return Sync
