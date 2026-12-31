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
-- @return the library book, and how it matched ("isbn" | "title_author" | "title"), or nil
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
    local candidates = {}
    for _, lb in ipairs(library) do
        if lb.status ~= "deleted" then
            local p = type(lb.product) == "table" and lb.product or {}
            if Match.normTitle(lb.title or p.title) == title then
                local shared = sharesAuthor(authors, Match.surnames(lb.author or p.author))
                if shared == true then return lb, "title_author" end
                if shared == nil then table.insert(candidates, lb) end
            end
        end
    end
    if #candidates == 1 then return candidates[1], "title" end
    return nil
end

return Match
