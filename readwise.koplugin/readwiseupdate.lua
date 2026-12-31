--[[--
Updates the plugins of this repository (Readwise Reader and Books to Readwise) to the latest
GitHub release. No UI here.

Everything is downloaded, checked and unpacked next to the plugins first; then the plugin
folders are swapped, and put back if anything goes wrong.

@module readwise.update
]]

local ffiutil = require("ffi/util")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")
local util = require("util")

local Update = {}

Update.LATEST = "https://api.github.com/repos/aelman/readwise.koplugin/releases/latest"
Update.ASSET = "readwise-koplugin.zip"
-- the Reader plugin (which runs the update) last
Update.PLUGINS = { "bookstoreadwise.koplugin", "readwise.koplugin" }
-- what a plugin's folder was called before (up to 1.15.0)
Update.OLD_NAMES = { ["bookstoreadwise.koplugin"] = "readwisebooks.koplugin" }
Update.MAX_BYTES = 5 * 1024 * 1024
Update.WORK_DIR = ".readwise-update"

--- "v1.10.0" > "1.9.2"
function Update.isNewer(a, b)
    local function parts(v)
        local t = {}
        for n in tostring(v or ""):gmatch("%d+") do table.insert(t, tonumber(n)) end
        return t
    end
    local x, y = parts(a), parts(b)
    for i = 1, math.max(#x, #y) do
        if (x[i] or 0) ~= (y[i] or 0) then return (x[i] or 0) > (y[i] or 0) end
    end
    return false
end

local function versionIn(meta) return meta and meta:match('version%s*=%s*"([%d%.]+)"') end

--- Is the plugin in this folder our Books plugin? Another author's has the same old folder name.
local function isOurBooks(dir)
    local fh = io.open(dir .. "/main.lua", "rb")
    if not fh then return false end
    local head = fh:read(4096) or ""
    fh:close()
    return head:find("@module koplugin.readwisebooks", 1, true) ~= nil
end

--- The installed plugins: { { name, dir, version (nil before 1.8.0), link = true if it's a symlink,
-- old_name = its folder's name, if that's still the old one } }. An update moves it to the new name.
function Update.installed(plugins_dir)
    local out = {}
    for _, name in ipairs(Update.PLUGINS) do
        local dir, old_name = plugins_dir .. "/" .. name, Update.OLD_NAMES[name]
        if old_name and not lfs.symlinkattributes(dir, "mode") and isOurBooks(plugins_dir .. "/" .. old_name) then
            dir = plugins_dir .. "/" .. old_name
        else
            old_name = nil
        end
        if lfs.attributes(dir, "mode") == "directory" then
            local fh = io.open(dir .. "/_meta.lua", "rb")
            local meta = fh and fh:read("*a")
            if fh then fh:close() end
            table.insert(out, { name = name, dir = dir, version = versionIn(meta), old_name = old_name,
                link = lfs.symlinkattributes(dir, "mode") == "link" or nil })
        end
    end
    return out
end

--- GET over verified HTTPS, following redirects. Returns the body, or nil and an error.
function Update.get(url)
    for _ = 1, 5 do
        if not url:match("^https://") then return nil, "insecure_url" end
        local parts, size = {}, 0
        local ca = "data/ca-bundle.crt" -- in KOReader's folder
        if lfs.attributes(ca, "mode") ~= "file" then ca = nil end
        socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        local code, headers, status = socket.skip(1, http.request{
            url = url, method = "GET", redirect = false,
            headers = { ["User-Agent"] = "KOReader-Readwise-Plugin", ["Accept"] = "*/*" },
            verify = ca and "peer" or nil, cafile = ca,
            sink = function(chunk)
                if chunk then
                    size = size + #chunk
                    if size > Update.MAX_BYTES then return nil, "too large" end
                    table.insert(parts, chunk)
                end
                return 1
            end,
        })
        socketutil:reset_timeout()
        if headers == nil then
            logger.warn("Readwise update: network error", status or code)
            return nil, "network_error"
        end
        if code >= 300 and code < 400 and headers.location then
            url = headers.location
        elseif code == 200 then
            return table.concat(parts)
        else
            logger.warn("Readwise update: HTTP", code)
            return nil, (code == 403 or code == 429) and "rate_limited" or "http_error"
        end
    end
    return nil, "http_error"
end

--- The latest release: { version, notes, url, sha256, size }, or nil and an error.
function Update.latest()
    local body, err = Update.get(Update.LATEST)
    if not body then return nil, err end
    local ok, rel = pcall(rapidjson.decode, body)
    if not ok or type(rel) ~= "table" or type(rel.tag_name) ~= "string" then return nil, "bad_release" end
    for _, asset in ipairs(type(rel.assets) == "table" and rel.assets or {}) do
        if asset.name == Update.ASSET then
            local sha256 = type(asset.digest) == "string" and asset.digest:match("^sha256:(%x+)$")
            if not sha256 then return nil, "bad_release" end
            return { version = rel.tag_name:gsub("^v", ""), notes = type(rel.body) == "string" and rel.body or "",
                url = asset.browser_download_url, sha256 = sha256:lower(), size = asset.size }
        end
    end
    return nil, "bad_release"
end

--- Whether any installed plugin is older than `version`.
function Update.needed(installed, version)
    for _, p in ipairs(installed) do
        if Update.isNewer(version, p.version) then return true end
    end
    return false
end

--- Unpack and check the zip's plugin files: { [plugin name] = { [relative path] = content } }
function Update.unpack(zip_path, version)
    local has_archiver, Archiver = pcall(require, "ffi/archiver")
    if not has_archiver then return nil, "old_koreader" end
    local wanted, out = {}, {}
    for _, name in ipairs(Update.PLUGINS) do wanted[name] = true end
    local reader = Archiver.Reader:new()
    if not reader:open(zip_path) then return nil, "bad_package" end
    local total = 0
    for entry in reader:iterate() do
        local name, rel = entry.path:match("^([^/]+)/(.+)$")
        if name and wanted[name] and entry.mode == "file" then
            local safe = rel:match("^[%w_%-%./]+$") and not ("/" .. rel .. "/"):find("/%.*/")
            local content = safe and reader:extractToMemory(entry.index)
            total = total + (content and #content or 0)
            if not content or total > Update.MAX_BYTES
                    or (rel:match("%.lua$") and not loadstring(content, "=" .. rel)) then
                reader:close()
                return nil, "bad_package"
            end
            out[name] = out[name] or {}
            out[name][rel] = content
        end
    end
    reader:close()
    for _, name in ipairs(Update.PLUGINS) do
        local files = out[name]
        if not files or not files["main.lua"] or versionIn(files["_meta.lua"]) ~= version then
            return nil, "bad_package"
        end
    end
    return out
end

local function writeFile(path, content)
    local fh = io.open(path, "wb")
    if not fh then return false end
    local ok = fh:write(content)
    if ok then pcall(ffiutil.fsyncOpenedFile, fh) end
    return fh:close() and ok and true or false
end

--- Replace the installed plugins with the files from `packages`: all of them or none.
-- @param rename for tests
function Update.replace(plugins_dir, installed, packages, rename)
    rename = rename or os.rename
    local work = plugins_dir .. "/" .. Update.WORK_DIR
    for _, p in ipairs(installed) do
        for rel, content in pairs(packages[p.name]) do
            local path = work .. "/new/" .. p.name .. "/" .. rel
            util.makePath(path:match("^(.*)/"))
            if not writeFile(path, content) then return false, "write_failed" end
        end
    end
    util.makePath(work .. "/old")
    local moved = {}
    local function undo()
        for i = #moved, 1, -1 do
            local p = moved[i]
            local new_dir = plugins_dir .. "/" .. p.name
            if lfs.attributes(new_dir, "mode") then rename(new_dir, work .. "/new/" .. p.name) end
            if not rename(work .. "/old/" .. (p.old_name or p.name), p.dir) then
                logger.err("Readwise update: could not put back", p.dir)
                return "restore_failed"
            end
        end
        return "write_failed"
    end
    for _, p in ipairs(installed) do
        if not rename(p.dir, work .. "/old/" .. (p.old_name or p.name)) then return false, undo() end
        table.insert(moved, p)
        if not rename(work .. "/new/" .. p.name, plugins_dir .. "/" .. p.name) then return false, undo() end
    end
    pcall(ffiutil.fsyncDirectory, plugins_dir)
    return true
end

--- KOReader remembers plugins you turned off by their folder's name: keep a plugin off when an
-- update moved it to a new one.
-- @param installed from before the update
-- @param disabled KOReader's plugins_disabled setting (changed in place), or nil
function Update.carryDisabled(installed, disabled)
    if type(disabled) ~= "table" then return end
    for _, p in ipairs(installed) do
        local old = p.old_name and p.old_name:gsub("%.koplugin$", "")
        if old and disabled[old] then
            disabled[p.name:gsub("%.koplugin$", "")] = true
            disabled[old] = nil
        end
    end
end

--- Download and install `release` for all installed plugins.
-- @param progress optional function(text)
-- @return true, or false and an error
function Update.install(plugins_dir, release, progress)
    progress = progress or function() end
    local installed = Update.installed(plugins_dir)
    if #installed == 0 then return false, "write_failed" end
    for _, p in ipairs(installed) do
        if p.link then return false, "linked" end
    end
    local work = plugins_dir .. "/" .. Update.WORK_DIR
    if lfs.attributes(work, "mode") then
        -- a plugin is only missing from its place if an earlier update couldn't put it back
        local there = {}
        for _, p in ipairs(installed) do there[p.name] = true end
        for _, name in ipairs(Update.PLUGINS) do
            local old_name = Update.OLD_NAMES[name]
            if not there[name] and (lfs.attributes(work .. "/old/" .. name, "mode")
                    or old_name and lfs.attributes(work .. "/old/" .. old_name, "mode")) then
                return false, "restore_failed"
            end
        end
        ffiutil.purgeDir(work)
    end

    progress("download")
    local zip, err = Update.get(release.url)
    if not zip then return false, err end
    if require("ffi/sha2").sha256(zip) ~= release.sha256 then return false, "bad_download" end
    progress("install")
    util.makePath(work)
    local zip_path = work .. "/" .. Update.ASSET
    local ok
    if writeFile(zip_path, zip) then
        local packages
        packages, err = Update.unpack(zip_path, release.version)
        if packages then
            ok, err = Update.replace(plugins_dir, installed, packages)
        end
    else
        err = "write_failed"
    end
    -- when a plugin couldn't be put back, its only copy is in here
    if err ~= "restore_failed" then ffiutil.purgeDir(work) end
    return ok or false, err
end

return Update
