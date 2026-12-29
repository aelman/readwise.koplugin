--[[--
Keeps KOReader collections in step with Readwise: one per location
("Readwise · Later") and, optionally, one per tag ("Readwise · #news") and one for
PDFs and EPUBs ("Readwise · Books"), plus your own, each with a query.

Only collections this plugin created are changed or removed; their names are
remembered in the plugin settings. Items are in Readwise order, newest saved first.

@module readwise.collections
]]

local logger = require("logger")
local Query = require("readwisequery")

local Collections = {
    PREFIX = "Readwise · ",
}
Collections.BOOKS = Collections.PREFIX .. "Books"

local function exists(path)
    local lfs = require("libs/libkoreader-lfs")
    return path and lfs.attributes(path, "mode") == "file"
end

-- Your own collections: the "custom_collections" setting, a list of { name, query } ----------

local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")) end

local function findCustom(list, name)
    for i, c in ipairs(list) do
        if c.name:lower() == name:lower() then return i end
    end
end

--- Check a name and query.
-- @return { name, query }, or nil and what's wrong
function Collections.checkCustom(name, query, location_names)
    name, query = trim(name), trim(query)
    if name == "" then return nil, "The collection needs a name." end
    if name:sub(1, 1) == "#" then return nil, 'The name can\'t start with "#": that\'s for the tag collections.' end
    local taken = name:lower() == "books"
    for _, n in pairs(location_names) do taken = taken or n:lower() == name:lower() end
    if taken then return nil, string.format('"%s" is the name of one of the plugin\'s own collections.', name) end
    local matcher, err = Query.parse(query)
    if not matcher then return nil, err end
    return { name = name, query = query }
end

--- Add a collection, or replace the one called `old_name` or with the same name.
function Collections.setCustom(lib, custom, old_name)
    local list = {}
    for _, c in ipairs(lib:get("custom_collections") or {}) do table.insert(list, c) end
    local at = old_name and findCustom(list, old_name)
    if at then
        list[at] = custom
        for i = #list, 1, -1 do
            if i ~= at and list[i].name:lower() == custom.name:lower() then table.remove(list, i) end
        end
    else
        list[findCustom(list, custom.name) or #list + 1] = custom
    end
    lib:set("custom_collections", list)
end

function Collections.removeCustom(lib, name)
    local list = {}
    for _, c in ipairs(lib:get("custom_collections") or {}) do
        if c.name ~= name then table.insert(list, c) end
    end
    lib:set("custom_collections", list)
end

--- How many downloaded documents a query matches.
function Collections.count(lib, query)
    local matcher = Query.parse(query)
    local n = 0
    for _, entry in pairs(lib:allDocs()) do
        if matcher and matcher(entry) and exists(entry.file) then n = n + 1 end
    end
    return n
end

Collections.FILENAME = "readwise_collections.txt"

--- Read collections from a text file copied over USB, with a line "name = query" for each.
-- Nothing is added if there's a mistake in it. When read, it's renamed, so that it's read once.
-- @return the number of collections and the path, or false, the path and what's wrong, or nil if
--   there's no file
function Collections.importFile(lib, dirs, location_names)
    for _, dir in ipairs(dirs) do
        local path = dir .. "/" .. Collections.FILENAME
        local fh = io.open(path, "rb")
        if fh then
            local content = (fh:read("*a") or ""):gsub("^\239\187\191", "")
            fh:close()
            local found, number = {}, 0
            for line in (content:gsub("\r\n?", "\n") .. "\n"):gmatch("(.-)\n") do
                number = number + 1
                line = trim(line)
                if line ~= "" and line:sub(1, 1) ~= "#" then
                    local name, query = line:match("^(.-)%s*=%s*(.*)$")
                    if not name then
                        return false, path, string.format("Line %d: write it as name = query.", number)
                    end
                    local custom, err = Collections.checkCustom(name, query, location_names)
                    if not custom then return false, path, string.format("Line %d: %s", number, err) end
                    table.insert(found, custom)
                end
            end
            if #found == 0 then return false, path, "There are no collections in it." end
            if not os.rename(path, (path:gsub("%.txt$", ".imported.txt"))) then
                return false, path, "It couldn't be renamed."
            end
            for _, custom in ipairs(found) do Collections.setCustom(lib, custom) end
            return #found, path
        end
    end
    return nil
end

--- The collections we want: name -> list of file paths, newest saved first.
function Collections.wanted(lib, locations, location_names)
    local wanted = {}
    local automatic = lib:get("collections")
    local customs = {}
    for _, c in ipairs(lib:get("custom_collections") or {}) do
        local matcher = Query.parse(c.query)
        if matcher then table.insert(customs, { name = Collections.PREFIX .. c.name, matches = matcher }) end
    end
    if not automatic and #customs == 0 then return wanted end
    local all = {}
    for _, entry in pairs(lib:allDocs()) do
        if exists(entry.file) then table.insert(all, entry) end
    end
    table.sort(all, function(a, b)
        if (a.saved_at or "") ~= (b.saved_at or "") then return (a.saved_at or "") > (b.saved_at or "") end
        return a.id < b.id
    end)
    for _, entry in ipairs(all) do
        local names = {}
        for _, loc in ipairs(locations) do
            if automatic and entry.location == loc then table.insert(names, Collections.PREFIX .. location_names[loc]) end
        end
        if automatic and lib:get("tag_collections") and entry.tags then
            for _, tag in ipairs(entry.tags) do table.insert(names, Collections.PREFIX .. "#" .. tag) end
        end
        if automatic and lib:get("book_collection") and (entry.category == "pdf" or entry.category == "epub") then
            table.insert(names, Collections.BOOKS)
        end
        for _, c in ipairs(customs) do
            if c.matches(entry) then table.insert(names, c.name) end
        end
        for _, name in ipairs(names) do
            wanted[name] = wanted[name] or {}
            table.insert(wanted[name], entry.file)
        end
    end
    return wanted
end

--- Bring KOReader's collections up to date.
-- @param rc KOReader's ReadCollection module (passed in for testing)
-- @param realpath function(path) -> canonical path (ReadCollection keys items by it)
-- @return true if anything changed, or nil, reason
function Collections.update(lib, rc, locations, location_names, realpath)
    if type(rc) ~= "table" or type(rc.coll) ~= "table" or type(rc.coll_settings) ~= "table"
            or not rc.addCollection or not rc.addItem or not rc.removeCollection or not rc.write then
        return nil, "unsupported" -- KOReader older than 2024.07 has a different collections API
    end
    realpath = realpath or function(p) return p end
    local wanted = Collections.wanted(lib, locations, location_names)
    local managed = lib:get("managed_collections") or {}
    local now_managed = {}
    local changed = false

    -- remove ours that are no longer wanted (e.g. a tag with no documents left)
    for name in pairs(managed) do
        if not wanted[name] and rc.coll[name] then
            rc:removeCollection(name)
            changed = true
        end
    end

    for name, files in pairs(wanted) do
        if rc.coll[name] and not managed[name] then
            -- a collection of the user's own with the same name: leave it alone
            logger.info("Readwise: not touching existing collection", name)
        else
            now_managed[name] = true
            if not rc.coll[name] then
                rc:addCollection(name)
                changed = true
            end
            -- same files in the same order? then nothing to do
            local current = rc.coll[name]
            local same = true
            local count = 0
            for _ in pairs(current) do count = count + 1 end
            if count ~= #files or rc.coll_settings[name].collate then
                same = false
            else
                for i, file in ipairs(files) do
                    local item = current[realpath(file)]
                    if not item or item.order ~= i then same = false break end
                end
            end
            if not same then
                rc.coll_settings[name].collate = nil -- manual order, i.e. ours
                rc.coll[name] = {}
                for _, file in ipairs(files) do rc:addItem(file, name) end
                changed = true
            end
        end
    end

    -- list order: after the user's own collections; locations first, then books,
    -- then those with a query, then tags A-Z
    local base = 0
    for name, settings in pairs(rc.coll_settings) do
        if not now_managed[name] and type(settings.order) == "number" and settings.order > base then
            base = settings.order
        end
    end
    local ordered = {}
    for _, loc in ipairs(locations) do
        local name = Collections.PREFIX .. location_names[loc]
        if now_managed[name] then table.insert(ordered, name) end
    end
    if now_managed[Collections.BOOKS] then table.insert(ordered, Collections.BOOKS) end
    for _, c in ipairs(lib:get("custom_collections") or {}) do
        if now_managed[Collections.PREFIX .. c.name] then table.insert(ordered, Collections.PREFIX .. c.name) end
    end
    local tags = {}
    for name in pairs(now_managed) do
        if name:sub(#Collections.PREFIX + 1, #Collections.PREFIX + 1) == "#" then table.insert(tags, name) end
    end
    table.sort(tags, function(a, b)
        if a:lower() ~= b:lower() then return a:lower() < b:lower() end
        return a < b
    end)
    for _, name in ipairs(tags) do table.insert(ordered, name) end
    for i, name in ipairs(ordered) do
        if rc.coll_settings[name].order ~= base + i then
            rc.coll_settings[name].order = base + i
            changed = true
        end
    end

    lib:set("managed_collections", now_managed)
    if changed then rc:write() end
    return changed
end

return Collections
