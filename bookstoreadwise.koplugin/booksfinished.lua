--[[--
Books on this device that are on the Finished shelf in Readwise Books: which ones they are, and
which have our banner on their cover. No UI here; the caller draws the covers and deletes files.

State: finished = { [file] = { title, authors, book_id, from_reader, cover = size of the cover
file we made, style = what its banner looks like, tries = times drawing it was tried } }

@module readwisebooks.finished
]]

local Match = require("booksmatch")

local Finished = {}

Finished.DRAW_TRIES = 2 -- a book whose cover can't be drawn (or that crashes KOReader) is left alone then

local function statusOf(lb) return lb and lb.status ~= "deleted" and lb.status or nil end

--- Which of these files are finished books?
-- @param books list of { file, title, authors, isbns, md5 } on this device
-- @param library Readwise Books' library
-- @param links the matches (see bookssync.lua)
-- @return { [file] = library book }
function Finished.find(books, library, links)
    local by_id, titles, isbns, out = {}, {}, {}, {}
    for _, lb in ipairs(library) do
        by_id[lb.id] = lb
        if lb.status == "finished" then
            local p = type(lb.product) == "table" and lb.product or {}
            titles[Match.normTitle(lb.title or p.title)] = true
            local isbn = Match.isbn13(p.isbn)
            if isbn then isbns[isbn] = true end
        end
    end
    titles[""] = nil
    for _, b in ipairs(books) do
        local link = b.md5 and links[b.md5]
        local lb = link and link.book_id and by_id[link.book_id]
        if not lb and not (link and link.skip) then
            -- (going through the library takes a while, so only when it can be a finished one)
            local maybe = titles[Match.normTitle(b.title)]
            for _, isbn in ipairs(b.isbns or {}) do maybe = maybe or isbns[isbn] end
            if maybe then lb = Match.find(b, library) end
        end
        if statusOf(lb) == "finished" then out[b.file] = lb end
    end
    return out
end

--- Bring the record of finished books and the banners up to date.
-- @param state LuaSettings-like store
-- @param books the books looked at; others that are in the record go by their library book
-- @param ops { exists(file), is_open(file), cover(file) -> size of its own cover file or nil,
--   draw(file, record) -> size or nil, uncover(file) }
-- @param opts { banners = true to have them, style = what they look like now, limit = most covers to draw,
--   progress = function(record) -> false to stop drawing }
-- @return { drawn = {files}, removed = {files} }
function Finished.update(state, library, books, ops, opts)
    local records = state:readSetting("finished") or {}
    local links = state:readSetting("links") or {}
    local found = Finished.find(books, library, links)
    local result = { drawn = {}, removed = {} }

    -- a file that was moved took its cover along
    for file, rec in pairs(records) do
        if not ops.exists(file) then
            records[file] = nil
            for _, b in ipairs(rec.cover and books or {}) do
                if not records[b.file] and ops.cover(b.file) == rec.cover then
                    records[b.file] = rec
                    break
                end
            end
        end
    end

    local looked_at, by_id = {}, {}
    for _, b in ipairs(books) do looked_at[b.file] = true end
    for _, lb in ipairs(library) do by_id[lb.id] = lb end
    local over = {}
    for file, rec in pairs(records) do
        if not found[file] and (looked_at[file] or statusOf(by_id[rec.book_id]) ~= "finished") then
            table.insert(over, file)
        end
    end
    for _, file in ipairs(over) do
        if Finished.removeBanner(records[file], file, ops) then table.insert(result.removed, file) end
        records[file] = nil
    end

    for _, b in ipairs(books) do
        local lb = found[b.file]
        if lb then
            local rec = records[b.file] or {}
            records[b.file] = rec
            rec.title, rec.authors = b.title or lb.title, b.authors or lb.author
            rec.book_id, rec.from_reader = lb.id, b.from_reader or nil
        end
    end
    state:saveSetting("finished", records)

    local files = {}
    for file in pairs(records) do table.insert(files, file) end
    table.sort(files)
    for _, file in ipairs(files) do
        local rec = records[file]
        if not opts.banners then
            if Finished.removeBanner(rec, file, ops) then table.insert(result.removed, file) end
        elseif (not rec.cover or rec.style ~= opts.style) and (rec.tries or 0) < Finished.DRAW_TRIES and not ops.is_open(file)
                and #result.drawn < (opts.limit or math.huge)
                and ops.cover(file) == rec.cover then -- (a cover you chose yourself stays)
            if opts.progress and opts.progress(rec) == false then break end
            rec.tries = (rec.tries or 0) + 1
            state:flush() -- before opening the book, in case that goes wrong
            local size = ops.draw(file, rec) -- from the book's own cover, so banners don't add up
            if size then
                rec.cover, rec.style, rec.tries = size, opts.style, nil
                table.insert(result.drawn, file)
            end
        end
    end
    state:flush()
    return result
end

--- Take our banner off a book, unless its cover isn't ours any more.
-- @return true if it was there
function Finished.removeBanner(rec, file, ops)
    local ours = rec.cover ~= nil and ops.cover(file) == rec.cover
    if ours then ops.uncover(file) end
    rec.cover, rec.style, rec.tries = nil, nil, nil
    return ours
end

--- Finished books whose file is still here, by title: { file, title, authors, book_id, from_reader }.
function Finished.list(state, exists)
    local out = {}
    for file, rec in pairs(state:readSetting("finished") or {}) do
        if exists(file) then
            table.insert(out, { file = file, title = rec.title or file:match("[^/]+$"), authors = rec.authors,
                book_id = rec.book_id, from_reader = rec.from_reader })
        end
    end
    table.sort(out, function(a, b)
        local x, y = a.title:lower(), b.title:lower()
        if x ~= y then return x < y end
        return a.file < b.file
    end)
    return out
end

return Finished
