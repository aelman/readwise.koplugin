--[[--
Matching KOReader books to books in your Readwise Books library: by ISBN when the book's
metadata has one, otherwise by title and author.

@module readwisebooks.match
]]

local Match = {}

--- ISBN-13 for an ISBN-10 or ISBN-13 string (hyphens/spaces allowed); nil if not a valid ISBN.
function Match.isbn13(s)
    if type(s) ~= "string" then return nil end
    local d = s:upper():gsub("[%s%-]", "")
    if #d == 10 and d:match("^%d%d%d%d%d%d%d%d%d[%dX]$") then
        local sum = 0
        for i = 1, 10 do
            local c = d:sub(i, i)
            sum = sum + (11 - i) * (c == "X" and 10 or tonumber(c))
        end
        if sum % 11 ~= 0 then return nil end
        d = "978" .. d:sub(1, 9)
        local s13 = 0
        for i = 1, 12 do s13 = s13 + tonumber(d:sub(i, i)) * (i % 2 == 1 and 1 or 3) end
        return d .. tostring((10 - s13 % 10) % 10)
    end
    if #d == 13 and d:match("^97[89]%d+$") then
        local sum = 0
        for i = 1, 13 do sum = sum + tonumber(d:sub(i, i)) * (i % 2 == 1 and 1 or 3) end
        if sum % 10 == 0 then return d end
    end
    return nil
end

--- All valid ISBNs found in a metadata identifiers string (EPUB: "isbn:978…\nuuid:…").
function Match.isbnsFrom(identifiers)
    local out, seen = {}, {}
    if type(identifiers) ~= "string" then return out end
    for token in identifiers:gmatch("[%dXx%-]+") do
        local i = Match.isbn13(token)
        if i and not seen[i] then seen[i] = true; table.insert(out, i) end
    end
    return out
end

local NUMBERS = { one = 1, two = 2, three = 3, four = 4, five = 5, six = 6, seven = 7, eight = 8, nine = 9,
    ten = 10, eleven = 11, twelve = 12, first = 1, second = 2, third = 3, fourth = 4, fifth = 5, sixth = 6,
    i = 1, ii = 2, iii = 3, iv = 4, v = 5, vi = 6, vii = 7, viii = 8, ix = 9, x = 10, xi = 11, xii = 12 }
local VOLUME_WORDS = { volume = true, vol = true, book = true, part = true, number = true, no = true, episode = true }

--- What normTitle drops: subtitle, "(Book 1)" and so on, as plain lowercase words; "" if none.
function Match.subtitle(t)
    if type(t) ~= "string" then return "" end
    t = t:lower():match("%s*[:%(%[](.*)$") or ""
    t = t:gsub("‘", ""):gsub("’", ""):gsub("'", ""):gsub("&", " and "):gsub("#", " number ")
    return (t:gsub("[^%w\128-\255]+", " "):gsub("^ ", ""):gsub(" $", ""))
end

--- The volume number a subtitle gives ("volume two", "dune chronicles book 1"), or nil.
function Match.volume(subtitle)
    local function number(word) return tonumber(word:match("^%d+$")) or NUMBERS[word] end
    local before, count, only
    for word in subtitle:gmatch("%S+") do
        count, only = (count or 0) + 1, word
        if VOLUME_WORDS[before] and number(word) then return number(word) end
        before = word
    end
    return count == 1 and number(only) or nil
end

--- Compare two titles that normTitle makes the same.
-- @return "same", "likely" (one just says more), "unsure", or "other" (another volume)
function Match.compareSubtitles(a, b)
    local x, y = Match.subtitle(a), Match.subtitle(b)
    if x == y then return "same" end
    local vx, vy = Match.volume(x), Match.volume(y)
    if vx and vy then return vx == vy and "likely" or "other" end
    if x == "" or y == "" then
        -- "Dune (Dune Chronicles, Book 1)" is Dune, but "Saga: Volume One" may not be Saga
        local longer = x == "" and b or a
        return (vx or vy) and not longer:match("^[^:]*[%(%[]") and "unsure" or "likely"
    end
    if vx or vy then return "unsure" end
    local short, long = x, y
    if #short > #long then short, long = long, short end
    return long:sub(1, #short + 1) == short .. " " and "likely" or "unsure"
end

local ARTICLES = { the = true, a = true, an = true }

--- Normalized title: lowercase, no subtitle, no punctuation or leading article.
function Match.normTitle(t)
    if type(t) ~= "string" then return "" end
    t = t:lower():gsub("[‘’]", "'")
    t = t:gsub("%s*[:%(%[].*$", "") -- drop subtitle / "(Book 1)" / "[Edition]"
    t = t:gsub("&", " and "):gsub("[^%w%s\128-\255]", ""):gsub("%s+", " ")
    t = t:gsub("^%s+", ""):gsub("%s+$", "")
    local first, rest = t:match("^(%S+)%s+(.+)$")
    if first and ARTICLES[first] then t = rest end
    return t
end

--- Surnames (last word of each author), lowercase.
function Match.surnames(authors)
    local out = {}
    if type(authors) ~= "string" then return out end
    for name in authors:gmatch("[^,;&\n]+") do
        name = name:gsub("%s+and%s+", ","):lower()
        for part in name:gmatch("[^,]+") do
            local last = part:gsub("%s+$", ""):match("([%w\128-\255'%-]+)$")
            if last and #last > 1 then out[last] = true end
        end
    end
    return out
end

local function sharesAuthor(a, b)
    if not next(a) or not next(b) then return nil end -- unknown
    for k in pairs(a) do if b[k] then return true end end
    return false
end

--- Find `book` ({ title, authors, isbns }) in the Readwise Books `library` (API book objects).
-- Volumes of a series can differ only in the subtitle, so that has to fit too.
-- @return the library book, and how it matched ("isbn" | "title_author" | "title"); or nil, and
--   "unsure" if there's one it could be
function Match.find(book, library)
    local by_isbn = {}
    for _, lb in ipairs(library) do
        local p = lb.product
        local i = type(p) == "table" and Match.isbn13(p.isbn)
        if i then by_isbn[i] = by_isbn[i] or lb end
    end
    for _, i in ipairs(book.isbns or {}) do
        if by_isbn[i] then return by_isbn[i], "isbn" end
    end
    local title = Match.normTitle(book.title)
    if title == "" then return nil end
    local authors = Match.surnames(book.authors)
    -- by whether the author is the same (true) or unknown (nil, here "unknown")
    local found = { [true] = { same = {}, likely = {}, unsure = {}, other = {} },
        unknown = { same = {}, likely = {}, unsure = {}, other = {} } }
    for _, lb in ipairs(library) do
        if lb.status ~= "deleted" then
            local p = type(lb.product) == "table" and lb.product or {}
            local lb_title = lb.title or p.title
            if Match.normTitle(lb_title) == title then
                local shared = sharesAuthor(authors, Match.surnames(lb.author or p.author))
                if shared ~= false then
                    table.insert(found[shared or "unknown"][Match.compareSubtitles(book.title, lb_title)], lb)
                end
            end
        end
    end
    local by_author, by_title = found[true], found.unknown
    if by_author.same[1] then return by_author.same[1], "title_author" end
    if #by_author.likely == 1 then return by_author.likely[1], "title_author" end
    if #by_author.likely == 0 and #by_author.unsure == 0 then
        if #by_title.same == 1 then return by_title.same[1], "title" end
        if #by_title.same == 0 and #by_title.likely == 1 then return by_title.likely[1], "title" end
    end
    if #by_author.likely + #by_author.unsure + #by_title.same + #by_title.likely + #by_title.unsure > 0 then
        return nil, "unsure"
    end
    return nil
end

return Match
