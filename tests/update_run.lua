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
    { "bookstoreadwise.koplugin/_meta.lua", meta("1.9.0") }, { "bookstoreadwise.koplugin/main.lua", "return 'new books'" },
    { "readwisebooks.koplugin/_meta.lua", meta("1.9.0") }, { "readwisebooks.koplugin/main.lua", "return 'copy for old updaters'" },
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
        write(dir .. "/bookstoreadwise.koplugin/_meta.lua", "return {}") write(dir .. "/bookstoreadwise.koplugin/main.lua", "return 'old books'")
    end
    write(dir .. "/other.koplugin/main.lua", "return 'other'")
    return dir
end
local function state(dir) return read(dir .. "/readwise.koplugin/main.lua"), read(dir .. "/bookstoreadwise.koplugin/main.lua") end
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
check(Update.install(dir, rel) == true and not lfs.attributes(dir .. "/bookstoreadwise.koplugin") and not lfs.attributes(dir .. "/readwisebooks.koplugin"), "install: a plugin you don't have isn't added")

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

-- the Books plugin under its old folder name (up to 1.15.0) ------------------------------------
local MARK = "-- @module koplugin.readwisebooks\n"
local NEW, OLD = "/bookstoreadwise.koplugin", "/readwisebooks.koplugin"
local FOREIGN = "return 'another author'"
local function there(path) return lfs.symlinkattributes(path, "mode") ~= nil end
local function installOld(main) -- as install(), with Books in the old folder
    local d = install(false)
    write(d .. OLD .. "/_meta.lua", meta("1.8.0")) write(d .. OLD .. "/main.lua", main or MARK .. "return 'old books'")
    return d
end
publish(good)
rel = Update.latest()
dir = installOld()
local before = Update.installed(dir)
check(#before == 2 and before[1].name == "bookstoreadwise.koplugin" and before[1].old_name == "readwisebooks.koplugin" and before[1].version == "1.8.0", "old name: recognized as ours")
check(Update.install(dir, rel) == true and read(dir .. NEW .. "/main.lua") == "return 'new books'" and not there(dir .. OLD)
    and read(dir .. "/readwise.koplugin/main.lua") == "return 'new reader'" and not there(dir .. "/.readwise-update"), "old name: updated and moved to the new folder")
local off = { readwisebooks = true, other = true }
Update.carryDisabled(before, off)
check(off.bookstoreadwise and off.readwisebooks == nil and off.other, "old name: a plugin that's off stays off")
off = { other = true }
Update.carryDisabled(before, off) Update.carryDisabled(before, nil)
check(off.bookstoreadwise == nil, "old name: and one that's on stays on")
dir = installOld(FOREIGN)
check(#Update.installed(dir) == 1 and Update.install(dir, rel) == true and read(dir .. OLD .. "/main.lua") == FOREIGN and not there(dir .. NEW), "old name: another author's plugin left alone")
dir = install()
write(dir .. OLD .. "/main.lua", FOREIGN)
check(Update.install(dir, rel) == true and read(dir .. OLD .. "/main.lua") == FOREIGN and select(2, state(dir)) == "return 'new books'", "old name: also next to ours")
for fail_at = 1, 4 do
    local d = installOld()
    write(tmp .. "/p.zip", server["https://cdn/zip"].body)
    local calls = 0
    local ok, err = Update.replace(d, Update.installed(d), Update.unpack(tmp .. "/p.zip", "1.9.0"), function(from, to)
        calls = calls + 1
        if calls == fail_at then return nil, "disk" end
        return os.rename(from, to)
    end)
    check(ok == false and err == "write_failed" and read(d .. OLD .. "/main.lua") == MARK .. "return 'old books'" and not there(d .. NEW)
        and read(d .. "/readwise.koplugin/main.lua") == "return 'old reader'", "old name, move " .. fail_at .. " fails: both put back")
end
dir = installOld()
os.execute("mkdir -p '" .. dir .. "/.readwise-update/old' && mv '" .. dir .. OLD .. "' '" .. dir .. "/.readwise-update/old/'")
check(select(2, Update.install(dir, rel)) == "restore_failed" and there(dir .. "/.readwise-update/old" .. OLD), "old name: the only copy in the work folder is kept")

-- the real package, installed by the updater of 1.15.0
local package_zip = tmp .. "/package.zip"
check(os.execute("'" .. repo .. "/tools/package.sh' '" .. package_zip .. "' >/dev/null") == 0, "package: built")
local version = Update.installed(repo)[1].version
local function publishPackage()
    local z = read(package_zip)
    server["https://cdn/zip"] = { body = z }
    server[Update.LATEST] = { body = J.encode({ tag_name = "v" .. version, body = "", assets = {
        { name = Update.ASSET, browser_download_url = "https://cdn/zip", digest = "sha256:" .. sha256(z) } } }) }
end
publishPackage()
local Old = dofile(repo .. "/tests/fixtures/readwiseupdate-1.15.0.lua")
dir = installOld()
check(Old.install(dir, Old.latest()) == true and there(dir .. OLD .. "/booksfolder.lua") and not there(dir .. NEW)
    and Update.installed(dir)[1].version == version, "from 1.15.0: installed in the old folder")
local same = os.execute(string.format("diff -r '%s' '%s' >/dev/null", dir .. OLD, repo .. NEW)) == 0
check(same, "from 1.15.0: a complete copy")
local from_old = dir
dir = installOld()
check(Update.install(dir, Update.latest()) == true and there(dir .. NEW .. "/booksfolder.lua") and not there(dir .. OLD), "package: with the new updater, only the new folder")

-- which copy runs, and the move to the new folder
local settings = {}
G_reader_settings = { readSetting = function(_, k) return settings[k] end }
local function folder(d) return dofile((d or repo) .. NEW .. "/booksfolder.lua") end -- as when KOReader starts
local function noRename() return nil, "read-only" end
local F = dofile(from_old .. OLD .. "/booksfolder.lua")
check(F.claim(from_old .. OLD) and F.switch() and there(from_old .. NEW .. "/main.lua") and not there(from_old .. OLD), "switch: folder renamed")
check(F.switch() == false, "switch: once")
F = folder(from_old)
check(F.claim(from_old .. NEW) and F.switch() == false and F.aside == nil, "switch: nothing to do after a restart")
dir = installOld()
F = folder()
check(F.claim(dir .. OLD) and F.switch(noRename) == false and there(dir .. OLD) and not there(dir .. NEW), "switch: goes on in the old folder when renaming fails")
F = folder()
check(F.claim(dir .. OLD) and F.switch() == true, "switch: tried again the next time")
dir = installOld()
write(dir .. NEW .. "/main.lua", "x")
F = folder()
check(F.claim(dir .. OLD) and F.switch() == false and read(dir .. NEW .. "/main.lua") == "x", "switch: never over another folder")
dir = installOld()
os.execute(string.format("mv '%s' '%s/elsewhere' && ln -s '%s/elsewhere' '%s'", dir .. OLD, dir, dir, dir .. OLD))
F = folder()
check(F.claim(dir .. OLD) and F.switch() == false and there(dir .. OLD), "switch: not for a link")
dir = installOld(FOREIGN)
F = folder()
F.claim(dir .. OLD)
check(F.switch() == false and there(dir .. OLD), "switch: only our own plugin")

local function both(old_main, with_folder)
    local d = installOld(old_main)
    write(d .. NEW .. "/main.lua", MARK .. "return 'new books'")
    if with_folder then write(d .. OLD .. "/booksfolder.lua", "return {}") end
    return d, folder()
end
dir, F = both()
check(F.claim(dir .. NEW) and F.aside == dir .. OLD .. ".old" and not there(dir .. OLD) and read(F.aside .. "/main.lua"):find("old books"), "both: 1.15.0 set aside, not deleted")
check(select(2, F.claim(dir .. OLD)) == "running", "both: only one runs")
dir, F = both()
write(dir .. OLD .. ".old/main.lua", "earlier")
check(F.claim(dir .. NEW) and F.aside == dir .. OLD .. ".old2" and read(dir .. OLD .. ".old/main.lua") == "earlier", "both: an earlier one isn't overwritten")
dir, F = both()
local may, why = F.claim(dir .. NEW, noRename)
check(may == false and why == "old_copy" and F.running == nil and there(dir .. OLD), "both: 1.15.0 can't be set aside, so the new one doesn't run")
dir, F = both(nil, true)
check(F.claim(dir .. NEW, noRename) and select(2, F.claim(dir .. OLD)) == "running", "both: a newer copy stands down by itself")
dir, F = both()
settings.plugins_disabled = { readwisebooks = true }
check(F.claim(dir .. NEW) and F.aside == nil and there(dir .. OLD), "both: one that's turned off stays where it is")
settings.plugins_disabled = nil
dir, F = both(FOREIGN)
may, why = F.claim(dir .. NEW)
check(may == false and why == "other_plugin" and read(dir .. OLD .. "/main.lua") == FOREIGN, "another author's plugin: not touched, and ours doesn't send too")
settings.plugins_disabled = { readwisebooks = true }
check(folder().claim(dir .. NEW) == true and there(dir .. OLD), "another author's plugin: ours runs when that one is off")

print(failed == 0 and "ALL PASSED" or (failed .. " FAILED"))
os.exit(failed == 0 and 0 or 1)
