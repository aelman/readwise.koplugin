--[[--
Makes sure that only one copy of this plugin runs, and moves it to its new folder.

Up to version 1.15.0 the plugin was called Readwise Books, in readwisebooks.koplugin. Updaters
of those versions only know that folder, so releases also have a copy under the old name, and
that copy renames its folder when it runs for the first time.

main.lua loads this before anything else, so a copy that stands down hasn't loaded any modules
the other one needs. No UI here.

@module books.folder
]]

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Folder = {
    NEW = "bookstoreadwise.koplugin",
    OLD = "readwisebooks.koplugin",
    -- running = folder of the copy that runs in this KOReader process
}

local function exists(path) return lfs.symlinkattributes(path, "mode") ~= nil end
local function isLink(path) return lfs.symlinkattributes(path, "mode") == "link" end

--- Is the plugin in this folder ours? (Another author's plugin has the same old folder name.)
function Folder.isOurs(dir)
    local fh = io.open(dir .. "/main.lua", "rb")
    if not fh then return false end
    local head = fh:read(4096) or ""
    fh:close()
    return head:find("@module koplugin.readwisebooks", 1, true) ~= nil
end

local function isDisabled(name)
    local list = G_reader_settings and G_reader_settings:readSetting("plugins_disabled")
    return type(list) == "table" and list[name:gsub("%.koplugin$", "")] == true
end

--- Rename the old folder, so that KOReader doesn't load it. Nothing is deleted.
-- @return the new path, or nil
local function setAside(dir, rename)
    if isLink(dir) then return nil end
    local base = dir .. ".old"
    local target, n = base, 1
    while exists(target) do
        n = n + 1
        target = base .. n
    end
    local ok, err = rename(dir, target)
    if ok then return target end
    logger.warn("Books to Readwise: couldn't set aside", dir, err)
    return nil
end

--- May the copy in `dir` run? KOReader loads plugins in order of their path, so the new folder
-- comes before the old one.
-- @param rename for tests
-- @return true, or false and why: "running" (another copy does), "old_copy" (an older version is
--   next to it and can't be set aside), "other_plugin" (another author's plugin, which sends the
--   same reading and uses a settings file with the same name)
function Folder.claim(dir, rename)
    if not dir then return true end -- not loaded from a file as usual: leave folders alone
    if Folder.running and Folder.running ~= dir then return false, "running" end
    local parent, name = dir:match("^(.*)/([^/]+)$")
    if name == Folder.NEW then
        local old = parent .. "/" .. Folder.OLD
        if lfs.attributes(old .. "/main.lua", "mode") == "file" and not isDisabled(Folder.OLD) then
            if not Folder.isOurs(old) then return false, "other_plugin" end
            Folder.aside = setAside(old, rename or os.rename)
            -- a copy that has this file stands down by itself
            if not Folder.aside and lfs.attributes(old .. "/booksfolder.lua", "mode") ~= "file" then
                return false, "old_copy"
            end
        end
    end
    Folder.running = dir
    return true
end

--- When this copy runs from the old folder, rename that to the new name. Everything the plugin
-- needs is loaded by then, so it goes on working until KOReader restarts.
-- @param rename for tests
-- @return true if it was renamed
function Folder.switch(rename)
    local dir = Folder.running
    local parent, name = (dir or ""):match("^(.*)/([^/]+)$")
    if name ~= Folder.OLD or Folder.tried or isLink(dir) or not Folder.isOurs(dir) then return false end
    local target = parent .. "/" .. Folder.NEW
    if exists(target) then return false end
    Folder.tried = true -- once each time KOReader runs
    local ok, err = (rename or os.rename)(dir, target)
    if not ok then
        logger.warn("Books to Readwise: couldn't rename", dir, err)
        return false
    end
    return true
end

return Folder
