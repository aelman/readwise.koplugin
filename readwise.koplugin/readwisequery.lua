--[[--
Queries for custom collections, in the syntax of Readwise's filtered views:

    tag:tech AND tag:news AND location:shortlist
    (tag:ai OR tag:"machine learning") AND tag__not:politics

The API can't run a query, so documents are matched here, by what's known about them on
this device. Terms this can't check are refused rather than ignored. No UI code.

@module readwise.query
]]

local Query = {}

local LOCATIONS = {
    inbox = "new", new = "new", later = "later", shortlist = "shortlist", archive = "archive",
}

local function lower(s) return (tostring(s or ""):lower()) end

local function contains(text, value) return lower(text):find(lower(value), 1, true) ~= nil end

--- For text terms: match(entry, value, exact)
local function textTerm(field)
    return {
        ops = { contains = true, exact = true },
        test = function(entry, value, op)
            if op == "exact" then return entry[field] == value end
            return contains(entry[field], value)
        end,
    }
end

local function numberTerm(get)
    return {
        ops = { gt = true, lt = true, gte = true, lte = true },
        value = function(v)
            local n = tonumber((v:gsub("%%$", "")))
            if not n then return nil, "needs a number" end
            return n
        end,
        test = function(entry, value, op)
            local n = get(entry)
            if not n then return false end
            if op == "gt" then return n > value end
            if op == "lt" then return n < value end
            if op == "gte" then return n >= value end
            if op == "lte" then return n <= value end
            return n == value
        end,
    }
end

local TERMS = {
    tag = {
        ops = { contains = true, exact = true },
        test = function(entry, value, op)
            for _, tag in ipairs(entry.tags or {}) do
                if op == "contains" then
                    if contains(tag, value) then return true end
                elseif op == "exact" then
                    if tag == value then return true end
                elseif lower(tag) == lower(value) then
                    return true
                end
            end
            return false
        end,
    },
    location = {
        ops = {},
        value = function(v)
            local loc = LOCATIONS[lower(v)]
            if not loc then return nil, "must be inbox, later, shortlist or archive" end
            return loc
        end,
        test = function(entry, value) return entry.location == value end,
    },
    type = {
        ops = {},
        value = function(v) return lower(v) end,
        test = function(entry, value) return entry.category == value end,
    },
    title = textTerm("title"),
    author = textTerm("author"),
    domain = {
        ops = { contains = true, exact = true },
        test = function(entry, value, op)
            local host = lower(tostring(entry.source_url or ""):match("^https?://([^/:?#]+)")):gsub("^www%.", "")
            if op == "exact" then return host == lower(value) end
            return contains(host, value)
        end,
    },
    words = numberTerm(function(entry) return entry.word_count end),
    -- in percent, as in Readwise
    progress = numberTerm(function(entry) return (entry.reading_progress or 0) * 100 end),
    has = {
        ops = {},
        value = function(v)
            if lower(v) ~= "tags" then return nil, "only works with tags here" end
            return "tags"
        end,
        test = function(entry) return entry.tags ~= nil and #entry.tags > 0 end,
    },
}
TERMS["in"] = TERMS.location
TERMS.category = TERMS.type

--- Split into "(", ")", "AND", "OR" and terms { name, op, value }.
local function tokenize(text)
    local tokens, pos = {}, 1
    while true do
        pos = text:match("^%s*()", pos)
        if pos > #text then return tokens end
        local char = text:sub(pos, pos)
        if char == "(" or char == ")" then
            table.insert(tokens, char)
            pos = pos + 1
        else
            local name, after = text:match("^([%a_]+)%s*:%s*()", pos)
            if name then
                local value, stop
                if text:sub(after, after) == '"' then
                    value, stop = text:match('^"([^"]*)"()', after)
                    if not value then return nil, 'A closing " is missing.' end
                else
                    value, stop = text:match('^([^%s()"]*)()', after)
                end
                if value == "" then return nil, string.format('"%s:" has no value.', name) end
                table.insert(tokens, { name = name, value = value })
                pos = stop
            else
                local word = text:match('^[^%s()]+', pos)
                local upper = word:upper()
                if upper ~= "AND" and upper ~= "OR" then
                    return nil, string.format('"%s" isn\'t understood. Use terms like tag:news, and quotes around several words: tag:"long reads".', word)
                end
                table.insert(tokens, upper)
                pos = pos + #word
            end
        end
    end
end

local function compileTerm(token)
    local name, op = lower(token.name), nil
    local base, rest = name:match("^(%a[%a_]-)__([%a_]+)$")
    if base then name, op = base, rest end
    local term = TERMS[name]
    if not term then return nil, string.format('"%s" can\'t be used here.', token.name) end
    local negate = op == "not"
    if negate then op = nil end
    if op and not term.ops[op] then return nil, string.format('"%s" can\'t be used here.', token.name) end
    local value = token.value
    if term.value then
        local err
        value, err = term.value(value)
        if value == nil then return nil, string.format('"%s" %s.', token.name, err) end
    end
    return function(entry)
        local res = term.test(entry, value, op)
        if negate then return not res end
        return res
    end
end

--- Read a query. AND goes before OR, unless parentheses say otherwise.
-- @return function(entry) -> bool, or nil and what's wrong with the query
function Query.parse(text)
    -- phones and word processors like to type curly quotes and no-break spaces
    text = tostring(text or ""):gsub("\226\128[\156\157\158]", '"'):gsub("\194\160", " ")
    local tokens, err = tokenize(text)
    if not tokens then return nil, err end
    if #tokens == 0 then return nil, "The query is empty." end
    local at = 1
    local parseOr

    local function parseOne()
        local token = tokens[at]
        if token == "(" then
            at = at + 1
            local inner, ierr = parseOr()
            if not inner then return nil, ierr end
            if tokens[at] ~= ")" then return nil, 'A closing ")" is missing.' end
            at = at + 1
            return inner
        elseif type(token) == "table" then
            at = at + 1
            return compileTerm(token)
        elseif token then
            return nil, string.format('A term is missing before "%s".', token)
        end
        return nil, "The query ends too early."
    end

    local function chain(word, parseNext, combine)
        return function()
            local left, lerr = parseNext()
            if not left then return nil, lerr end
            while tokens[at] == word do
                at = at + 1
                local right, rerr = parseNext()
                if not right then return nil, rerr end
                left = combine(left, right)
            end
            return left
        end
    end
    local parseAnd = chain("AND", parseOne, function(a, b)
        return function(entry) return a(entry) and b(entry) end
    end)
    parseOr = chain("OR", parseAnd, function(a, b)
        return function(entry) return a(entry) or b(entry) end
    end)

    local matcher, perr = parseOr()
    if not matcher then return nil, perr end
    if tokens[at] == ")" then return nil, 'There\'s a ")" too many.' end
    if tokens[at] then return nil, "Put AND or OR between the terms." end
    return matcher
end

--- The query for documents that have all of these tags, in a location (nil = any).
function Query.build(tags, location)
    local parts = {}
    for _, tag in ipairs(tags) do
        table.insert(parts, "tag:" .. (tag:match("^[%w_%-]+$") and tag or '"' .. tag:gsub('"', "") .. '"'))
    end
    if location then table.insert(parts, "location:" .. (location == "new" and "inbox" or location)) end
    return table.concat(parts, " AND ")
end

return Query
