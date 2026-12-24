-- Tests for the updater. Run from KOReader's folder with its luajit (for zip and file functions):
--   cd <KOReader>/koreader && ./luajit <repo>/tests/update_run.lua <repo> <new tmpdir>
dofile("setupkoenv.lua")
local repo, tmp = arg[1], arg[2]
package.path = repo .. "/readwise.koplugin/?.lua;" .. package.path
package.loaded["logger"] = { dbg = function() end, info = function() end, warn = function() end, err = function() end }
package.loaded["device"] = {}
local http = require("socket.http")
local J = require("rapidjson")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local Update = require("readwiseupdate")
local Archiver = require("ffi/archiver")
local sha256 = require("ffi/sha2").sha256

local failed, passed = 0, 0
local function check(cond, name)
    if cond then passed = passed + 1; print("PASS " .. name) else failed = failed + 1; print("FAIL " .. name) end
end
local function read(p) local f = io.open(p, "rb") if not f then return nil end local c = f:read("*a") f:close() return c end
local function write(p, c) util.makePath(p:match("^(.*)/")) local f = assert(io.open(p, "wb")) f:write(c) f:close() end

-- versions
check(Update.isNewer("1.10.0", "1.9.2") and Update.isNewer("v2", "1.9") and Update.isNewer("1.8.0", nil), "version: newer")
check(not Update.isNewer("1.8.0", "1.8.0") and not Update.isNewer("1.8", "1.8.0") and not Update.isNewer("1.7.9", "1.8.0"), "version: not newer")
local repo_versions = Update.installed(repo)
check(#repo_versions == 2 and repo_versions[1].version and repo_versions[1].version == repo_versions[2].version,
    "version: both plugins in the repo have the same one")

-- fake GitHub
local server = {}
http.request = function(r)
    local a = server[r.url]
    if not a then return nil, "refused" end
    if a.body then
        local ok, err = r.sink(a.body)
        if not ok then return nil, err end
    end
    return 1, a.code or 200, a.headers or {}, "x"
end
local function meta(v) return 'return { version = "' .. v .. '" }' end
local function zip(files)
    local path = os.tmpname()
    local w = Archiver.Writer:new{}
    w:open(path, "zip")
    for _, f in ipairs(files) do w:addFileFromMemory(f[1], f[2]) end
    w:close()
    local c = read(path) os.remove(path) return c
end
local good = {
    { "readwise.koplugin/_meta.lua", meta("1.9.0") }, { "readwise.koplugin/main.lua", "return 'new reader'" },
    { "readwise.koplugin/added.lua", "return 1" }, { "readwise.koplugin/sub/icon.svg", "<svg/>" },
    { "readwisebooks.koplugin/_meta.lua", meta("1.9.0") }, { "readwisebooks.koplugin/main.lua", "return 'new books'" },
    { "README.md", "hi" }, { "evil.koplugin/main.lua", "return 0" },
}
local function publish(files, sha)
    local z = zip(files)
    server["https://dl/zip"] = { code = 302, headers = { location = "https://cdn/zip" } }
    server["https://cdn/zip"] = { body = z }
    server[Update.LATEST] = { body = J.encode({ tag_name = "v1.9.0", body = "notes", assets = {
        { name = "other.zip" }, { name = Update.ASSET, browser_download_url = "https://dl/zip", digest = "sha256:" .. (sha or sha256(z)) } } }) }
end
local n = 0
local function install(both) -- a fresh plugins folder with old versions
    n = n + 1
    local dir = tmp .. "/plugins" .. n
    write(dir .. "/readwise.koplugin/_meta.lua", meta("1.8.0")) write(dir .. "/readwise.koplugin/main.lua", "return 'old reader'")
    write(dir .. "/readwise.koplugin/removed.lua", "return 1")
    if both ~= false then
        write(dir .. "/readwisebooks.koplugin/_meta.lua", "return {}") write(dir .. "/readwisebooks.koplugin/main.lua", "return 'old books'")
    end
    write(dir .. "/other.koplugin/main.lua", "return 'other'")
    return dir
end
local function state(dir) return read(dir .. "/readwise.koplugin/main.lua"), read(dir .. "/readwisebooks.koplugin/main.lua") end
local function untouched(dir, name)
    local r, b = state(dir)
    check(r == "return 'old reader'" and b == "return 'old books'" and read(dir .. "/readwise.koplugin/removed.lua")
        and not lfs.attributes(dir .. "/.readwise-update"), name .. ": both plugins unchanged, nothing left behind")
end

-- update both
publish(good)
local rel = Update.latest()
check(rel and rel.version == "1.9.0" and rel.notes == "notes", "latest: release read")
local dir = install()
check(Update.needed(Update.installed(dir), "1.9.0") and Update.needed(Update.installed(dir), "1.8.0"), "needed: also when only one is behind")
check(Update.install(dir, rel) == true, "install: done")
local r, b = state(dir)
check(r == "return 'new reader'" and b == "return 'new books'", "install: both plugins updated")
check(read(dir .. "/readwise.koplugin/sub/icon.svg") == "<svg/>" and not read(dir .. "/readwise.koplugin/removed.lua"), "install: files added and removed")
check(not lfs.attributes(dir .. "/evil.koplugin") and read(dir .. "/other.koplugin/main.lua") == "return 'other'", "install: other plugins left alone")
check(not lfs.attributes(dir .. "/.readwise-update"), "install: cleaned up")
check(not Update.needed(Update.installed(dir), "1.9.0"), "install: now the latest")
dir = install(false)
check(Update.install(dir, rel) == true and not lfs.attributes(dir .. "/readwisebooks.koplugin"), "install: a plugin you don't have isn't added")

-- failures
local function fails(name, want, setup)
    local d = install()
    publish(good)
    local re = Update.latest()
    if setup then setup(d, re) end
    local ok, err = Update.install(d, re)
    check(ok == false and err == want, name .. ": refused (" .. tostring(err) .. ")")
    untouched(d, name)
end
local function with(change) return function(_, re)
    local files = {}
    for _, f in ipairs(good) do table.insert(files, { f[1], f[2] }) end
    change(files)
    local z = zip(files)
    server["https://cdn/zip"].body, re.sha256 = z, sha256(z)
end end
fails("damaged download", "bad_download", function() server["https://cdn/zip"].body = "damaged" end)
fails("connection lost", "network_error", function() server["https://cdn/zip"] = nil end)
fails("not a zip", "bad_package", function(_, re) server["https://cdn/zip"].body, re.sha256 = "junk", sha256("junk") end)
fails("one plugin missing", "bad_package", with(function(f) table.remove(f, 6) end))
fails("broken Lua", "bad_package", with(function(f) f[6][2] = "return (" end))
fails("other version inside", "bad_package", with(function(f) f[5][2] = meta("1.8.0") end))
fails("path outside the plugin", "bad_package", with(function(f) f[3][1] = "readwise.koplugin/../../x.lua" end))
fails("redirect to http", "insecure_url", function() server["https://dl/zip"].headers.location = "http://cdn/zip" end)
fails("too large", "network_error", function() server["https://cdn/zip"].body = ("x"):rep(Update.MAX_BYTES + 1) end)
publish(good, "nothex!")
check(select(2, Update.latest()) == "bad_release", "latest: release without a checksum refused")
server[Update.LATEST] = { code = 403 }
check(select(2, Update.latest()) == "rate_limited", "latest: rate limit")

-- each folder move failing in turn: everything goes back
publish(good)
rel = Update.latest()
for fail_at = 1, 4 do
    local d = install()
    local calls = 0
    local ok, err = Update.replace(d, Update.installed(d), (function()
        write(tmp .. "/p.zip", server["https://cdn/zip"].body)
        return Update.unpack(tmp .. "/p.zip", "1.9.0") end)(), function(from, to)
        calls = calls + 1
        if calls == fail_at then return nil, "disk" end
        return os.rename(from, to)
    end)
    local rr, bb = state(d)
    check(ok == false and err == "write_failed" and rr == "return 'old reader'" and bb == "return 'old books'", "move " .. fail_at .. " fails: both put back")
end
-- development setup
dir = install()
os.rename(dir .. "/readwise.koplugin", dir .. "/elsewhere")
os.execute(string.format("ln -s '%s/elsewhere' '%s/readwise.koplugin'", dir, dir))
check(select(2, Update.install(dir, rel)) == "linked" and read(dir .. "/elsewhere/main.lua") == "return 'old reader'", "links: refused, target unchanged")

print(failed == 0 and "ALL PASSED" or (failed .. " FAILED"))
os.exit(failed == 0 and 0 or 1)
