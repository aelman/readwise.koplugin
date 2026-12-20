-- Off-device tests for the Readwise sync engine with stubbed KOReader modules.
local PLUGIN = arg[1]
local TMP = arg[2]
package.path = PLUGIN .. "/?.lua;" .. package.path

local NULL = setmetatable({}, { __tostring = function() return "null" end })

package.preload["logger"] = function()
    local l = {}
    for _, k in ipairs{ "dbg", "info", "warn", "err" } do l[k] = function() end end
    return l
end
package.preload["libs/libkoreader-lfs"] = function()
    return {
        attributes = function(path, what)
            if not path then return nil end
            local p = io.popen('test -d "' .. path .. '" && echo d || (test -f "' .. path .. '" && echo f)')
            local r = p:read("*l"); p:close()
            if r == "d" then return "directory" elseif r == "f" then return "file" end
            return nil
        end,
        mkdir = function(path) return os.execute('mkdir "' .. path .. '"') == 0 or true end,
    }
end
package.preload["datastorage"] = function()
    return { getSettingsDir = function() return TMP end, getDataDir = function() return TMP end }
end
package.preload["luasettings"] = function()
    return { open = function(_, path) return { data = {}, flush = function() end } end }
end
package.preload["rapidjson"] = function() return { null = NULL } end
package.preload["socket.http"] = function() return {} end
package.preload["ltn12"] = function() return {} end
package.preload["socket"] = function() return {} end
package.preload["socketutil"] = function() return {} end

local lib = require("readwiselibrary"):load()
lib:set("directory", TMP .. "/Readwise")

-- Fake API ----------------------------------------------------------------
local server = {
    docs = {
        { id = "01AAAAAAAAAAAAAAAAAAAAAAA1", title = "Inbox article: a/b?", author = "Ann", location = "new",
          category = "article", html_content = "<html><body><p>Hello <b>world</b></p><script>bad()</script><img src='x'></body></html>",
          reading_progress = 0.4, saved_at = "2026-12-01", parent_id = NULL, url = "https://read.readwise.io/x" },
        { id = "01AAAAAAAAAAAAAAAAAAAAAAA2", title = "Later one", location = "later", category = "article",
          html_content = "<p>Later</p>", saved_at = "2026-12-02", parent_id = NULL },
        { id = "01AAAAAAAAAAAAAAAAAAAAAAA3", title = "Archived", location = "archive", category = "article",
          html_content = "<p>A</p>", parent_id = NULL },
        { id = "01AAAAAAAAAAAAAAAAAAAAAAA4", title = "A video", location = "new", category = "video",
          html_content = "", parent_id = NULL },
        { id = "HL1", title = "highlight", location = "new", parent_id = "01AAAAAAAAAAAAAAAAAAAAAAA1" },
    },
    calls = {},
    fail_network = false,
    reject_v3_highlight = false,
}
local api = {}
function api:listDocuments(params, on_page)
    table.insert(server.calls, "list " .. (params.location or "*") .. " " .. tostring(params.updatedAfter))
    if server.fail_network then return false, "network_error" end
    local out = {}
    for _, d in ipairs(server.docs) do
        if (not params.location or d.location == params.location) and (not params.id or d.id == params.id)
                and (not params.updatedAfter or d.updated) then
            table.insert(out, d)
        end
    end
    if on_page and on_page(out, 1) == false then return false, "aborted" end
    local filtered = {}
    for _, d in ipairs(out) do if d.parent_id == NULL then table.insert(filtered, d) end end
    return true, filtered
end
function api:getDocument(id)
    local ok, l = self:listDocuments({ id = id })
    return ok and l[1] and true or false, l[1]
end
function api:updateDocument(id, fields)
    if server.fail_network then return false, "network_error" end
    table.insert(server.calls, "update " .. id .. " " .. (fields.location or "") .. " " .. tostring(fields.reading_progress))
    if id == "GONE" then return false, "http_error", 404 end
    return true, {}, 200
end
function api:createReaderHighlight(parent_id, content, note)
    table.insert(server.calls, "v3hl " .. parent_id .. " [" .. content .. "] " .. tostring(note))
    if server.reject_v3_highlight then return false, "http_error", 400 end
    return true, {}, 201
end
function api:createV2Highlights(hls)
    table.insert(server.calls, "v2hl [" .. hls[1].text .. "] " .. hls[1].highlighted_at)
    return true, {}, 200
end
api.downloadFile = function() return true end

-- Tests -------------------------------------------------------------------
local Sync = require("readwisesync")
local deleted = {}
local sync = Sync:new(lib, api, { delete_file = function(p) table.insert(deleted, p); os.remove(p) end })

local failures = 0
local function check(cond, msg)
    if cond then print("PASS " .. msg) else print("FAIL " .. msg); failures = failures + 1 end
end

-- 1. first sync
local stats, err = sync:syncAll()
check(stats ~= nil, "first sync succeeds " .. tostring(err))
check(stats.downloaded == 2, "downloads inbox + later (got " .. stats.downloaded .. ")")
local e1 = lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA1")
check(e1 and Sync.fileExists(e1.file), "inbox article written")
check(e1.file:find("Inbox article a b", 1, true) ~= nil, "unsafe chars stripped from filename: " .. e1.file)
local html = io.open(e1.file):read("*a")
check(html:find("<b>world</b>", 1, true) and not html:find("script") and not html:find("<img"), "html cleaned")
check(html:find("<title>Inbox article: a/b?</title>", 1, true) ~= nil, "title kept in html")
check(lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA3") == nil, "archive not downloaded by default")
check(lib:getDoc("HL1") == nil, "highlight docs ignored")
check(lib:get("last_sync") ~= nil, "last_sync recorded")

-- 2. progress + highlights queued and flushed
lib:queueUpdate(e1.id, { reading_progress = 0.5 })
lib:queueUpdate(e1.id, { reading_progress = 0.75 })
check(#lib:queue() == 1, "updates for same doc merged")
local anns = {
    { drawer = "lighten", text = "Hello\n  world", note = "nice", datetime = "2026-12-19 10:00:00", pos0 = "/body/p[1]" },
    { text = "bookmark only", datetime = "2026-12-19 10:01:00" },
}
check(sync:queueAnnotations(e1, anns) == 1, "only highlights queued (not bookmarks)")
local sent, ferr = sync:flushQueue()
check(sent == 2 and ferr == nil, "queue flushed: " .. tostring(sent))
check(server.calls[#server.calls] == "v3hl 01AAAAAAAAAAAAAAAAAAAAAAA1 [Hello world] nice", "highlight text normalized, sent to v3: " .. server.calls[#server.calls])
check(sync:queueAnnotations(e1, anns) == 0, "highlight not re-queued after push")

-- 3. v2 fallback
server.reject_v3_highlight = true
anns[3] = { drawer = "lighten", text = "Other", datetime = "2026-12-19 11:00:00", pos0 = "/body/p[2]" }
sync:queueAnnotations(e1, anns)
sync:flushQueue()
check(server.calls[#server.calls]:match("^v2hl %[Other%] 2026%-12%-19T") ~= nil, "falls back to v2: " .. server.calls[#server.calls])

-- 4. offline: queue retained
server.fail_network = true
lib:queueUpdate(e1.id, { location = "archive" })
local s2, e2 = sync:flushQueue()
check(s2 == 0 and e2 == "network_error" and #lib:queue() == 1, "queue kept while offline")
local st, serr = sync:syncAll()
check(st == nil and serr == "network_error", "sync reports offline")
server.fail_network = false

-- 5. 404 updates dropped
lib:queueUpdate("GONE", { location = "archive" })
sync:flushQueue()
check(#lib:queue() == 0, "queue empty after replay (404 dropped)")
check(e1.location == "archive", "local location updated after archive")

-- 6. incremental sync deletes archived local copy, picks up moved doc
server.docs[1].location = "archive"; server.docs[1].updated = true
server.docs[3].location = "later"; server.docs[3].updated = true
local path1 = e1.file
stats = sync:syncAll()
check(stats.removed == 1 and deleted[1] == path1, "archived doc's local copy removed")
check(lib:getDoc(e1.id) == nil, "archived doc forgotten")
check(stats.downloaded == 1 and Sync.fileExists(lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA3").file), "doc moved to Later downloaded")

-- 8. cap: keep only the newest N per location, never trim opened/started docs
lib:set("max_per_location", 2)
local function addLater(id, title)
    table.insert(server.docs, 1, { id = id, title = title, location = "later", category = "article",
        html_content = "<p>" .. title .. "</p>", parent_id = NULL })
end
-- server order is newest first; current Later docs: AAA3 (moved earlier), AAA2
local old2 = lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA2")
local old3 = lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA3")
old3.reading_progress = 0.3 -- started reading: must be kept
addLater("01NEWAAAAAAAAAAAAAAAAAAAA1", "Newer one")
addLater("01NEWAAAAAAAAAAAAAAAAAAAA2", "Newest one")
local used_path = old2.file
local sync2 = Sync:new(lib, api, {
    delete_file = function(p) table.insert(deleted, p); os.remove(p) end,
    is_used = function(p) return false end,
})
stats = sync2:syncAll()
check(stats.downloaded == 2, "cap: two newest downloaded (got " .. stats.downloaded .. ")")
check(stats.trimmed == 1 and not Sync.fileExists(used_path), "cap: older unread copy trimmed (trimmed " .. tostring(stats.trimmed) .. ")")
check(Sync.fileExists(old3.file), "cap: started document kept")
check(lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA2") ~= nil, "cap: trimmed doc still listed for Browse")
-- an opened (has KOReader data) doc is never trimmed
lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA2").file = nil
addLater("01NEWAAAAAAAAAAAAAAAAAAAA3", "Brand new")
local newer1 = lib:getDoc("01NEWAAAAAAAAAAAAAAAAAAAA1").file
local sync3 = Sync:new(lib, api, { delete_file = function(p) os.remove(p) end,
    is_used = function(p) return p == newer1 end })
stats = sync3:syncAll()
check(Sync.fileExists(newer1), "cap: opened document not trimmed")
lib:set("max_per_location", 0)

-- 9. token file import
local tdir1, tdir2 = TMP .. "/usbroot", TMP .. "/kodata"
os.execute('mkdir -p "' .. tdir1 .. '" "' .. tdir2 .. '"')
local function writeTok(dir, s) local f = io.open(dir .. "/readwise_token.txt", "wb"); f:write(s); f:close() end
local function tokExists(dir) local f = io.open(dir .. "/readwise_token.txt") if f then f:close() return true end return false end
local saved_token = lib:get("token")
check(lib:importTokenFile({ tdir1, tdir2 }) == nil, "token: no file -> nothing happens")
writeTok(tdir2, "\239\187\191  Token abcDEF1234567890abcdef1234567890XYZ \r\n")
check(lib:importTokenFile({ tdir1, tdir2 }) == "imported", "token: imported from second folder")
check(lib:get("token") == "abcDEF1234567890abcdef1234567890XYZ", "token: BOM, 'Token ' prefix and whitespace stripped")
check(not tokExists(tdir2), "token: file deleted after import")
writeTok(tdir1, "my token is: oops")
check(lib:importTokenFile({ tdir1, tdir2 }) == "invalid", "token: junk rejected")
check(tokExists(tdir1) and lib:get("token") == "abcDEF1234567890abcdef1234567890XYZ", "token: junk file kept, token unchanged")
os.remove(tdir1 .. "/readwise_token.txt")
lib:set("token", saved_token)

-- 7. misc helpers
check(Sync.toIso("bad") ~= nil, "toIso tolerates bad input")
local Html = require("readwisehtml")
check(#Html.safeName(string.rep("é", 60), 81) <= 81 and Html.safeName(string.rep("é", 60), 81):sub(-2) == "é", "utf8-safe truncation")
check(Html.safeName("...") == "Untitled", "empty title fallback")
check(require("readwiseapi").buildQuery({ location = "new", updatedAfter = "2026-01-01T00:00:00Z", withHtmlContent = true })
    == "?location=new&updatedAfter=2026-01-01T00%3A00%3A00Z&withHtmlContent=true", "query string encoding")

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
