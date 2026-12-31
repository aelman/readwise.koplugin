--[[--
Finds the EPUBs on this device and tells which ones are the same book.
Has no UI code, so it can be tested outside KOReader.

@module readwise.epubs
]]

local lfs = require("libs/libkoreader-lfs")

local Epubs = {}

local ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

local function utf8Char(n)
    if not n then return "" end
    if n < 0x80 then return string.char(n) end
    if n < 0x800 then return string.char(0xC0 + math.floor(n / 64), 0x80 + n % 64) end
    if n < 0x10000 then
        return string.char(0xE0 + math.floor(n / 4096), 0x80 + math.floor(n / 64) % 64, 0x80 + n % 64)
    end
    return string.char(0xF0 + math.floor(n / 262144), 0x80 + math.floor(n / 4096) % 64,
        0x80 + math.floor(n / 64) % 64, 0x80 + n % 64)
end

local function plainText(s)
    s = s:gsub("<[^>]*>", "")
    s = s:gsub("&#[xX](%x+);", function(h) return utf8Char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return utf8Char(tonumber(d)) end)
    s = s:gsub("&(%a+);", ENTITIES)
    return (s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

--- Title and authors ("A, B") in an EPUB's package file.
function Epubs.parseOpf(xml)
    local title, authors
    for tag, value in xml:gmatch("<([%w%-_%.:]+)[^>]*>([^<]*)</") do
        local name = tag:match("([^:]+)$"):lower()
        value = plainText(value)
        if value ~= "" then
            if name == "title" and not title then title = value end
            if name == "creator" then authors = authors and (authors .. ", " .. value) or value end
        end
    end
    return title, authors
end

--- Title and authors of an EPUB file, or nil when it can't be read.
function Epubs.readInfo(file)
    local loaded, Archiver = pcall(require, "ffi/archiver")
    if not loaded or not Archiver.Reader then return nil end
    local reader = Archiver.Reader:new()
    local ok, title, authors = pcall(function()
        if not reader:open(file) then return nil end
        for _ in reader:iterate() do end -- lets extractToMemory find entries by name
        local container = reader:extractToMemory("META-INF/container.xml")
        local opf = container and container:match("<[%w:]*rootfile%s[^>]*full%-path%s*=%s*[\"']([^\"']+)")
        local xml = opf and reader:extractToMemory(plainText(opf))
        if xml then return Epubs.parseOpf(xml) end
    end)
    pcall(reader.close, reader)
    if ok then return title, authors end
end

--- A title or name without case, spaces and punctuation, so that straight and curly quotes or
-- different dashes make no difference.
function Epubs.plain(s)
    return (tostring(s or ""):lower()
        :gsub("\226\128[\128-\191]", "")    -- curly quotes, dashes, ellipsis, special spaces
        :gsub("\194\160", "")               -- no-break space
        :gsub("[^%w\128-\255]", ""))
end

local function surnames(authors)
    local out = {}
    for name in tostring(authors or ""):gsub("%s+and%s+", ","):gmatch("[^,;&\n]+") do
        for word in name:gmatch("%S+") do
            local w = Epubs.plain(word)
            if #w > 2 then out[w] = true end
        end
    end
    return out
end

--- Do these authors have a name in common? Also true when one of them isn't known.
function Epubs.sameAuthor(a, b)
    local x, y = surnames(a), surnames(b)
    if not next(x) or not next(y) then return true end
    for w in pairs(x) do if y[w] then return true end end
    return false
end

--- Are these ({ title, authors }) the same book? Subtitles count, so parts of a series differ.
function Epubs.sameBook(a, b)
    local title = Epubs.plain(a.title)
    return title ~= "" and title == Epubs.plain(b.title) and Epubs.sameAuthor(a.authors, b.authors)
end

local SKIP = { koreader = true, system = true, extensions = true, Android = true, ["$RECYCLE.BIN"] = true }

--- EPUB files in these folders and the ones inside.
-- @param dirs list of folders
-- @param canonical function(path) -> real path (nil if gone)
-- @return list of { file, size, mtime }
function Epubs.find(dirs, canonical)
    local out, seen = {}, {}
    local function scan(dir, depth)
        local real = canonical(dir)
        if not real or seen[real] or depth > 10 then return end
        seen[real] = true
        local ok, iter, state = pcall(lfs.dir, real)
        if not ok then return end
        for name in iter, state do
            if name:sub(1, 1) ~= "." and not name:match("%.sdr$") then
                local path = (real == "/" and "" or real) .. "/" .. name
                if name:lower():match("%.epub$") then
                    if lfs.attributes(path, "mode") == "file" and not seen[path] then
                        seen[path] = true
                        table.insert(out, { file = path, size = lfs.attributes(path, "size"),
                            mtime = lfs.attributes(path, "modification") })
                    end
                elseif not (depth == 0 and SKIP[name]) and not name:match("%.%w%w%w%w?%w?$")
                        and lfs.attributes(path, "mode") == "directory" then
                    scan(path, depth + 1)
                end
            end
        end
    end
    for _, dir in ipairs(dirs) do scan(dir, 0) end
    return out
end

--- Fill in title and authors, reading only files that are new or changed since last time.
-- @param cache { [file] = { size, mtime, title, authors } } from last time
-- @return the new cache
function Epubs.addInfo(list, cache, read)
    local fresh = {}
    for _, e in ipairs(list) do
        local c = cache and cache[e.file]
        if not (c and c.size == e.size and c.mtime == e.mtime) then
            local title, authors = (read or Epubs.readInfo)(e.file)
            c = { size = e.size, mtime = e.mtime, title = title, authors = authors }
        end
        fresh[e.file] = c
        e.title, e.authors = c.title, c.authors
    end
    return fresh
end

--- Group the files that are the same book.
-- @param same_content function(a, b) -> bool, asked only for files of the same size
-- @return list of groups with at least two files
function Epubs.groups(list, same_content)
    local groups = {}
    for _, e in ipairs(list) do
        local home
        for _, g in ipairs(groups) do
            for _, other in ipairs(g) do
                if Epubs.sameBook(e, other)
                        or (e.size and e.size == other.size and same_content and same_content(e, other)) then
                    home = g
                    break
                end
            end
            if home then break end
        end
        if home then table.insert(home, e) else table.insert(groups, { e }) end
    end
    local out = {}
    for _, g in ipairs(groups) do if #g > 1 then table.insert(out, g) end end
    return out
end

--- Put the copy that's best to keep first: the open one, then the one read last, then one with
-- highlights, then your own file rather than the plugin's download.
-- Copies have { open, opened, last_read, highlights, id = the Readwise document it was downloaded for }.
function Epubs.rank(group)
    local function key(e)
        return { e.open and 1 or 0, e.opened and 1 or 0, e.last_read or 0, e.highlights or 0, e.id and 0 or 1 }
    end
    table.sort(group, function(a, b)
        local x, y = key(a), key(b)
        for i = 1, #x do
            if x[i] ~= y[i] then return x[i] > y[i] end
        end
        return a.file < b.file
    end)
    return group
end

return Epubs
