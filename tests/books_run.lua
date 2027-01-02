-- Tests for bookstoreadwise.koplugin. Run from KOReader's folder with its luajit (for SQLite):
--   cd <KOReader>/koreader && ./luajit <repo>/tests/books_run.lua <repo>/bookstoreadwise.koplugin <tmpdir>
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

-- volumes that differ only in the subtitle
do
    local function lib(...) local out = {} for i, t in ipairs({ ... }) do out[i] = { id = i, title = t, author = "Ann Writer", status = "finished", product = {} } end return out end
    local function find(title, ...) local l, h = Match.find({ title = title, authors = "Ann Writer" }, lib(...)) return l and l.id, h end
    check(find("Saga: Volume Two", "Saga: Volume One", "Saga: Volume Two") == 2, "volumes: the right one of two")
    local id, h = find("Saga: Volume Three", "Saga: Volume One", "Saga: Volume Two")
    check(id == nil and h == nil, "volumes: another volume isn't a match")
    check(find("Saga (Book 3)", "Saga: Volume One", "Saga #1: x", "Saga: Vol. III") == 3, "volumes: numbers in words, digits or Roman")
    check(select(2, find("Saga: Volume Three", "Saga")) == "unsure", "volumes: maybe the whole series, you choose")
    check(find("Saga", "Saga (The Saga Series, Book 1)") == 1, "volumes: series name in brackets still matches")
    check(select(2, find("Saga", "Saga (Saga, #1)", "Saga (Saga, #2)")) == "unsure", "volumes: two it could be, you choose")
    check(find("Sapiens: A Brief History", "Sapiens: A Brief History of Humankind") == 1, "subtitle: a shorter form matches")
    check(find("Sapiens", "Sapiens: A Brief History of Humankind") == 1, "subtitle: none on one side matches")
    check(select(2, find("Collected: Poems", "Collected: Letters")) == "unsure", "subtitle: different ones, you choose")
end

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
-- a peek at the end before stopping: the session ends where the next one picks up
local peek = Stats.group(rows({ {17, 0, 120, 216}, {16, 186, 120, 210}, {242, 368, 32, 244}, {21, 52552, 120, 244} }), 0.0861)
check(#peek == 2 and peek[1].percent_at_start == 0.0741 and peek[1].percent_at_end == 0.082,
    "sessions: a peek at the end isn't progress (" .. tostring(peek[1] and peek[1].percent_at_end) .. ")")
check(peek[2].percent_at_end == 0.0861, "sessions: the latest ends at the book's current position")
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
check(sb.md5dune and sb.md5dune[1].id == 1 and sb.md5pira[1].title == "Piranesi", "stats: books by md5")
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
function fake:listSessions() return true, {} end
function fake:updateBooks(items)
    local res = {}
    for _, it in ipairs(items) do table.insert(self.updates, it); table.insert(res, { id = it.id, status = "updated" }) end
    return true, res
end
function fake:createBooks(items)
    table.insert(self.created, items[1])
    if self.existing_id then
        return true, { { status = "existing", book_id = self.existing_id, matched_by = "isbn" } }
    end
    self.next_id = (self.next_id or 98) + 1
    local id = self.next_id
    table.insert(library, { id = id, title = items[1].product.title or "By ISBN", status = "currently_reading", product = {} })
    return true, { { status = "created", book_id = id, matched_by = "isbn" } }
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
check(library[6].status == "finished" and sync.library == library, "sync: the new shelf is noted, for the finished books")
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
-- a session refused: the rest goes on, and Sync now tries it again
w = SQ3.open(dbpath)
addRows(2, { {10, 40000, 120, 200}, {20, 50000, 120, 200} })
w:close()
db:close(); db = Stats.open(dbpath)
sync = Sync:new{ api = fake, state = st, db = db, local_books = local_books, device = device, now = T0 + 60000 }
fake.sessions = {}
fake.fail_session_at = 2
stats = sync:run()
check(stats.sessions == 1 and #st.data.refused.md5pira == 1 and stats.refused[1] == "Piranesi",
    "refused: kept apart and reported")
fake.fail_session_at = nil
fake.sessions = {}
stats = sync:run()
check(stats.sessions == 0 and #stats.refused == 1, "refused: quiet syncs leave it")
sync.recheck = true
stats = sync:run()
check(stats.sessions == 1 and fake.sessions[1].started_at == Sync.iso(T0 + 50000) and #stats.refused == 0
    and st.data.refused.md5pira == nil, "refused: sent again at Sync now")
sync.recheck = nil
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

-- 7. Readwise Reader files: EPUBs are added to Readwise Books, PDFs synced only if already there
table.insert(library, { id = 7, title = "Known Paper", author = "Dr Known", status = "want_to_read", product = {} })
table.insert(library, { id = 8, title = "Shelved Elsewhere", author = "Ed Itor", status = "finished",
    started_reading_at = "2025-01-01T00:00:00Z", product = { isbn = "9780306406157" } })
w = SQ3.open(dbpath)
w:exec([[INSERT INTO book (id, title, authors, pages, md5) VALUES (6, 'Reader Epub', 'Ann Author', 100, 'md5rwepub'),
    (7, 'Some Paper', 'Prof X', 10, 'md5rwpdf'), (8, 'Known Paper', 'Dr Known', 10, 'md5rwpdf2'),
    (9, 'Catalog Twin', 'Ed Itor', 10, 'md5twin');]])
addRows(6, { {1, 200000, 120}, {2, 200120, 120} })
addRows(7, { {1, 200000, 120, 10} })
addRows(8, { {1, 200000, 120, 10} })
addRows(9, { {1, 200000, 120, 10} })
w:close()
db:close(); db = Stats.open(dbpath)
local reader_books = {
    { md5 = "md5rwepub", file = "/Readwise/epub.epub", title = "Reader Epub", authors = "Ann Author", isbns = {},
        from_reader = true, kind = "epub" },
    { md5 = "md5rwpdf", file = "/Readwise/paper.pdf", title = "Some Paper", authors = "Prof X", isbns = {},
        from_reader = true, kind = "pdf" },
    { md5 = "md5rwpdf2", file = "/Readwise/known.pdf", title = "Known Paper", authors = "Dr Known", isbns = {},
        from_reader = true, kind = "pdf" },
}
local st3 = store()
st3:saveSetting("since", 0)
fake.sessions, fake.updates, fake.created = {}, {}, {}
sync = Sync:new{ api = fake, state = st3, db = db, local_books = reader_books, device = device, now = T0 + 300000 }
stats = sync:run()
local sent_for = {}
for _, it in ipairs(fake.sessions) do sent_for[it.book_id] = (sent_for[it.book_id] or 0) + 1 end
local epub_link = st3.data.links.md5rwepub
check(#stats.added == 1 and stats.added[1] == "Reader Epub" and epub_link and epub_link.how == "added",
    "reader: EPUB added to Readwise Books")
check(fake.created[1].status == "currently_reading" and fake.created[1].started_reading_at == Sync.iso(T0 + 200000)
    and fake.created[1].product.title == "Reader Epub", "reader: added as Currently reading, started when first read")
check(sent_for[epub_link.book_id] == 1, "reader: EPUB's session sent")
check(st3.data.links.md5rwpdf == nil and #fake.created == 1, "reader: PDF not in Books isn't added")
check(#stats.unmatched == 0, "reader: unmatched PDF not reported")
check(st3.data.links.md5rwpdf2 and st3.data.links.md5rwpdf2.book_id == 7 and sent_for[7] == 1,
    "reader: PDF already in Books is matched and synced")
fake.sessions, fake.created = {}, {}
stats = sync:run()
check(#fake.created == 0 and #stats.added == 0 and #fake.sessions == 0, "reader: added only once")
-- adding a book Readwise already has under another title: its shelf and dates are put back
fake.existing_id, fake.updates = 8, {}
local twin = { md5 = "md5twin", stats_id = 9, title = "Catalog Twin", authors = "Ed Itor", isbns = { "9780306406157" } }
local lb2 = sync:addToBooks(twin)
check(lb2 and lb2.id == 8 and st3.data.links.md5twin.book_id == 8, "reader: existing book linked")
check(#fake.updates == 1 and fake.updates[1].id == 8 and fake.updates[1].status == "finished"
    and fake.updates[1].started_reading_at == "2025-01-01T00:00:00Z", "reader: existing book's shelf and date restored")
fake.existing_id = nil
-- two statistics records with one fingerprint: the one with the book's title is used
w = SQ3.open(dbpath)
w:exec([[INSERT INTO book (id, title, authors, pages, md5, last_open) VALUES
    (10, 'Shared Book', 'A', 10, 'md5shared', 100), (11, 'Some Article', 'N/A', 10, 'md5shared', 200);]])
w:close()
db:close(); db = Stats.open(dbpath)
sync = Sync:new{ api = fake, state = store(), db = db, device = device,
    local_books = { { md5 = "md5shared", file = "/b/shared.epub", title = "Shared Book", isbns = {} } } }
local shared = sync:books()
check(#shared == 1 and shared[1].stats_id == 10, "stats: shared fingerprint resolved by title")
db:close()

-- 8. position from Readwise Books, sending one book, jumps, lost answers
dbpath = tmp .. "/position.sqlite3"
os.remove(dbpath)
w = SQ3.open(dbpath)
w:exec([[CREATE TABLE book (id integer PRIMARY KEY, title text, authors text, pages integer, md5 text, last_open integer);
  CREATE TABLE page_stat_data (id_book integer, page integer, start_time integer, duration integer, total_pages integer);
  INSERT INTO book VALUES (1, 'Dune', 'Frank Herbert', 100, 'pos', 1);]])
addRows(1, { {29, 0, 60}, {30, 60, 60} })
db = Stats.open(dbpath)
local pst = store()
local pbook = { md5 = "pos", file = "/b/dune.epub", title = "Dune", isbns = {}, percent = 0.3 }
sync = Sync:new{ api = fake, state = pst, db = db, device = device, local_books = { pbook } }
local pb = sync:books()[1]
local plb = { id = 2, title = "Dune", status = "want_to_read", progress = 0.7 }
check(sync:newerPosition(pb, plb, 0.3) == nil, "position: first check with unsent reading doesn't ask")
fake.sessions, fake.updates = {}, {}
local ps = sync:sendBook(pb, plb)
check(ps and ps.sessions == 1 and ps.shelved == 1 and #fake.sessions == 1, "position: one book sent, with its shelf")
check(fake.updates[1].status == "currently_reading" and fake.updates[1].started_reading_at == Sync.iso(T0), "position: start date set")
check(pst.data.positions.pos == 0.3, "position: what we sent is known")
plb.progress = 0.3
check(not sync:movedElsewhere(pb, plb) and sync:newerPosition(pb, plb, 0.3) == nil, "position: our own reading isn't news")
plb.progress = 0.8
check(sync:movedElsewhere(pb, plb), "position: moved elsewhere noticed before sleep")
check(sync:movedElsewhere(pb, plb), "position: noticing doesn't mark it as known")
check(sync:newerPosition(pb, plb, 0.3) == 0.8, "position: read on elsewhere, asks")
check(sync:newerPosition(pb, plb, 0.3) == nil, "position: asks once")
plb.progress = 1
check(sync:newerPosition(pb, plb, 0.3) == nil, "position: finished elsewhere, doesn't ask")
plb.progress = nil
check(sync:newerPosition(pb, plb, 0.3) == nil, "position: book without a position")
-- the page open at sleep started the second the last session ended
addRows(1, { {31, 120, 90} })
pb.percent = 0.31
local pp = sync:pending(pb)
check(#pp == 1 and pp[1].started_at == T0 + 120 and pp[1].read_seconds == 90, "sleep: the page after the last session sent isn't lost")
-- jump from 32% to 80%
addRows(1, { {32, 210, 60}, {80, 280, 60}, {81, 340, 60} })
pb.percent = 0.81
sync.now = T0 + 275
sync:addJump("pos", 0.32)
pp = sync:pending(pb)
check(#pp == 2 and pp[1].percent_at_end == 0.32 and pp[2].percent_at_start == 0.79 and pp[2].percent_at_end == 0.81,
    "jump: not counted as reading progress")
-- the answer to a send is lost, but Readwise recorded the first of the two
local real = fake.createSessions
fake.sessions = {}
fake.createSessions = function(self, items) table.insert(self.sessions, items[1]) return false, "network_error" end
check(sync:sendBook(pb, plb) == nil and #pst.data.unsure.pos == 2, "lost answer: remembered")
fake.createSessions = real
fake.listSessions = function() return false, "network_error" end
check(sync:sendBook(pb, plb) == nil and #fake.sessions == 1, "lost answer: nothing sent until it can be checked")
fake.listSessions = function(self) return true, self.sessions end
ps = sync:sendBook(pb, plb)
check(ps and ps.sessions == 1 and #fake.sessions == 2 and fake.sessions[1].started_at ~= fake.sessions[2].started_at,
    "lost answer: recorded session isn't sent twice")
check(pst.data.unsure.pos == nil and #sync:pending(pb) == 0, "lost answer: settled")
w:close(); db:close()

do -- the text at the top of the other device's page is on the page gone to, or barely before it
    local exact, skipped, early = true, 0, 0
    for _, other in ipairs({ 1571, 1200 }) do
        for page = 2, other do
            local sent = math.floor(page / other * 10000 + 0.5) / 10000
            exact = exact and Sync.landingPage(sent, other) == page
            local start = (page - 1) / other * 1336 -- in pages here
            local landed = Sync.landingPage(sent, 1336)
            skipped = math.max(skipped, landed - 1 - start)
            early = math.max(early, start - landed)
        end
    end
    check(exact, "landing: with the same page sizes, exactly that page")
    check(skipped < 0.3 and early < 0.3, "landing: with other page sizes, the text being read ("
        .. string.format("%.2f, %.2f", skipped, early) .. ")")
    check(Sync.landingPage(0.3049, 1336) == 407 and Sync.landingPage(0, 10) == 1 and Sync.landingPage(1, 10) == 10, "landing: examples")
end

-- a chapter read on another device, while this one has an old page open
do
    dbpath = tmp .. "/longbook.sqlite3"
    os.remove(dbpath)
    w = SQ3.open(dbpath)
    w:exec([[CREATE TABLE book (id integer PRIMARY KEY, title text, authors text, pages integer, md5 text, last_open integer);
      CREATE TABLE page_stat_data (id_book integer, page integer, start_time integer, duration integer, total_pages integer);
      INSERT INTO book VALUES (1, 'Long Book', 'Ann Writer', 1336, 'long', 1);]])
    addRows(1, { {385, 0, 120, 1336} })
    db = Stats.open(dbpath)
    local lst = store()
    lst:saveSetting("since", 0)
    lst:saveSetting("positions", { long = 0.2882 })
    local file = { md5 = "long", file = "/b/long.epub", title = "Long Book", isbns = {}, percent = 0.28817 }
    local lsync = Sync:new{ api = fake, state = lst, db = db, device = device, local_books = { file }, now = T0 + 500 }
    local list = fake.listSessions
    fake.listSessions = function() return true, {} end
    local function send(lb)
        fake.sessions = {}
        lsync.recorded = {}
        local res = lsync:sendBook(lsync:books()[1], lb)
        return res and #fake.sessions
    end
    local book = lsync:books()[1]
    local long = { id = 2, title = "Long Book", status = "currently_reading", progress = 0.3011 }
    check(book.pages == 1336 and lsync:movedElsewhere(book, long), "long book: a chapter read elsewhere is noticed")
    check(send(long) == 0 and lst.data.positions.long == 0.2882 and lst.data.sent.long == nil,
        "long book: an old page left open waits, and isn't lost")
    check(lsync:newerPosition(book, long, 0.28817) == 0.3011, "long book: asks about it")
    do
        local d = store()
        local near = Sync:new{ api = fake, state = d, db = db, device = device, local_books = { file }, now = T0 + 500 }
        local there = { id = 2, progress = 0.3049 }
        near:get("positions").long = 0.3031
        check(near:movedElsewhere(book, there) and near:newerPosition(book, there, 0.303144) == 0.3049,
            "long book: 2.3 pages between two Kindles is asked about")
        near:get("positions").long = 0.3031
        check(near:newerPosition(book, { id = 2, progress = 0.3033 }, 0.303144) == nil, "long book: less than a page isn't")
    end
    -- "Go", then sleep before a page was read there
    lsync:addJump("long", 0.28817)
    file.percent = 0.3009
    check(send(long) == 0, "long book: after going there, the old page still waits")
    addRows(1, { {403, 600, 90, 1336} })
    lsync.now, file.percent = T0 + 700, 0.3016
    check(send(long) == 2 and fake.sessions[1].percent_at_end == 0.2882 and fake.sessions[2].percent_at_end == 0.3016
        and lst.data.positions.long == 0.3016, "long book: it's sent with the next reading, new place last")
    -- "Stay here": the position there is known, so reading here counts
    long.progress = 0.35
    check(lsync:newerPosition(book, long, 0.3016) == 0.35, "long book: asks about the next one")
    addRows(1, { {404, 5000, 90, 1336} })
    lsync.now, file.percent = T0 + 5100, 0.3024
    check(send(long) == 1, "long book: after staying, reading here is sent")
    -- "Stay here" in the Reader plugin's question
    long.progress = 0.38
    lst.data.stay.long = 0.38
    check(lsync:newerPosition(book, long, 0.3024) == nil and lst.data.positions.long == 0.38 and lst.data.stay.long == nil,
        "long book: not asked twice about a place you turned down")
    -- real reading, further back
    long.progress = 0.4
    addRows(1, { {405, 9000, 60, 1336}, {406, 9060, 60, 1336}, {407, 9120, 60, 1336}, {408, 9180, 60, 1336}, {409, 9240, 60, 1336} })
    lsync.now, file.percent = T0 + 9400, 409 / 1336
    check(send(long) == 1, "long book: several pages read here don't wait")
    long.progress = nil
    check(not lsync:mustWait(book, long, lsync:pending(book)), "long book: no position in Readwise, nothing to protect")
    fake.listSessions = list
    w:close(); db:close()
end

-- other devices, refused sessions and wrong clocks
do
    check(Sync.fromIso("2024-02-29T12:34:56Z") == 1709210096 and Sync.fromIso(Sync.iso(T0) .. "") == T0
        and Sync.fromIso("2025-12-31T23:59:59.123456+00:00") == 1767225599 and Sync.fromIso(nil) == nil, "time: read from Readwise")
    dbpath = tmp .. "/safety.sqlite3"
    os.remove(dbpath)
    w = SQ3.open(dbpath)
    w:exec([[CREATE TABLE book (id integer PRIMARY KEY, title text, authors text, pages integer, md5 text, last_open integer);
      CREATE TABLE page_stat_data (id_book integer, page integer, start_time integer, duration integer, total_pages integer);
      INSERT INTO book VALUES (1, 'Dune', 'Frank Herbert', 100, 'safe', 1), (2, 'Piranesi', 'Susanna Clarke', 100, 'safe2', 1);]])
    addRows(1, { {1, 0, 60}, {2, 60, 60}, {10, 7200, 90}, {20, 14400, 90} })
    addRows(2, { {1, 0, 90} })
    db = Stats.open(dbpath)
    local srv
    local api = {}
    local function server() srv = { got = {}, lists = 0, posts = 0 } end
    function api:listBooks() return true, { { id = 2, title = "Dune", author = "Frank Herbert", status = "currently_reading" },
        { id = 4, title = "Piranesi", author = "Susanna Clarke", status = "currently_reading" } } end
    function api:listSessions(ids, after)
        srv.lists, srv.ids, srv.after = srv.lists + 1, ids, after
        if srv.list_fails then return false, "network_error" end
        return true, srv.got
    end
    function api:updateBooks(items) return true, items end
    function api:createSessions(items)
        srv.posts = srv.posts + 1
        local out = {}
        for i, it in ipairs(items) do
            if it.started_at == srv.bad and srv.whole then return false, "http_error", {}, 400 end
            if it.started_at == srv.bad then out[i] = { status = "error", error = "invalid" }
            else table.insert(srv.got, it) out[i] = { status = "created" } end
        end
        return true, out
    end
    local list = { { md5 = "safe", file = "/b/dune.epub", title = "Dune", authors = "Frank Herbert", isbns = {}, percent = 0.2 },
        { md5 = "safe2", file = "/b/pira.epub", title = "Piranesi", authors = "Susanna Clarke", isbns = {}, percent = 0.01 } }
    local function run(state, now, recheck)
        return Sync:new{ api = api, state = state, db = db, local_books = list, now = now or T0 + 99999, recheck = recheck }:run()
    end
    local function fresh() local d = store() d:saveSetting("since", 0) return d end

    server()
    local one, two = fresh(), fresh()
    check(run(one).sessions == 4 and srv.lists == 1 and #srv.ids == 2, "devices: one lookup for all books")
    check(run(two).sessions == 0 and #srv.got == 4, "devices: shared statistics aren't sent twice")
    check(two.data.sent.safe == T0 + 14490, "devices: what another one sent is remembered")
    local lists = srv.lists
    run(two)
    check(srv.lists == lists, "devices: no lookup when there's nothing new")
    -- the other device sent the reading up to the middle of a session
    server()
    srv.got = { { book_id = 2, started_at = Sync.iso(T0), ended_at = Sync.iso(T0 + 60), origin = "api" } }
    run(fresh())
    check(#srv.got == 5 and srv.got[2].started_at == Sync.iso(T0 + 60) and srv.got[2].ended_at == Sync.iso(T0 + 120),
        "devices: only the rest is sent")
    server()
    srv.got = { { book_id = 2, started_at = Sync.iso(T0), ended_at = Sync.iso(T0 + 9000), origin = "kindle" },
        { book_id = 2, started_at = Sync.iso(T0), origin = "bookwise" } }
    check(run(fresh()).sessions == 4, "devices: Readwise's own sessions don't hold back reading")
    server()
    srv.list_fails = true
    check(run(fresh()) == nil and srv.posts == 0, "devices: nothing sent if it can't be checked")

    for _, whole in ipairs({ false, true }) do
        local name = whole and "refused (whole request): " or "refused: "
        server()
        srv.bad, srv.whole = Sync.iso(T0 + 7200), whole
        local rst = fresh()
        local rs = run(rst)
        check(rs and rs.sessions == 3 and rs.refused[1] == "Dune" and rst.data.sent.safe == T0 + 14490, name .. "the others are sent")
        local got = #srv.got
        for _ = 1, Sync.REFUSED_TRIES do rs = run(rst, nil, true) end
        check(rs.sessions == 0 and #srv.got == got and rs.given_up[1] == "Dune" and #rs.refused == 0 and rst.data.refused.safe == nil,
            name .. "given up after a few tries, and said so")
    end

    server()
    addRows(1, { {30, 400 * 86400, 90} })
    local fst = fresh()
    local fs = run(fst)
    check(fs.sessions == 4 and fs.future[1] == "Dune" and #fs.future == 1 and fst.data.sent.safe == T0 + 14490, "clock: reading from the future waits")
    addRows(1, { {21, 50000, 90} })
    check(run(fst).sessions == 1, "clock: reading after it is sent")
    fst.data.sent.safe = T0 + 400 * 86400 + 90 -- as an older version left it
    addRows(1, { {22, 60000, 90} })
    check(run(fst).sessions == 1 and #srv.got == 6 and fst.data.sent.safe == T0 + 60090, "clock: recovers when one was sent before")
    server()
    check(run(fresh(), 86400).sessions == 0 and srv.posts == 0, "clock: nothing sent while it's reset to 1970")
    w:close(); db:close()
end

-- which page a Readwise position is on
do
    local all, rounded = true, true
    for _, n in ipairs({ 1, 2, 3, 14, 100, 333, 1500 }) do
        for page = 1, n do
            if Sync.pageFor(page / n, n) ~= page then all = false end
            if Sync.pageFor(math.floor(page / n * 10000 + 0.5) / 10000, n) ~= page then rounded = false end
        end
    end
    check(all, "page: a page's own position leads back to it")
    check(rounded, "page: also when rounded to 4 decimals")
    check(Sync.pageFor(0.19615940836372, 14) == 3, "page: inside page 3 of 14, not page 2")
    check(Sync.pageFor(0.5, 11) == 6, "page: middle of 11 pages")
    check(Sync.pageFor(0, 14) == 1 and Sync.pageFor(1, 14) == 14 and Sync.pageFor(1.2, 14) == 14, "page: stays in range")
end

-- 9. uploading EPUBs
do
    local Epub = require("booksepub")
    local font = '<encryption><enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/></enc:EncryptedData></encryption>'
    local adept = font .. '<EncryptedData><EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"></EncryptionMethod></EncryptedData>'
    check(not Epub.isLocked(nil) and not Epub.isLocked(font) and not Epub.isLocked("<encryption></encryption>"), "epub: scrambled fonts aren't DRM")
    check(Epub.isLocked(adept) and Epub.isLocked("<EncryptedData></EncryptedData>"), "epub: encrypted text is DRM")
    local Writer = require("ffi/archiver").Writer
    local function make(name, files)
        local z = Writer:new{}
        z:open(tmp .. "/" .. name, "epub")
        for path, text in pairs(files) do z:addFileFromMemory(path, text) end
        z:close()
        return tmp .. "/" .. name
    end
    check(Epub.check(make("plain.epub", { ["META-INF/container.xml"] = "<c/>", ["a.html"] = "x" })) == "ok", "epub: plain file")
    check(Epub.check(make("font.epub", { ["META-INF/container.xml"] = "<c/>", ["META-INF/encryption.xml"] = font })) == "ok", "epub: file with scrambled fonts")
    check(Epub.check(make("drm.epub", { ["META-INF/container.xml"] = "<c/>", ["META-INF/encryption.xml"] = adept })) == "locked", "epub: file with DRM")
    check(Epub.check(make("zip.epub", { ["a.txt"] = "x" })) == "unreadable", "epub: not an EPUB")
    local g = io.open(tmp .. "/junk.epub", "w") g:write("junk") g:close()
    check(Epub.check(tmp .. "/junk.epub") == "unreadable" and Epub.check(tmp .. "/nofile.epub") == "unreadable", "epub: damaged or missing file")

    dbpath = tmp .. "/uploads.sqlite3"
    os.remove(dbpath)
    w = SQ3.open(dbpath)
    w:exec([[CREATE TABLE book (id integer PRIMARY KEY, title text, authors text, pages integer, md5 text, last_open integer);
      CREATE TABLE page_stat_data (id_book integer, page integer, start_time integer, duration integer, total_pages integer);]])
    local names = { "new", "tracked", "hasfile", "drm", "finished", "hold", "old", "peek", "pdf", "fromreader", "skipped", "big" }
    local books = {}
    for i, n in ipairs(names) do
        w:exec(string.format("INSERT INTO book VALUES (%d, 'Up %s', 'Au Thor', 100, '%s', %d)", i, n, n, n == "old" and T0 - 40 * 86400 or T0))
        addRows(i, { { 5, 0, n == "peek" and 20 or 90 } })
        books[i] = { md5 = n, file = "/b/" .. n .. ".EPUB", title = "Up " .. n, authors = "Au Thor", isbns = {}, percent = 0.05,
            kind = n == "pdf" and "pdf" or "epub", complete = n == "finished", on_hold = n == "hold" or nil,
            from_reader = n == "fromreader" or nil, size = n == "big" and Sync.MAX_UPLOAD + 1 or 1000 }
    end
    db = Stats.open(dbpath)
    local lib, srv
    local api = {}
    local function reset()
        lib = { { id = 21, title = "Up tracked", author = "Au Thor", status = "want_to_read", editions = { { id = 1, kind = "goodreads" } } },
            { id = 22, title = "Up hasfile", author = "Au Thor", status = "currently_reading", editions = { { id = 2, kind = "upload" } } } }
        srv = { creates = {}, puts = {}, completes = {}, moves = {}, sessions = {}, updates = {}, ups = {}, looks = 0, ready_after = 2 }
    end
    function api:listBooks() local out = {} for i, x in ipairs(lib) do out[i] = x end return true, out end
    function api:getBook(id) for _, x in ipairs(lib) do if x.id == id then return true, x end end return true, nil end
    function api:createBooks() return true, { { status = "error" } } end
    function api:listSessions() return true, {} end
    function api:updateBooks(items) local r = {} for i, it in ipairs(items) do table.insert(srv.updates, it) r[i] = { status = "updated" } end return true, r end
    function api:createSessions(items) local r = {} for i, it in ipairs(items) do table.insert(srv.sessions, it) r[i] = { status = "created" } end return true, r end
    function api:createUpload(name, size)
        if srv.limit and #srv.creates >= srv.limit then return false, "rate_limited" end
        table.insert(srv.creates, name)
        local id = 500 + #srv.creates
        srv.ups[id] = { id = id, upload_status = "pending", name = name, size = size }
        return true, { upload = { id = id }, upload_url = "https://s3/" .. id, upload_headers = {} }
    end
    function api:putFile(url, _headers, _file, size, on_sent)
        for i = 1, 4 do on_sent(size * i / 4) end
        if srv.put_fails then return false, "network_error" end
        local id = tonumber(url:match("%d+$"))
        srv.ups[id].arrived = true
        table.insert(srv.puts, url)
        return true
    end
    function api:completeUpload(id, shelf)
        if not srv.ups[id].arrived then return false, "refused" end
        table.insert(srv.completes, { id = id, shelf = shelf })
        srv.ups[id].upload_status, srv.ups[id].shelf = "processing", shelf
        if srv.lose_complete then srv.lose_complete = nil return false, "network_error" end
        return true
    end
    function api:getUploads(ids)
        srv.looks = srv.looks + 1
        local out = {}
        for _, id in ipairs(ids) do
            local u = srv.ups[id]
            if u and u.upload_status == "processing" and srv.looks >= srv.ready_after then
                u.upload_status = srv.process_fails and "failed" or "ready"
                if not srv.process_fails then
                    u.book = { id = id + 1000, title = u.name:gsub("%.epub$", ""), status = u.shelf, editions = { { id = id + 2000, kind = "upload" } } }
                    table.insert(lib, u.book)
                end
            end
            out[id] = u
        end
        return true, out
    end
    function api:listReaderEpubs()
        srv.lists = (srv.lists or 0) + 1
        if srv.reader_down then return false, "network_error" end
        return true, srv.docs or {}
    end
    function api:getReaderDoc(id) for _, d in ipairs(srv.docs or {}) do if d.id == id then return true, d end end return true, nil end
    function api:setReaderProgress(id, p)
        for _, d in ipairs(srv.docs) do if d.id == id then d.reading_progress = p end end
        srv.sets = (srv.sets or 0) + 1
        return true
    end
    function api:moveEdition(e, to) table.insert(srv.moves, { e, to }) return true end
    local slept
    local function run(ust, only, upload, recheck)
        slept = 0
        local list = {}
        for _, b in ipairs(books) do if not only or only[b.md5] then table.insert(list, b) end end
        local sy = Sync:new{ api = api, state = ust, db = db, local_books = list, device = device, now = T0 + 86400,
            upload = upload ~= false, recheck = recheck, sleep = function(sec) slept = slept + sec end,
            check_epub = function(f) return f:find("drm") and "locked" or "ok" end }
        return sy:run(function(text, how) if srv.messages then table.insert(srv.messages, { text, how }) end end), sy
    end
    local function newState() local x = store() x:saveSetting("since", 0) return x end

    reset()
    local ust = newState()
    ust:saveSetting("links", { skipped = { skip = true } })
    local us = run(ust, nil, false)
    check(us and #srv.creates == 0 and srv.looks == 0, "upload: nothing sent unless it's on")
    reset()
    ust = newState()
    ust:saveSetting("links", { skipped = { skip = true } })
    us = run(ust)
    check(us and table.concat(srv.creates, ",") == "new.epub,tracked.epub", "upload: only unlocked EPUBs being read that aren't there (" .. table.concat(srv.creates, ",") .. ")")
    check(us and #us.uploaded == 2 and us.locked[1] == "Up drm" and #us.locked == 1 and us.too_large[1] == "Up big", "upload: reported")
    check(ust.data.uploads.hasfile.state == "have" and ust.data.uploads.new.state == "done", "upload: remembered")
    check(ust.data.links.new.book_id == 1501 and ust.data.links.new.how == "uploaded", "upload: new book linked")
    check(srv.completes[1].shelf == "currently_reading" and srv.completes[2].shelf == "want_to_read", "upload: shelf kept, or Currently reading")
    check(#srv.moves == 1 and srv.moves[1][1] == 2502 and srv.moves[1][2] == 21 and ust.data.links.tracked.book_id == 21, "upload: merged into the book it was tracked as")
    local to = {}
    for _, it in ipairs(srv.sessions) do to[it.book_id] = (to[it.book_id] or 0) + 1 end
    check(to[1501] == 1 and to[21] == 1 and not to[1502], "upload: reading sent to the right books")
    local started for _, u in ipairs(srv.updates) do if u.id == 1501 then started = u.started_reading_at end end
    check(started == Sync.iso(T0), "upload: start date set")
    us = run(ust)
    check(#srv.creates == 2 and #us.uploaded == 0, "upload: only once")

    local one = { new = true }
    reset() srv.ready_after = 100
    ust = newState()
    us = run(ust, one)
    check(#us.processing == 1 and #us.unmatched == 0 and #srv.sessions == 0 and slept == 60, "upload: slow processing, its reading waits (" .. slept .. " s)")
    srv.ready_after = 0
    us = run(ust, one, false)
    check(#us.uploaded == 1 and #srv.creates == 1 and #srv.sessions == 1, "upload: finished at the next sync, also a quiet one")

    reset() srv.messages = {}
    run(newState(), one)
    local full, moving = false, 0
    for _, m in ipairs(srv.messages) do
        if m[1]:find("Uploading: 100%% of") and m[2] == "busy" then full = true end
        if m[1]:find("processing the upload… %d+ s") and m[2] == "update" then moving = moving + 1 end
    end
    check(full and moving >= 2, "upload: the message keeps moving")

    reset() srv.lose_complete = true
    ust = newState()
    us = run(ust, one)
    check(us and #us.upload_failed == 1 and ust.data.uploads.new.state == "started", "upload: lost answer doesn't stop the sync")
    run(ust, one)
    us = run(ust, one)
    check(#srv.creates == 1 and #us.uploaded == 1, "upload: lost answer isn't uploaded twice")

    reset() srv.put_fails = true
    ust = newState()
    run(ust, one)
    srv.put_fails = nil
    us = run(ust, one)
    check(#srv.creates == 2 and #srv.puts == 1 and #us.uploaded == 1, "upload: failed transfer tried again")

    reset() srv.process_fails = true
    ust = newState()
    run(ust, one) run(ust, one) us = run(ust, one)
    check(#srv.creates == 2 and #us.uploaded == 0 and ust.data.uploads.new.state == "failed", "upload: given up after two tries")

    reset() srv.limit = 1
    ust = newState()
    ust:saveSetting("links", { skipped = { skip = true } })
    us = run(ust)
    check(us.upload_limit and #us.uploaded == 1 and #srv.sessions > 0, "upload: hourly limit, the rest goes on")
    srv.limit = nil
    us = run(ust)
    check(#us.uploaded == 1 and #srv.creates == 2, "upload: the rest at the next sync")

    -- 10. the position the apps open the uploaded file at
    local newbook for _, b in ipairs(books) do if b.md5 == "new" then newbook = b end end
    newbook.percent = 0.4
    reset()
    srv.docs = { { id = "d1", title = newbook.title:upper(), reading_progress = 0.002 }, { id = "d2", title = newbook.title .. ": Book 2", reading_progress = 0.1 } }
    ust = newState()
    run(ust, one)
    local pos = ust.data.positions.new
    check(pos == 0.4 and srv.docs[1].reading_progress == 0.4 and srv.docs[2].reading_progress == 0.1, "file position: set for the right file")
    run(ust, one)
    check(srv.sets == 1 and srv.lists == 1, "file position: once per position")
    local mine for _, x in ipairs(lib) do if x.id == ust.data.links.new.book_id then mine = x end end
    -- as after an older version: sessions sent, file never set
    ust.data.file_positions.new, srv.docs[1].reading_progress, mine.progress = nil, 0.002, 0.4
    run(ust, one)
    check(srv.docs[1].reading_progress == 0.4, "file position: caught up without new reading")
    -- an app put its old position back
    srv.docs[1].reading_progress = 0.002
    us = run(ust, one)
    check(srv.docs[1].reading_progress == 0.002 and #us.placed == 0, "file position: a quiet sync doesn't look again")
    us = run(ust, one, nil, true)
    check(srv.docs[1].reading_progress == 0.4 and #us.placed == 1, "file position: put back by an app, set again by Sync now")
    us = run(ust, one, nil, true)
    check(#us.placed == 0, "file position: nothing to report when it's right")
    srv.docs[1].reading_progress = 0.6
    run(ust, one, nil, true)
    check(srv.docs[1].reading_progress == 0.6, "file position: Sync now doesn't move it back when read on in Reader")
    -- read on in the app
    ust.data.file_positions.new, srv.docs[1].reading_progress, mine.progress = nil, 0.002, 0.7
    run(ust, one)
    check(srv.docs[1].reading_progress == 0.002, "file position: left alone when the book was read on elsewhere")
    mine.progress, srv.docs[1].reading_progress = 0.4, 0.6
    run(ust, one)
    check(srv.docs[1].reading_progress == 0.6, "file position: not moved back when read on in Reader")
    -- going back here is followed, when the file is where we put it
    ust.data.positions.new, ust.data.file_positions.new, mine.progress, srv.docs[1].reading_progress = 0.2, 0.4, 0.2, 0.4
    run(ust, one)
    check(srv.docs[1].reading_progress == 0.2, "file position: going back here is followed")
    -- trouble, a missing file, and two with the same title
    ust.data.file_positions.new, ust.data.reader_docs.new, srv.docs[1].reading_progress, srv.reader_down = nil, nil, 0.002, true
    us = run(ust, one)
    check(us and ust.data.file_positions.new == nil, "file position: trouble doesn't stop the sync")
    srv.reader_down = nil
    api.quick = true
    local lists = srv.lists
    local up = ust.data.uploads.new
    ust.data.uploads.new = { state = "failed", tries = 9 }
    run(ust, one, false)
    ust.data.uploads.new = up
    check(srv.lists == lists and srv.docs[1].reading_progress == 0.002, "file position: no search in the quick sync when there may be no file")
    api.quick = nil
    table.insert(srv.docs, { id = "d3", title = newbook.title, reading_progress = 0 })
    run(ust, one)
    check(srv.docs[1].reading_progress == 0.002 and srv.docs[3].reading_progress == 0, "file position: two files with one title, neither touched")
    table.remove(srv.docs)
    ust.data.file_positions.new, ust.data.reader_docs.new = nil, "gone"
    run(ust, one)
    check(srv.docs[1].reading_progress == 0.2 and ust.data.reader_docs.new == "d1", "file position: file deleted and added again")
    -- 11. uploading in the background: the parts in bookssync
    reset() srv.put_fails = true
    ust = newState()
    for _ = 1, 4 do run(ust, one) end
    srv.put_fails = nil
    us = run(ust, one)
    check(#us.uploaded == 1 and ust.data.uploads.new.state == "done", "background: broken-off transfers don't use up the tries")
    reset()
    ust = newState()
    ust:saveSetting("uploads", { new = { state = "started", id = 7, tries = 1 } })
    srv.ups[7] = { id = 7, upload_status = "pending" }
    local function busyRun(md5)
        return Sync:new{ api = api, state = ust, db = db, local_books = { newbook }, device = device, now = T0 + 86400,
            upload = true, busy = md5, sleep = function() end, check_epub = function() return "ok" end }:run()
    end
    us = busyRun("new")
    check(#srv.creates == 0 and ust.data.uploads.new.state == "started" and #us.unmatched == 0, "background: Sync now leaves a running upload alone")
    ust.data.uploads.new.wait_until = T0 + 86400 + 60
    busyRun()
    check(#srv.creates == 0 and ust.data.uploads.new.state == "started", "background: and one that may still be running")
    ust.data.uploads.new.wait_until = T0
    busyRun()
    check(#srv.creates == 1 and ust.data.uploads.new.state == "done", "background: but not forever")

    -- 12. the same in main.lua, with a real background process (what it does is written to a file)
    local sdir = tmp .. "/settings"
    local lfs = require("libs/libkoreader-lfs")
    lfs.mkdir(sdir)
    os.remove(sdir .. "/readwisebooks.lua") os.remove(sdir .. "/readwisebooks_upload.lua")
    local FFIUtil = require("ffi/util")
    local epub = make("Up auto.epub", { ["META-INF/container.xml"] = "<c/>", ["a.html"] = "x" })
    make("Up drm2.epub", { ["META-INF/container.xml"] = "<c/>", ["META-INF/encryption.xml"] = adept })
    local sdb = SQ3.open(sdir .. "/statistics.sqlite3")
    sdb:exec([[DROP TABLE IF EXISTS book; DROP TABLE IF EXISTS page_stat_data;
      CREATE TABLE book (id integer PRIMARY KEY, title text, authors text, pages integer, md5 text, last_open integer);
      CREATE TABLE page_stat_data (id_book integer, page integer, start_time integer, duration integer, total_pages integer);]])
    local t = os.time() - 600
    sdb:exec(string.format("INSERT INTO book VALUES (1, 'Up auto', 'Au Thor', 100, 'auto', %d), (2, 'Up drm2', 'Au Thor', 100, 'drm2', %d)", t, t))
    sdb:exec(string.format("INSERT INTO page_stat_data VALUES (1, 5, %d, 20, 100), (2, 5, %d, 90, 100)", t, t))

    local shown, notes, tasks, online = {}, {}, {}, true
    local function widget(kind) return { new = function(_, o) o.kind = kind return o end } end
    package.loaded["datastorage"] = { getSettingsDir = function() return sdir end, getDataDir = function() return tmp end }
    local no = function() return false end
    package.loaded["device"] = { home_dir = tmp, hasEinkScreen = no, isKindle = no, isKobo = no, isPocketBook = no, isRemarkable = no }
    package.loaded["dispatcher"] = { registerAction = function() end }
    package.loaded["ui/network/manager"] = { isConnected = function() return online end, isOnline = function() return online end }
    package.loaded["ui/uimanager"] = { show = function(_, x) table.insert(shown, x) end,
        scheduleIn = function(_, sec, f) table.insert(tasks, { sec, f }) end,
        unschedule = function(_, f) for i = #tasks, 1, -1 do if tasks[i][2] == f then table.remove(tasks, i) end end end }
    package.loaded["ui/widget/notification"] = { notify = function(_, x) table.insert(notes, x) end }
    package.loaded["ui/widget/confirmbox"] = widget("confirm")
    package.loaded["ui/widget/infomessage"] = widget("info")
    for _, m in ipairs{ "ui/widget/buttondialog", "ui/widget/inputdialog", "ui/widget/menu", "ui/trapper", "ui/event" } do package.loaded[m] = widget(m) end
    package.loaded["ui/widget/container/widgetcontainer"] = { extend = function(_, o) o.__index = o return o end }
    package.loaded["gettext"] = setmetatable({ ngettext = function(a, b, n) return n == 1 and a or b end,
        pgettext = function(_, x) return x end, npgettext = function(_, a, b, n) return n == 1 and a or b end },
        { __call = function(_, x) return x end })
    local docs = {}
    package.loaded["docsettings"] = { open = function(_, f) return docs[f] end }
    local function doc(md5, title) return { readSetting = function(_, k)
        return ({ partial_md5_checksum = md5, doc_props = { title = title, authors = "Au Thor" }, percent_finished = 0.05 })[k] end } end
    docs[epub], docs[tmp .. "/Up drm2.epub"] = doc("auto", "Up auto"), doc("drm2", "Up drm2")
    local calls = tmp .. "/calls.txt"
    os.remove(calls)
    local function called(what) local f = io.open(calls, "a") f:write(what, "\n") f:close() end
    local function count(what) local f, n = io.open(calls), 0 if f then for l in f:lines() do if l == what then n = n + 1 end end f:close() end return n end
    local fake = {}
    fake.__index = fake
    function fake.listBooks() return true, {} end
    function fake.updateBooks(_, items) return true, items end
    function fake.createUpload() called("create") return true, { upload = { id = 9 }, upload_url = "x" } end
    function fake.putFile() called("put") require("ffi/util").sleep(1) if fake.broken then return false, "network_error" end return true end
    function fake.completeUpload() return true end
    function fake.getUploads() return true, { [9] = { id = 9, upload_status = "ready", book = { id = 900, title = "Up auto", status = "currently_reading" } } } end
    package.loaded["booksapi"] = { new = function() return setmetatable({}, fake) end }
    package.loaded["socket"] = { sleep = function() end }

    local LuaSettings = require("luasettings")
    local Main = dofile(plugin .. "/main.lua")
    local store2 = LuaSettings:open(sdir .. "/readwisebooks.lua")
    Main.store = store2
    store2:saveSetting("token", "x")
    local flushed = 0
    local function open(file) return setmetatable({ ui = { document = { file = file }, doc_settings = docs[file],
        rolling = { getLastPercent = function() return 0.05 end },
        statistics = { insertDB = function() flushed = flushed + 1 end } } }, { __index = Main }) end
    local me = open(epub)
    check(me:autoUpload(epub) == false and #shown == 0, "background: nothing before the first Sync now")
    store2:saveSetting("since", 0)
    check(me:autoUpload(epub) == true and #shown == 0 and flushed == 1, "background: waits until the book was read for a minute")
    sdb:exec(string.format("INSERT INTO page_stat_data VALUES (1, 6, %d, 70, 100)", t + 20))
    online = false
    check(me:autoUpload(epub) == true and #shown == 0, "background: waits for Wi-Fi")
    online = true
    check(open(tmp .. "/Up drm2.epub"):autoUpload(tmp .. "/Up drm2.epub") == false and #shown == 0, "background: copy-protected, no question")
    -- agreed to Sync now only, in an earlier version
    store2:saveSetting("upload_epubs", true)
    me:autoUpload(epub)
    check(#shown == 1 and shown[1].text:find("Until now", 1, true) and shown[1].dismissable == false and not Main.upload_job, "background: asks again after an earlier yes")
    shown[1].cancel_callback()
    check(store2:readSetting("upload_epubs") == true and store2:readSetting("upload_auto") == false and not Main.upload_job
        and me:autoUpload(epub) == false, "background: No keeps Sync now's uploads")
    store2:delSetting("upload_epubs") store2:delSetting("upload_auto")
    me:autoUpload(epub)
    check(#shown == 2 and count("create") == 0, "background: asks before the first upload")
    shown[2].ok_callback()
    check(store2:readSetting("upload_epubs") == true and store2:readSetting("upload_auto") == true and Main.upload_job, "background: Yes starts it")
    check(Main.collectUpload() == true and not (store2:readSetting("uploads").auto), "background: reading goes on while it runs")
    me:autoUpload(epub)
    local function wait() for _ = 1, 100 do if not Main.collectUpload() then return true end FFIUtil.usleep(100000) end end
    check(wait() and count("create") == 1 and store2:readSetting("uploads").auto.state == "done" and store2:readSetting("links").auto.book_id == 900
        and notes[1] == "Uploaded to Readwise: Up auto", "background: result taken over, and shown")
    check(lfs.attributes(sdir .. "/readwisebooks_upload.lua") == nil and me:autoUpload(epub) == false and count("create") == 1, "background: only once")
    -- broken off: tried again, but not at once
    store2:saveSetting("uploads", {}) store2:saveSetting("links", {})
    fake.broken = true
    Main = dofile(plugin .. "/main.lua")
    Main.store = store2
    me = open(epub)
    me:autoUpload(epub)
    check(wait() and store2:readSetting("uploads").auto.state == "started", "background: broken-off upload remembered")
    check(me:autoUpload(epub) == true and not Main.upload_job and count("create") == 2, "background: not tried again at once")
    -- KOReader closed during an upload: its file is taken over next time
    local left = LuaSettings:open(sdir .. "/readwisebooks_upload.lua")
    left:saveSetting("uploads", { auto = { state = "started", id = 9, tries = 1 } })
    left:flush()
    Main.collectUpload()
    check((store2:readSetting("uploads").auto.wait_until or 0) > os.time(), "background: left over from an earlier run, given time")
    -- timers
    tasks = {}
    me:checkUploadLater(20)
    me:checkUploadLater(20)
    check(#tasks == 1, "background: one timer")
    me:cancelUploadCheck()
    check(#tasks == 0, "background: timer stopped")

    -- 13. highlights
    local calls13, reject, down = {}, {}, nil
    local hapi = {
        readerdocs = { { id = "h1", title = "Hi Book", reading_progress = 0 } },
        listReaderEpubs = function(self) if down then return false, "network_error" end return true, self.readerdocs end,
        getReaderDoc = function(self, id) for _, d in ipairs(self.readerdocs) do if d.id == id then return true, d end end return true, nil end,
        createReaderHighlight = function(_, id, text, note)
            if down then return false, "network_error" end
            if reject[text] then return false, "http_error", 400 end
            table.insert(calls13, { id = id, text = text, note = note }) return true, {}, 201
        end,
        createHighlights = function(_, items)
            if down then return false, "network_error" end
            for _, it in ipairs(items) do if it.text == "bad" then return false, "http_error", 400 end end
            for _, it in ipairs(items) do table.insert(calls13, it) end
            return true, {}, 200
        end,
    }
    local function hl(text, sec, note, drawer) return { text = text, note = note, drawer = drawer or "lighten", pageno = 7,
        datetime = "2026-12-20 10:00:" .. string.format("%02d", sec), pos0 = "/body/p[" .. sec .. "]" } end
    local hbook = { md5 = "h", file = "/b/hi.epub", title = "Hi Book", authors = "Au Thor", kind = "epub",
        annotations = { hl("One  passage\nhere", 1, "my note"), hl("two", 2), hl("a bookmark", 3), hl("", 4) } }
    hbook.annotations[3].drawer = nil
    local hst = newState()
    local function hsync(opts) local o = { api = hapi, state = hst } for k, v in pairs(opts or {}) do o[k] = v end return Sync:new(o) end
    local n, herr = hsync():sendBookHighlights(hbook)
    check(n == 2 and not herr and calls13[1].id == "h1" and calls13[1].text == "One passage here" and calls13[1].note == "my note"
        and calls13[2].note == nil, "highlights: added to the book's document, bookmarks left out")
    check(hsync():sendBookHighlights(hbook) == 0 and #calls13 == 2, "highlights: sent once")
    hbook.annotations[2].note = "later note"
    check(hsync():sendBookHighlights(hbook) == 1 and calls13[3].text == "two" and calls13[3].note == "later note", "highlights: changed note sent")
    hbook.annotations[2].note = nil
    check(hsync():sendBookHighlights(hbook) == 1 and calls13[4].note == "", "highlights: removed note cleared")
    table.insert(hbook.annotations, hl("not found", 5, "n"))
    reject["not found"] = true
    check(hsync():sendBookHighlights(hbook) == 1 and calls13[5].title == "Hi Book" and calls13[5].source_type == "koreader"
        and calls13[5].author == "Au Thor" and calls13[5].category == "books" and calls13[5].location == 7
        and calls13[5].highlighted_at:match("^2026%-12%-%d%dT%d%d:%d%d:05Z$"), "highlights: text not found goes in separately")
    hbook.annotations[5].note = "x"
    check(hsync():sendBookHighlights(hbook) == 0, "highlights: a separate one isn't sent again for its note")
    -- no document; one Readwise refuses doesn't block the others
    calls13, hst = {}, newState()
    local other = { md5 = "o", file = "/b/Other.epub", kind = "epub", annotations = { hl("fine", 1), hl("bad", 2), hl("ok", 3) } }
    n = hsync():sendBookHighlights(other)
    check(#calls13 == 2 and calls13[1].title == "Other" and hsync():sendBookHighlights(other) == 0, "highlights: without a document; a refused one is dropped")
    -- KOReader's exporter in use
    calls13, hst = {}, newState()
    hsync{ separate_highlights = true }:sendBookHighlights(hbook)
    check(#calls13 == 3 and calls13[1].id == nil and calls13[1].text == "One  passage\nhere", "highlights: same as KOReader's export when that's used")
    -- trouble, limits, uploads
    calls13, hst, down = {}, newState(), true
    n, herr = hsync():sendBookHighlights(hbook)
    check(n == 0 and herr == "network_error" and #hsync():pendingHighlights(hbook) == 3, "highlights: kept when offline")
    down = nil
    n, herr = hsync{ highlight_limit = 1 }:sendBookHighlights(hbook)
    check(n == 1 and herr == "later" and #hsync():pendingHighlights(hbook) == 2, "highlights: a few at a time in quiet syncs")
    hst:saveSetting("uploads", { h = { state = "processing" } })
    n, herr = hsync():sendBookHighlights(hbook)
    check(n == 0 and herr == "uploading", "highlights: wait for the book's upload")
    hst:saveSetting("uploads", {})
    hst:saveSetting("links", { h = { skip = true } })
    check(hsync():sendBookHighlights(hbook) == 0, "highlights: not for books you don't sync")
    hst:saveSetting("links", {})
    check(#hsync():pendingHighlights({ md5 = "f", kind = "epub", from_reader = true, annotations = hbook.annotations }) == 0
        and #hsync():pendingHighlights({ md5 = "p", kind = "pdf", annotations = hbook.annotations }) == 0, "highlights: only your own EPUBs")
    local hstats = { highlights = 0 }
    check(hsync{ local_books = { hbook } }:sendHighlights(hstats, function() end) and hstats.highlights == 0, "highlights: nothing unless it's on")
    check(hsync{ local_books = { hbook }, highlights = true }:sendHighlights(hstats, function() return false end) == false, "highlights: can be stopped")

    -- 14. one menu and one sync for both plugins
    store2:saveSetting("uploads", { auto = { state = "done" } })
    os.remove(sdir .. "/readwisebooks_upload.lua")
    package.path = plugin .. "/../readwise.koplugin/?.lua;" .. package.path
    local wrapped = { wrap = function(_, f) f() end, info = function() return true end, clear = function() end, reset = function() end }
    package.loaded["ui/trapper"] = wrapped
    package.loaded["ui/network/manager"].runWhenOnline = function(_, f) f() end
    local Books = dofile(plugin .. "/main.lua")
    Books.store = store2
    package.loaded["readwiseapi"] = { new = function() return {} end }
    package.loaded["ltn12"], package.loaded["socketutil"], package.loaded["socket.http"] = {}, {}, {}
    local Reader = dofile(plugin .. "/../readwise.koplugin/main.lua")
    local function texts(items) local out = {} for _, it in ipairs(items) do table.insert(out, it.text or it.text_func()) end return out end
    local ui = { document = nil }
    local libdata = { token = "x", locations = {}, max_per_location = 100 }
    ui.readwise = setmetatable({ ui = ui, lib = { get = function(_, k) return libdata[k] end, getDirectory = function() return tmp end,
        queue = function() return {} end, findByPath = function() end } }, { __index = Reader })
    ui.readwisebooks = setmetatable({ ui = ui }, { __index = Books })
    local items = {}
    ui.readwisebooks:addToMainMenu(items) ui.readwise:addToMainMenu(items)
    local top = texts(items.readwise.sub_item_table)
    check(items.readwisebooks == nil and items.readwise.text == "Readwise" and table.concat(top, "|", 1, 10)
        == "Sync now|Sync articles only|Sync books only|Browse|Current document|Open Readwise folder|Match books|Finished books|Duplicate EPUBs|Check for updates"
        and top[11] == "Settings" and top[12]:find("^Books") and #top == 12, "menu: one for both")
    local set = items.readwise.sub_item_table[11].sub_item_table
    check(table.concat(texts(set), "|") == "Access token (set)|Test connection|Articles|Books" and #set[3].sub_item_table >= 9
        and texts(set[3].sub_item_table)[1] == "Locations to download" and #set[4].sub_item_table == 7, "menu: settings of both")
    local only = {}
    setmetatable({ ui = {} }, { __index = Books }):addToMainMenu(only)
    check(only.readwisebooks.text == "Books to Readwise" and #only.readwisebooks.sub_item_table == 5, "menu: only Books to Readwise")
    only = {}
    setmetatable({ ui = {}, lib = ui.readwise.lib }, { __index = Reader }):addToMainMenu(only)
    check(only.readwise.text == "Readwise Reader" and #only.readwise.sub_item_table == 7, "menu: only Readwise Reader")
    only = {}
    setmetatable({ ui = { readwise = {} } }, { __index = Books }):addToMainMenu(only)
    check(only.readwisebooks ~= nil, "menu: with an older Readwise Reader")
    -- KOReader names the plugin after its folder
    local foreign = {}
    local renamed = setmetatable({ ui = { bookstoreadwise = ui.readwisebooks, readwisebooks = foreign } }, { __index = Reader })
    check(renamed:books() == ui.readwisebooks, "menu: found under the new folder's name")
    check(setmetatable({ ui = { readwisebooks = foreign } }, { __index = Reader }):books() == nil, "menu: another author's plugin isn't taken for ours")
    local later = {}
    package.loaded["ui/uimanager"].scheduleIn = function(_, _s, f) table.insert(later, f) end
    local new_ui = { menu = { registerToMainMenu = function() end } }
    local inst = setmetatable({ ui = new_ui }, { __index = Books })
    inst:init()
    check(new_ui.readwisebooks == inst and #later == 1, "init: an older Readwise Reader finds it")

    -- Match books, with a book in each state (one that isn't matched crashed it up to 1.16.0)
    local old_links = store2:readSetting("links")
    store2:saveSetting("links", { m1 = { book_id = 5, title = "Lantern Street" }, m2 = { skip = true } })
    local matcher = setmetatable({ ui = {}, newSync = function() return { books = function() return {
        { md5 = "m1", title = "Lantern Street", file = "/b/1.epub", isbns = {} }, { md5 = "m2", title = "Far Harbour", file = "/b/2.epub", isbns = {} },
        { md5 = "m3", file = "/b/The Baker's Umbrella.epub", isbns = {} } } end } end }, { __index = Books })
    local opened, match_err = pcall(matcher.showMatches, matcher)
    local rows = {}
    for _, it in ipairs(opened and shown[#shown].item_table or {}) do table.insert(rows, it.text .. "=" .. it.mandatory) end
    check(table.concat(rows, "|") == "Lantern Street=✓|Far Harbour=not synced|The Baker's Umbrella.epub=not matched",
        "match books: matched, not synced and not matched " .. tostring(match_err or ""))
    local want = { "Match to a different book…|Unmatch|Don't sync this book", "Sync this book",
        "Choose from my Readwise Books library…|Add to Readwise Books|Don't sync this book" }
    for i, it in ipairs(opened and shown[#shown].item_table or {}) do
        local tapped, tap_err = pcall(it.callback)
        local names = {}
        for _, row in ipairs(tapped and shown[#shown].buttons or {}) do table.insert(names, row[1].text) end
        check(table.concat(names, "|") == want[i], "match books: tapping book " .. i .. " " .. tostring(tap_err or ""))
    end
    store2:saveSetting("links", old_links)

    -- Finished books: your own files aren't ticked until you tick them
    do
        local lister = setmetatable({ ui = {}, finishedBooks = function() return {
            { file = "/b/own.epub", title = "Own" }, { file = "/b/dl.epub", title = "Loaded", from_reader = true } } end,
            confirmClear = function(self, books) self.chosen = books end }, { __index = Books })
        lister:showFinished()
        local m = shown[#shown]
        m.switchItemTable = function(self, _, t) self.item_table = t end
        local function ticks() return m.item_table[3].text .. "|" .. m.item_table[4].text .. "|" .. m.item_table[2].text end
        check(ticks() == "☐ Own|☑ Loaded|Tick all", "finished books: only those from Readwise are ticked (" .. ticks() .. ")")
        m.item_table[1].callback()
        check(#lister.chosen == 1 and lister.chosen[1].title == "Loaded", "finished books: only ticked ones are removed")
        m.item_table[2].callback()
        check(ticks() == "☑ Own|☑ Loaded|Untick all", "finished books: tick all")
        m.item_table[4].callback() m.item_table[1].callback()
        check(#lister.chosen == 1 and lister.chosen[1].title == "Own", "finished books: untick one")
        m.item_table[2].callback() m.item_table[2].callback()
        check(ticks() == "☐ Own|☐ Loaded|Tick all" and m.item_table[1].dim, "finished books: untick all")
    end

    -- moving to the new folder, with settings and what was sent
    local home = tmp .. "/move/plugins"
    os.execute(string.format("rm -rf '%s/move' && mkdir -p '%s' && cp -R '%s' '%s/readwisebooks.koplugin'", tmp, home, plugin, home))
    local settings_file = sdir .. "/readwisebooks.lua"
    local function settingsNow() local fh = io.open(settings_file, "rb") local c = fh:read("*a") fh:close() return c end
    store2:saveSetting("sent", { auto = { 1, 2, 3 } }) store2:flush()
    local was = settingsNow()
    local first = package.loaded["booksfolder"]
    package.loaded["booksfolder"] = nil
    local old_path = package.path
    package.path = home .. "/readwisebooks.koplugin/?.lua;" .. package.path
    local Moved = dofile(home .. "/readwisebooks.koplugin/main.lua")
    local dev, asked = package.loaded["device"], {}
    package.loaded["ui/uimanager"].askForRestart = function(_, t) table.insert(asked, t) end
    dev.canRestart = function() return true end
    setmetatable({ ui = {} }, { __index = Moved }):checkFolder()
    check(#asked == 1 and asked[1]:find("now called Books to Readwise", 1, true) and lfs.attributes(home .. "/bookstoreadwise.koplugin/main.lua")
        and not lfs.attributes(home .. "/readwisebooks.koplugin"), "move: folder renamed, asks for a restart")
    setmetatable({ ui = {} }, { __index = Moved }):checkFolder()
    check(#asked == 1, "move: asks once")
    package.loaded["booksfolder"] = nil
    package.path = home .. "/bookstoreadwise.koplugin/?.lua;" .. old_path
    local Again = dofile(home .. "/bookstoreadwise.koplugin/main.lua")
    Again.store = nil
    local n_before = #shown
    setmetatable({ ui = {} }, { __index = Again }):checkFolder()
    local kept = LuaSettings:open(settings_file)
    check(settingsNow() == was and #kept:readSetting("sent").auto == 3 and kept:readSetting("token") == "x" and #asked == 1 and #shown == n_before,
        "move: settings and sent sessions the same after the restart")
    -- on a device that can't restart KOReader
    os.rename(home .. "/bookstoreadwise.koplugin", home .. "/readwisebooks.koplugin")
    package.loaded["booksfolder"] = nil
    package.path = home .. "/readwisebooks.koplugin/?.lua;" .. old_path
    dev.canRestart = function() return false end
    setmetatable({ ui = {} }, { __index = dofile(home .. "/readwisebooks.koplugin/main.lua") }):checkFolder()
    check(#asked == 1 and shown[#shown].text:find("close KOReader and open it again", 1, true), "move: on Android, asks to close and open it")
    -- a second copy, and an old one that was set aside
    check(dofile(plugin .. "/main.lua").disabled == true, "two copies: the second one doesn't load")
    first.aside = tmp .. "/move/aside"
    os.execute("mkdir -p '" .. first.aside .. "/sub'")
    inst:checkFolder()
    local q = shown[#shown]
    check(q.kind == "confirm" and q.text:find("move/aside", 1, true) and lfs.attributes(tmp .. "/move/aside"), "set aside: asks before deleting")
    q.ok_callback()
    check(not lfs.attributes(tmp .. "/move/aside"), "set aside: deleted after Yes")
    local count_now = #shown
    inst:checkFolder()
    check(#shown == count_now, "set aside: asks once")
    package.path = old_path

    local order = {}
    ui.readwise.updateCollections = function() end
    ui.readwise.announceCovers = function() end
    ui.readwise.refreshFileManager = function() end
    ui.readwise.getSync = function() return { syncAll = function() table.insert(order, "articles")
        if ui.fail then return nil, "network_error" end return { downloaded = 3, sent = 0, removed = 0, failed = 0 } end } end
    local realNew = Books.newSync
    ui.readwisebooks.prepareSync = function(_, f) table.insert(order, "asked") f() end
    ui.readwisebooks.newSync = function() return { run = function() table.insert(order, "books")
        if ui.books_fail then return nil, ui.books_fail end
        return { sessions = 2, books = 1, highlights = 4, matched = 0, shelved = 0, added = {}, add_failed = {}, uploaded = {}, processing = {}, upload_failed = {},
            locked = {}, unreadable = {}, too_large = {}, placed = {}, refused = {}, given_up = {}, future = {}, missing = {}, unmatched = {} } end } end
    shown = {}
    package.loaded["ui/uimanager"].show = function(_, x) table.insert(shown, x) end
    ui.readwise:onReadwiseSync()
    check(table.concat(order, ",") == "asked,books,articles" and #shown == 1 and shown[1].text:find("Sent 2 reading sessions", 1, true)
        and shown[1].text:find("Highlights sent: 4", 1, true) and shown[1].text:find("Downloaded: 3", 1, true), "sync: both, one summary")
    ui.books_fail, order, shown = "forbidden", {}, {}
    ui.readwise:onReadwiseSync()
    check(order[3] == "articles" and shown[1].text:find("doesn't have Readwise Books", 1, true) and shown[1].text:find("Downloaded: 3", 1, true), "sync: articles go on without books")
    ui.books_fail, ui.fail, shown = nil, true, {}
    ui.readwise:onReadwiseSync()
    check(shown[1].text:find("Sent 2 reading sessions", 1, true) and shown[1].text:find("sync failed", 1, true), "sync: books done when articles fail")
    ui.books_fail, order, shown = "aborted", {}, {}
    ui.readwise:onReadwiseSync()
    check(#order == 2 and #shown == 0, "sync: stopping stops both")
    ui.fail, order = nil, {}
    ui.readwise:onReadwiseSyncArticles()
    check(#order == 1 and order[1] == "articles", "sync: articles only")

    -- the question about highlights
    ui.readwisebooks.newSync = realNew
    ui.readwisebooks.localBooks = function() return { hbook } end
    ui.readwisebooks.prepareSync = nil
    package.loaded["ui/widget/confirmbox"] = widget("confirm")
    store2:saveSetting("highlights", {})
    shown = {}
    local ready = 0
    ui.readwisebooks:prepareSync(function() ready = ready + 1 end)
    check(#shown == 1 and shown[1].text:find("send now: 3 (in 1 books)", 1, true) and ready == 0, "highlights: asks once at Sync now")
    shown[1].ok_callback()
    check(ready == 1 and store2:readSetting("send_highlights") == true, "highlights: Yes goes on with the sync")
    sdb:close()
    w:close(); db:close()
end

-- finished books on this device
do
    local Finished = require("booksfinished")
    local function book(file, title, md5) return { file = file, title = title, authors = "Ann Writer", isbns = {}, md5 = md5 } end
    local lib = {
        { id = 1, title = "Done", author = "Ann Writer", status = "finished", product = {} },
        { id = 2, title = "Reading", author = "Ann Writer", status = "currently_reading", product = {} },
        { id = 3, title = "Saga: Volume One", author = "Ann Writer", status = "finished", product = {} },
        { id = 4, title = "Other Name", author = "X", status = "finished", product = { isbn = "9780306406157" } },
        { id = 5, title = "Stopped", author = "Ann Writer", status = "did_not_finish", product = {} },
        { id = 6, title = "Done", author = "Someone Else", status = "currently_reading", product = {} },
    }
    local books = { book("/b/done", "Done"), book("/b/reading", "Reading"), book("/b/two", "Saga: Volume Two"),
        book("/b/linked", "Own Title", "m1"), book("/b/skipped", "Done", "m2"), book("/b/stopped", "Stopped"),
        book("/b/chosen", "Done", "m3"), { file = "/b/isbn", title = "Zzz", isbns = { "9780306406157" } }, { file = "/b/none" } }
    local links = { m1 = { book_id = 3 }, m2 = { skip = true }, m3 = { book_id = 2 } }
    local found, names = Finished.find(books, lib, links), {}
    for file in pairs(found) do table.insert(names, file) end
    table.sort(names)
    check(table.concat(names, " ") == "/b/done /b/isbn /b/linked", "finished: by match, title and author, or ISBN (" .. table.concat(names, " ") .. ")")

    local st = store()
    st:saveSetting("links", links)
    local files, covers, open, drawn = {}, {}, nil, 0
    for _, b in ipairs(books) do files[b.file] = true end
    local ops = {
        exists = function(f) return files[f] == true end, is_open = function(f) return f == open end,
        cover = function(f) return covers[f] end, uncover = function(f) covers[f] = nil end,
        draw = function(f) drawn = drawn + 1 if f == "/b/isbn" then return nil end covers[f] = 1000 + drawn return covers[f] end,
    }
    local on = { banners = true }
    covers["/b/linked"] = 55 -- chosen by the user
    open = "/b/done"
    local r = Finished.update(st, lib, books, ops, on)
    check(#r.drawn == 0 and #Finished.list(st, ops.exists) == 3, "finished: listed; the open book and your own cover are left alone")
    open = nil
    r = Finished.update(st, lib, books, ops, on)
    check(#r.drawn == 1 and r.drawn[1] == "/b/done" and covers["/b/linked"] == 55, "finished: banner once it's closed")
    local before = drawn
    r = Finished.update(st, lib, books, ops, on)
    check(#r.drawn == 0 and drawn == before, "finished: drawn once, failures not tried forever")
    -- a new look: drawn again, except on covers that aren't ours
    local old_cover = covers["/b/done"]
    r = Finished.update(st, lib, books, ops, { banners = true, style = 2 })
    check(#r.drawn == 1 and covers["/b/done"] ~= old_cover and st.data.finished["/b/done"].style == 2 and covers["/b/linked"] == 55,
        "finished: drawn again when the banner's look changes")
    r = Finished.update(st, lib, books, ops, { banners = true, style = 2 })
    check(#r.drawn == 0, "finished: and only once")
    on.style = 2
    -- a quiet sync that doesn't look at every book
    Finished.update(st, lib, {}, ops, on)
    check(#Finished.list(st, ops.exists) == 3 and covers["/b/done"], "finished: books not looked at are kept")
    -- moved to another folder with its cover
    files["/b/done"], files["/c/done"], covers["/c/done"], covers["/b/done"] = nil, true, covers["/b/done"], nil
    books[1].file = "/c/done"
    r = Finished.update(st, lib, books, ops, on)
    check(#r.drawn == 0 and st.data.finished["/c/done"].cover == covers["/c/done"] and not st.data.finished["/b/done"], "finished: known after moving")
    -- reading it again
    lib[1].status = "currently_reading"
    r = Finished.update(st, lib, {}, ops, on)
    check(#r.removed == 1 and not covers["/c/done"] and not st.data.finished["/c/done"], "finished: banner removed when it's not finished any more")
    lib[1].status = "finished"
    Finished.update(st, lib, books, ops, on)
    covers["/c/done"] = 7 -- replaced by the user
    r = Finished.update(st, lib, books, ops, { banners = false })
    check(#r.removed == 0 and covers["/c/done"] == 7, "finished: turning banners off leaves a cover you chose since")
    covers["/c/done"], files["/c/done2"] = nil, true
    table.insert(books, book("/c/done2", "Done"))
    r = Finished.update(st, lib, books, ops, { banners = true, limit = 1 })
    check(#r.drawn == 1, "finished: at most the given number of covers")
end

print(failed == 0 and "ALL PASSED" or (failed .. " FAILED"))
os.exit(failed == 0 and 0 or 1)
