-- Tests for readwisebooks.koplugin. Run from KOReader's folder with its luajit (for SQLite):
--   cd <KOReader>/koreader && ./luajit <repo>/tests/books_run.lua <repo>/readwisebooks.koplugin <tmpdir>
dofile("setupkoenv.lua")
local plugin, tmp = arg[1], arg[2]
package.path = plugin .. "/?.lua;" .. package.path
package.loaded["logger"] = { dbg = function() end, info = function() end, warn = function() end }

local Match = require("booksmatch")
local Stats = require("booksstats")
local Sync = require("bookssync")

local failed, passed = 0, 0
local function check(cond, name)
    if cond then passed = passed + 1; print("PASS " .. name) else failed = failed + 1; print("FAIL " .. name) end
end

-- 1. ISBNs
check(Match.isbn13("0-306-40615-2") == "9780306406157", "isbn: ISBN-10 converted to 13")
check(Match.isbn13("978-0-306-40615-7") == "9780306406157", "isbn: ISBN-13 with hyphens")
check(Match.isbn13("0-306-40615-3") == nil and Match.isbn13("9780306406158") == nil, "isbn: bad check digit rejected")
check(Match.isbn13("080442957X") == "9780804429573", "isbn: X check digit")
local found = Match.isbnsFrom("uuid:1234-5678\nisbn:9780306406157\nurn:isbn:0306406152\ncalibre:42")
check(#found == 1 and found[1] == "9780306406157", "isbn: found in identifiers, deduplicated")

-- 2. titles and authors
check(Match.normTitle("The Hobbit: There and Back Again") == "hobbit", "title: article and subtitle dropped")
check(Match.normTitle("Pride & Prejudice (Penguin Classics)") == "pride and prejudice", "title: & and edition")
check(Match.normTitle("Don’t Panic!") == "dont panic", "title: punctuation")
local sn = Match.surnames("J. R. R. Tolkien, Christopher Tolkien")
check(sn.tolkien and not sn["r."], "authors: surnames")
check(Match.surnames("Ursula K. Le Guin and Someone Else").guin and Match.surnames("Ursula K. Le Guin and Someone Else").else_ == nil,
    "authors: 'and' separates names")

-- 3. finding a book in the library
local library = {
    { id = 1, title = "The Hobbit", author = "J.R.R. Tolkien", status = "want_to_read", product = { isbn = "9780547928227" } },
    { id = 2, title = "Dune", author = "Frank Herbert", status = "currently_reading", product = { isbn = "9780441013593" } },
    { id = 3, title = "Dune", author = "Someone Else", status = "finished", product = {} },
    { id = 4, title = "Piranesi", author = "Susanna Clarke", status = "unsorted", product = { isbn = "9781635575637" } },
    { id = 5, title = "Old Book", author = "Gone Author", status = "deleted", product = {} },
    { id = 6, title = "Finished Book", author = "Ann Writer", status = "currently_reading", product = {} },
}
local lb, how = Match.find({ title = "Anything", isbns = { "9780441013593" } }, library)
check(lb and lb.id == 2 and how == "isbn", "match: by ISBN")
lb, how = Match.find({ title = "Dune (Dune Chronicles, Book 1)", authors = "Frank Herbert", isbns = {} }, library)
check(lb and lb.id == 2 and how == "title_author", "match: by title and author")
lb = Match.find({ title = "Dune", authors = "Brian Herbertson", isbns = {} }, library)
check(lb == nil, "match: same title, other author → none")
lb, how = Match.find({ title = "Piranesi", isbns = {} }, library)
check(lb and lb.id == 4 and how == "title", "match: title only when it's the one candidate")
lb = Match.find({ title = "Dune", isbns = {} }, library)
check(lb == nil, "match: title only, two candidates → none")
check(Match.find({ title = "Old Book", authors = "Gone Author", isbns = {} }, library) == nil, "match: deleted books ignored")

-- 4. sessions from page rows
local T0 = 1765000000
local function rows(spec) -- { {page, offset, duration, total} }
    local out = {}
    for _, r in ipairs(spec) do table.insert(out, { page = r[1], start_time = T0 + r[2], duration = r[3], total_pages = r[4] or 100 }) end
    return out
end
local s = Stats.group(rows{ {10, 0, 60}, {11, 70, 60}, {12, 140, 60}, -- session 1
    {13, 140 + 3600, 60}, {14, 200 + 3600, 50},                     -- session 2 after an hour
    {15, 7200 * 2, 20} })                                            -- too short alone
check(#s == 2, "sessions: split at breaks, short ones dropped (" .. #s .. ")")
check(s[1].started_at == T0 and s[1].ended_at == T0 + 200 and s[1].read_seconds == 180 and s[1].paused_seconds == 20,
    "sessions: times and pauses")
check(s[1].percent_at_start == 0.09 and s[1].percent_at_end == 0.12, "sessions: percent at start and end")
local back = Stats.group(rows{ {50, 0, 60}, {20, 60, 60} })
check(back[1].percent_at_start == 0.2 and back[1].percent_at_end == 0.2, "sessions: jumping back isn't negative progress")
local long = {}
for i = 0, 26 * 60 - 1 do table.insert(long, { i % 300 + 1, i * 60, 60, 300 }) end
local ls = Stats.group(rows(long))
check(#ls == 2 and ls[1].ended_at - ls[1].started_at <= Stats.MAX_LENGTH, "sessions: at most 24 hours each")

-- 5. statistics database
local SQ3 = require("lua-ljsqlite3/init")
local dbpath = tmp .. "/statistics.sqlite3"
os.remove(dbpath)
local w = SQ3.open(dbpath)
w:exec([[CREATE TABLE book (id integer PRIMARY KEY autoincrement, title text, authors text, notes integer,
    last_open integer, highlights integer, pages integer, series text, language text, md5 text,
    total_read_time integer, total_read_pages integer);
  CREATE TABLE page_stat_data (id_book integer, page integer NOT NULL DEFAULT 0, start_time integer NOT NULL DEFAULT 0,
    duration integer NOT NULL DEFAULT 0, total_pages integer NOT NULL DEFAULT 0, UNIQUE (id_book, page, start_time));
  INSERT INTO book (id, title, authors, pages, md5) VALUES (1, 'Dune', 'Frank Herbert', 100, 'md5dune'),
    (2, 'Piranesi', 'N/A', 200, 'md5pira'), (3, 'Unknown Book', 'Nobody', 50, 'md5unk'),
    (4, 'Not in history', 'X', 10, 'md5gone'), (5, 'Finished Book', 'Ann Writer', 10, 'md5fin');]])
local function addRows(id, spec)
    for _, r in ipairs(spec) do
        w:exec(string.format("INSERT INTO page_stat_data VALUES (%d, %d, %d, %d, %d)", id, r[1], T0 + r[2], r[3], r[4] or 100))
    end
end
addRows(1, { {1, 0, 60}, {2, 60, 60}, {3, 3600, 60}, {4, 3660, 60} }) -- 2 sessions
addRows(2, { {1, 0, 120, 200} })
addRows(3, { {1, 0, 120, 50} })
addRows(4, { {1, 0, 120, 10} })
addRows(5, { {9, 0, 60, 10}, {10, 60, 60, 10} })
w:close()
local db = Stats.open(dbpath)
check(db ~= nil and Stats.open(tmp .. "/none.sqlite3") == nil, "stats: database opened read-only, missing one is nil")
local sb = Stats.books(db)
check(sb.md5dune and sb.md5dune.id == 1 and sb.md5pira.title == "Piranesi", "stats: books by md5")
check(#Stats.rows(db, 1, 0) == 4 and #Stats.rows(db, 1, T0 + 100) == 2, "stats: rows after a time")

-- 6. sync
local function store()
    local data = {}
    return { data = data, flushes = 0,
        readSetting = function(self, k) return data[k] end,
        saveSetting = function(self, k, v) data[k] = v end,
        flush = function(self) self.flushes = self.flushes + 1 end }
end
local fake = { sessions = {}, updates = {}, created = {}, fail_session_at = nil, list_ok = true }
function fake:listBooks() if not self.list_ok then return false, "network_error" end return true, library end
function fake:createSessions(items)
    local res = {}
    for i, it in ipairs(items) do
        if self.fail_session_at and #self.sessions + 1 >= self.fail_session_at then
            table.insert(res, { status = "error", error = "invalid" })
        else
            table.insert(self.sessions, it)
            table.insert(res, { status = "created", session_id = #self.sessions })
        end
    end
    return true, res
end
function fake:updateBooks(items)
    local res = {}
    for _, it in ipairs(items) do table.insert(self.updates, it); table.insert(res, { id = it.id, status = "updated" }) end
    return true, res
end
function fake:createBooks(items)
    table.insert(self.created, items[1])
    table.insert(library, { id = 99, title = items[1].product.title or "By ISBN", status = "currently_reading", product = {} })
    return true, { { status = "created", book_id = 99, matched_by = "isbn" } }
end
local local_books = {
    { md5 = "md5dune", file = "/books/dune.epub", title = "Dune", authors = "Frank Herbert", isbns = {} },
    { md5 = "md5pira", file = "/books/piranesi.epub", title = "Piranesi", isbns = { "9781635575637" } },
    { md5 = "md5unk", file = "/books/unknown.epub", title = "Unknown Book", authors = "Nobody", isbns = {} },
    { md5 = "md5fin", file = "/books/fin.epub", title = "Finished Book", authors = "Ann Writer", isbns = {}, complete = true },
    { md5 = "md5nostats", file = "/books/new.epub", title = "Never read", isbns = {} },
}
local st = store()
local device = { type = "E-Reader", vendor = "Amazon", model = "KindlePaperWhite5" }
local sync = Sync:new{ api = fake, state = st, db = db, local_books = local_books, device = device, now = T0 + 9999 }
check(#sync:books() == 4, "sync: books with statistics only (" .. #sync:books() .. ")")
check(sync:countAll() == 5, "sync: counts earlier sessions (" .. sync:countAll() .. ")")
st:saveSetting("since", 0)
local stats = sync:run()
check(stats and stats.matched == 3 and stats.sessions == 4 and stats.books == 3,
    "sync: matched and sent (" .. tostring(stats and stats.matched) .. ", " .. tostring(stats and stats.sessions) .. ")")
check(#stats.unmatched == 1 and stats.unmatched[1].title == "Unknown Book", "sync: unmatched book reported")
local d1 = fake.sessions[1]
check(d1.book_id == 2 and d1.format == "ebook" and d1.started_at == Sync.iso(T0) and d1.percent_at_end == 0.02
    and d1.device.model == "KindlePaperWhite5", "sync: session fields")
local up = {}
for _, u in ipairs(fake.updates) do up[u.id] = u end
check(up[4] and up[4].status == "currently_reading" and up[4].started_reading_at == Sync.iso(T0),
    "sync: unsorted book moved to Currently reading")
check(up[2] == nil, "sync: currently reading book left alone")
check(up[6] and up[6].status == "finished" and up[6].finished_reading_at == Sync.iso(T0 + 120),
    "sync: finished book moved to Finished")
check(stats.shelved == 2, "sync: shelf changes counted")
fake.sessions, fake.updates = {}, {}
stats = sync:run()
check(stats.sessions == 0 and #fake.updates == 0, "sync: nothing sent twice, finished only once")
-- new reading
w = SQ3.open(dbpath)
addRows(1, { {5, 20000, 60}, {6, 20060, 60} })
w:close()
db:close(); db = Stats.open(dbpath)
sync = Sync:new{ api = fake, state = st, db = db, local_books = local_books, device = device, now = T0 + 30000 }
stats = sync:run()
check(stats.sessions == 1 and fake.sessions[1].started_at == Sync.iso(T0 + 20000), "sync: only new sessions")
-- skip and add
sync:skip("md5unk")
check(st.data.links.md5unk.skip == true, "sync: book skipped")
stats = sync:run()
check(#stats.unmatched == 0, "sync: skipped book not reported")
sync:unlink("md5unk")
local ok = sync:addToBooks(local_books[3])
check(ok and st.data.links.md5unk.book_id == 99 and fake.created[1].product.title == "Unknown Book"
    and fake.created[1].product.author == "Nobody", "sync: added to Books by title and author")
fake.sessions = {}
stats = sync:run()
check(stats.sessions == 1 and fake.sessions[1].book_id == 99, "sync: added book's sessions sent")
-- link to a book that was removed from Readwise Books
st.data.links.md5unk = { book_id = 12345, title = "gone" }
stats = sync:run()
check(#stats.missing == 1 and st.data.links.md5unk == nil, "sync: link to a removed book forgotten")
-- a session rejected: the ones before it are kept, it and later ones retried
w = SQ3.open(dbpath)
addRows(2, { {10, 40000, 120, 200}, {20, 50000, 120, 200} })
w:close()
db:close(); db = Stats.open(dbpath)
sync = Sync:new{ api = fake, state = st, db = db, local_books = local_books, device = device, now = T0 + 60000 }
fake.sessions = {}
fake.fail_session_at = 2
stats = sync:run()
check(stats.sessions == 1 and st.data.sent.md5pira == T0 + 40120, "sync: stops at a rejected session")
fake.fail_session_at = nil
fake.sessions = {}
stats = sync:run()
check(stats.sessions == 1 and fake.sessions[1].started_at == Sync.iso(T0 + 50000), "sync: rejected one retried")
fake.list_ok = false
local res, err = sync:run()
check(res == nil and err == "network_error", "sync: network error reported")
fake.list_ok = true
-- "from now on": earlier sessions not sent
local st2 = store()
st2:saveSetting("since", T0 + 100000)
fake.sessions = {}
sync = Sync:new{ api = fake, state = st2, db = db, local_books = local_books, device = device, now = T0 + 100000 }
stats = sync:run()
check(stats.sessions == 0 and #fake.sessions == 0, "sync: 'from now on' skips earlier sessions")
db:close()

print(failed == 0 and "ALL PASSED" or (failed .. " FAILED"))
os.exit(failed == 0 and 0 or 1)
