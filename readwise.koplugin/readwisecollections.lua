--[[--
Keeps KOReader collections in step with Readwise: one per location
("Readwise · Later") and, optionally, one per tag ("Readwise · #news") and one for
PDFs and EPUBs ("Readwise · Books").

Only collections this plugin created are changed or removed; their names are
remembered in the plugin settings. Items are in Readwise order, newest saved first.

@module readwise.collections
]]

local logger = require("logger")

local Collections = {
    PREFIX = "Readwise · ",
}
Collections.BOOKS = Collections.PREFIX .. "Books"

local function exists(path)
    local lfs = require("libs/libkoreader-lfs")
    return path and lfs.attributes(path, "mode") == "file"
end

--- The collections we want: name -> list of file paths, newest saved first.
function Collections.wanted(lib, locations, location_names)
    local wanted = {}
    if not lib:get("collections") then return wanted end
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
            if entry.location == loc then table.insert(names, Collections.PREFIX .. location_names[loc]) end
        end
        if lib:get("tag_collections") and entry.tags then
            for _, tag in ipairs(entry.tags) do table.insert(names, Collections.PREFIX .. "#" .. tag) end
        end
        if lib:get("book_collection") and (entry.category == "pdf" or entry.category == "epub") then
            table.insert(names, Collections.BOOKS)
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

    -- list order: after the user's own collections; locations first, then books, then tags A-Z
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
