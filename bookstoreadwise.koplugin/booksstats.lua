--[[--
Reading sessions from KOReader's statistics database (statistics.sqlite3, written by the
Reading statistics plugin): one row per page view, with start_time, duration, page and the
book's page count at the time.

@module readwisebooks.stats
]]

local Stats = {}

Stats.GAP = 15 * 60          -- a break this long starts a new session
Stats.MIN_SECONDS = 60       -- shorter sessions are ignored (a quick look)
Stats.MAX_LENGTH = 24 * 3600 -- the API's limit for one session

local function round4(v) return math.floor(math.max(0, math.min(1, v)) * 10000 + 0.5) / 10000 end

--- Group page rows (sorted by start_time) into sessions.
-- Where a session ended is where the next one picks up (the last page viewed can be a peek at
-- the notes or the end); for the latest session it's `current_percent`, the book's position now.
-- @param rows { {page, start_time, duration, total_pages}, ... }
-- @param current_percent optional, 0..1
-- @return { {started_at, ended_at, read_seconds, percent_at_start, percent_at_end}, ... }
function Stats.group(rows, current_percent)
    local sessions, cur = {}, nil
    local function close()
        if cur and cur.read_seconds >= Stats.MIN_SECONDS then table.insert(sessions, cur) end
        cur = nil
    end
    local function pct(page, total)
        if not total or total <= 0 then return nil end
        return round4(page / total)
    end
    for _, r in ipairs(rows) do
        local stop = r.start_time + r.duration
        if cur and (r.start_time - cur.ended_at > Stats.GAP or stop - cur.started_at > Stats.MAX_LENGTH) then
            close()
        end
        if not cur then
            cur = { started_at = r.start_time, ended_at = stop, read_seconds = 0,
                percent_at_start = pct(math.max(r.page - 1, 0), r.total_pages) }
        end
        cur.ended_at = math.max(cur.ended_at, stop)
        cur.read_seconds = cur.read_seconds + r.duration
        cur.percent_at_end = pct(r.page, r.total_pages)
    end
    close()
    for i, s in ipairs(sessions) do
        local nxt = sessions[i + 1]
        if nxt and nxt.percent_at_start then
            s.percent_at_end = nxt.percent_at_start
        elseif not nxt and type(current_percent) == "number" then
            s.percent_at_end = round4(current_percent)
        end
        s.paused_seconds = math.max(0, (s.ended_at - s.started_at) - s.read_seconds)
        if s.percent_at_start and s.percent_at_end and s.percent_at_start > s.percent_at_end then
            s.percent_at_start = s.percent_at_end -- jumped back: count it as no progress
        end
    end
    return sessions
end

--- Open the statistics database read-only. Returns a db handle, or nil if there is none.
function Stats.open(path)
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(path, "mode") ~= "file" then return nil end
    local SQ3 = require("lua-ljsqlite3/init")
    local ok, db = pcall(SQ3.open, path, "ro")
    if not ok then return nil end
    return db
end

--- Books in the database by fingerprint: { [md5] = { {id, title, authors, pages, last_open}, ... } }
-- (rarely, two records share a fingerprint)
function Stats.books(db)
    local out = {}
    local stmt = db:prepare("SELECT id, title, authors, pages, md5, last_open FROM book")
    for row in stmt:rows() do
        local md5 = row[5]
        if md5 and md5 ~= "" then
            out[md5] = out[md5] or {}
            table.insert(out[md5], { id = tonumber(row[1]), title = row[2], authors = row[3],
                pages = tonumber(row[4]), md5 = md5, last_open = tonumber(row[6]) or 0 })
        end
    end
    stmt:close()
    return out
end

--- Page rows of one book that started after `since` (seconds), oldest first.
function Stats.rows(db, book_id, since)
    local stmt = db:prepare("SELECT page, start_time, duration, total_pages FROM page_stat_data"
        .. " WHERE id_book = ? AND start_time > ? ORDER BY start_time")
    stmt:bind(book_id, since or 0)
    local rows = {}
    for row in stmt:rows() do
        table.insert(rows, { page = tonumber(row[1]), start_time = tonumber(row[2]),
            duration = tonumber(row[3]), total_pages = tonumber(row[4]) })
    end
    stmt:close()
    return rows
end

return Stats
