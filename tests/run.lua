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
        rmdir = function(path) return os.execute('rmdir "' .. path .. '"') == 0 or true end,
        dir = function(path)
            local p = io.popen('ls -a "' .. path .. '"')
            local names = {}
            for line in p:lines() do names[#names + 1] = line end
            p:close()
            local i = 0
            return function() i = i + 1 return names[i] end
        end,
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
function api:getProgress(id)
    if server.fail_network then return nil end
    server.looked_up = (server.looked_up or 0) + 1
    return (server.progress or {})[id]
end
function api:listDocuments(params, on_page)
    table.insert(server.calls, "list " .. (params.location or "*") .. " " .. tostring(params.updatedAfter))
    if server.fail_network then return false, "network_error" end
    local out = {}
    for _, d in ipairs(server.docs) do
        if (not params.location or d.location == params.location) and (not params.id or d.id == params.id)
                and (not params.category or d.category == params.category)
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
function api:saveUrl(url)
    if server.fail_network then return false, "network_error" end
    table.insert(server.calls, "save " .. url)
    if server.save_code then return false, "http_error", server.save_code end
    return true, { id = server.save_id or "NEW" }, server.save_exists and 200 or 201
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
function api:listFinishedUploads()
    table.insert(server.calls, "finished")
    if server.fail_books then return false, "http_error" end
    return true, server.finished or {}
end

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

-- 10. images
local Images = require("readwiseimages")
local function png(w, h) -- just enough of a PNG for sniffing
    local function be32(n) return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) end
    return "\137PNG\r\n\26\n" .. be32(13) .. "IHDR" .. be32(w) .. be32(h) .. string.rep("x", 100)
end
local function jpg(w, h)
    return "\255\216" .. "\255\224\0\16" .. string.rep("j", 14) .. "\255\192\0\17\8" .. string.char(math.floor(h / 256), h % 256, math.floor(w / 256), w % 256) .. string.rep("z", 50)
end
local gif1 = "GIF89a\1\0\1\0" .. string.rep("g", 20)
local webpx = "RIFF\0\0\0\0WEBPVP8X\10\0\0\0\0\0\0\0" .. string.char(0x1F, 0x03, 0, 0x57, 0x02, 0) .. string.rep("w", 20) -- 800x600

check(select(1, Images.sniff(png(640, 480))) == "png" and select(2, Images.sniff(png(640, 480))) == 640, "sniff png size")
local e, w, h = Images.sniff(jpg(1200, 800)); check(e == "jpg" and w == 1200 and h == 800, "sniff jpeg size " .. tostring(w) .. "x" .. tostring(h))
e, w, h = Images.sniff(gif1); check(e == "gif" and w == 1 and h == 1, "sniff gif size")
e, w, h = Images.sniff(webpx); check(e == "webp" and w == 800 and h == 600, "sniff webp size " .. tostring(w) .. "x" .. tostring(h))
check(Images.sniff("<html>not an image</html>") == nil, "sniff rejects html")
check(Images.pickUrl(' src="https://a.com/x.jpg?a=1&amp;b=2"') == "https://a.com/x.jpg?a=1&b=2", "pickUrl decodes entities")
check(Images.pickUrl(' src="data:image/gif;base64,AAA" data-src="//cdn.com/y.png"') == "https://cdn.com/y.png", "pickUrl lazy-load data-src")
check(Images.pickUrl(" srcset='https://c.com/s.jpg 400w, https://c.com/m.jpg 1200w, https://c.com/l.jpg 3000w'") == "https://c.com/m.jpg", "pickUrl srcset largest <= 1600w")
check(Images.pickUrl(' src="x.jpg"') == nil, "pickUrl ignores relative URLs")

local remote = {
    ["https://img.com/big.png"] = png(1000, 700),
    ["https://img.com/pixel.gif"] = gif1,
    ["https://img.com/photo.jpg"] = jpg(1600, 1000),
    ["https://img.com/huge.jpg"] = jpg(6000, 4000),
    ["https://img.com/page.html"] = "<html><body>nope</body></html>",
}
local fetched = {}
api.fetchBytes = function(url, max)
    fetched[#fetched + 1] = url
    local d = remote[url]
    if d and #d > max then return nil, "too_big" end
    return d, d and nil or "http_404"
end
local idir = TMP .. "/imgtest"
os.execute('rm -rf "' .. idir .. '"; mkdir -p "' .. idir .. '"')
local function writeFile(path, data) local f = io.open(path, "wb"); f:write(data); f:close(); return true end
local out, st = Images.localize(table.concat({
    '<p>a</p><img src="https://img.com/big.png" alt="A &quot;chart&quot;">',
    '<img src="https://img.com/big.png">',                    -- same image again
    '<img src="https://img.com/pixel.gif">',                  -- tracking pixel
    '<img src="https://img.com/icon.png" width="32" height="32">', -- icon by attribute, not fetched
    '<img src="https://img.com/huge.jpg">',                   -- too many pixels
    '<img src="https://img.com/missing.jpg">',                -- 404
    '<img src="https://img.com/page.html">',                  -- not an image
    '<picture><source srcset="https://img.com/s.webp"><img src="https://img.com/photo.jpg"></picture>',
}), { dir = idir, rel = ".images/X/", fetch = api.fetchBytes, write = writeFile })
check(st.saved == 2, "localize: 2 images saved (got " .. st.saved .. ")")
check(select(2, out:gsub('<img src="%.images/X/1%.png"', "")) == 2, "localize: duplicate image reuses one file")
check(out:find('alt="A &quot;chart&quot;"', 1, true) ~= nil, "localize: alt text kept")
check(out:find('src=".images/X/2.jpg"', 1, true) ~= nil and not out:find("<source"), "localize: <picture> reduced to its <img>")
check(not out:find("img.com"), "localize: no remote URLs left")
local icon_fetched = false
for _, u in ipairs(fetched) do if u:find("icon") then icon_fetched = true end end
check(not icon_fetched, "localize: small icons skipped without downloading")
check(io.open(idir .. "/1.png") ~= nil and io.open(idir .. "/3.gif") == nil, "localize: files written, pixel not saved")
-- per-article size cap
local save_total = Images.MAX_TOTAL
Images.MAX_TOTAL = #png(1000, 700) + 10
out, st = Images.localize('<img src="https://img.com/big.png"><img src="https://img.com/photo.jpg">',
    { dir = idir, rel = "r/", fetch = api.fetchBytes, write = writeFile })
check(st.saved == 1, "localize: stops at the per-article size limit")
Images.MAX_TOTAL = save_total

-- images through a sync: article gets them, email doesn't (default), removal deletes the folder
lib:set("max_per_location", 0)
lib:set("last_sync", nil)
table.insert(server.docs, { id = "01IMGAAAAAAAAAAAAAAAAAAAA1", title = "Pictures", location = "new", category = "article",
    html_content = '<p>x</p><img src="https://img.com/photo.jpg">', saved_at = "2026-12-10", parent_id = NULL,
    tags = { news = { name = "news", type = "manual" }, ai = { name = "AI", type = "manual" } } })
table.insert(server.docs, { id = "01IMGAAAAAAAAAAAAAAAAAAAA2", title = "Newsletter", location = "new", category = "email",
    html_content = '<p>x</p><img src="https://img.com/photo.jpg">', saved_at = "2026-12-11", parent_id = NULL,
    tags = { news = { name = "news", type = "manual" } } })
fetched = {}
local isync = Sync:new(lib, api, { delete_file = function(p) os.remove(p) end })
stats = isync:syncAll()
local pic = lib:getDoc("01IMGAAAAAAAAAAAAAAAAAAAA1")
local pic_html = io.open(pic.file):read("*a")
local base = lib:getDirectory()
check(pic_html:find('src=".images/01IMGAAAAAAAAAAAAAAAAAAAA1/1.jpg"', 1, true) and io.open(base .. "/Inbox/.images/01IMGAAAAAAAAAAAAAAAAAAAA1/1.jpg") ~= nil,
    "sync: article image saved and linked")
local nl = lib:getDoc("01IMGAAAAAAAAAAAAAAAAAAAA2")
check(not io.open(nl.file):read("*a"):find("<img") and #fetched == 1, "sync: email images not downloaded by default")
check(pic.tags and pic.tags[1] == "AI" and pic.tags[2] == "news", "sync: tag names stored")
-- back-fill: an article written without images gets them on the next sync if not opened
local later = lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA2")
check(later.images == 1, "sync: articles written with images flag")
server.docs[2].html_content = '<p>Later</p><img src="https://img.com/big.png">'
pic.images = 0
nl.images = 0 -- email: images not wanted, so no rewrite
local before = io.open(pic.file):read("*a")
lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA2").images = 0
local opened_path = later.file
lib:set("max_per_location", 50) -- with a cap, every sync lists the newest documents with content
stats = Sync:new(lib, api, { delete_file = function(p) os.remove(p) end,
    is_used = function(p) return p == opened_path end }):syncAll()
check(stats.images == 1, "backfill: one article rewritten (got " .. tostring(stats.images) .. ")")
check(lib:getDoc("01AAAAAAAAAAAAAAAAAAAAAAA2").images == 0, "backfill: opened article left alone")
check(pic.images == 1 and pic.file and io.open(pic.file):read("*a") == before, "backfill: same file name and content")
-- an older article outside the newest N (kept because it was started) is fetched on its own
table.insert(server.docs, { id = "01OLDAAAAAAAAAAAAAAAAAAAA1", title = "Old started", location = "new", category = "article",
    html_content = "<p>old</p>", saved_at = "2026-01-01", reading_progress = 0.5, parent_id = NULL })
Sync:new(lib, api, { delete_file = function(p) os.remove(p) end }):syncAll() -- downloads it (no images in it yet)
local oldpic = lib:getDoc("01OLDAAAAAAAAAAAAAAAAAAAA1")
server.docs[#server.docs].html_content = '<p>old</p><img src="https://img.com/photo.jpg">'
oldpic.images = 0
lib:set("max_per_location", 1)
local got = {}
local real_get = api.getDocument
api.getDocument = function(self, id) got[id] = true return real_get(self, id) end
stats = Sync:new(lib, api, { delete_file = function(p) os.remove(p) end }):syncAll()
api.getDocument = real_get
check(got["01OLDAAAAAAAAAAAAAAAAAAAA1"] and oldpic.images == 1
    and io.open(oldpic.file):read("*a"):find(".images/01OLDAAAAAAAAAAAAAAAAAAAA1/1.jpg", 1, true) ~= nil,
    "backfill: older started article fetched individually")
lib:set("max_per_location", 50)
isync:removeLocal(pic)
check(io.open(base .. "/Inbox/.images/01IMGAAAAAAAAAAAAAAAAAAAA1/1.jpg") == nil and pic.file == nil, "removeLocal deletes images too")

-- 10b. covers
remote["https://img.com/cover.jpg"] = jpg(1200, 630)
remote["https://img.com/tiny.png"] = png(120, 80)
local covers = {}
local last_info
local cover_answer = "set"
local csync = Sync:new(lib, api, { delete_file = function(p) os.remove(p) end,
    set_cover = function(path, data, ext, info)
        covers[path] = ext or "placeholder"; last_info = info; return cover_answer, 1000
    end })
local function addDoc(id, title, extra)
    local d = { id = id, title = title, location = "new", category = "article", html_content = "<p>" .. title .. "</p>",
        saved_at = "2026-12-15", parent_id = NULL, image_url = NULL }
    for k, v in pairs(extra or {}) do d[k] = v end
    table.insert(server.docs, d)
end
addDoc("01CVRAAAAAAAAAAAAAAAAAAAA1", "With cover", { image_url = "https://img.com/cover.jpg" })
addDoc("01CVRAAAAAAAAAAAAAAAAAAAA2", "Tiny cover", { image_url = "https://img.com/tiny.png" })
addDoc("01CVRAAAAAAAAAAAAAAAAAAAA3", "No image")
addDoc("01CVRAAAAAAAAAAAAAAAAAAAA4", "Email cover", { category = "email", image_url = "https://img.com/cover.jpg" })
addDoc("01CVRAAAAAAAAAAAAAAAAAAAA5", "Broken cover", { image_url = "https://img.com/missing.jpg" })
stats = csync:syncAll()
local c1, c2, c3, c4, c5 = lib:getDoc("01CVRAAAAAAAAAAAAAAAAAAAA1"), lib:getDoc("01CVRAAAAAAAAAAAAAAAAAAAA2"),
    lib:getDoc("01CVRAAAAAAAAAAAAAAAAAAAA3"), lib:getDoc("01CVRAAAAAAAAAAAAAAAAAAAA4"), lib:getDoc("01CVRAAAAAAAAAAAAAAAAAAAA5")
check(covers[c1.file] == "jpg" and c1.cover == 2, "covers: preview image set as cover")
check(covers[c2.file] == "placeholder" and c2.cover == 3, "covers: placeholder when the image is too small")
check(covers[c3.file] == "placeholder" and c3.cover == 3, "covers: placeholder when there's no preview image")
check(covers[c4.file] == "placeholder" and c4.cover == 3, "covers: placeholder for emails (images off)")
check(covers[c5.file] == "placeholder" and c5.cover == 3 and c5.cover_tries == 1,
    "covers: placeholder while a failed download is retried")
check(stats.covers >= 1, "covers: counted in sync stats (" .. tostring(stats.covers) .. ")")
fetched = {}
covers = {}
csync:syncAll()
local refetched = false
for _, u in ipairs(fetched) do if u == "https://img.com/cover.jpg" then refetched = true end end
check(not refetched and c5.cover_tries == 2 and covers[c5.file] == nil and covers[c3.file] == nil,
    "covers: done ones not fetched or drawn again")
csync:syncAll()
check(c5.cover == 3 and c5.cover_noimage == "https://img.com/missing.jpg", "covers: give up after 3 failed tries")
fetched = {}
csync:syncAll()
check(#fetched == 0, "covers: no more tries after giving up")
-- the image shows up in Readwise later: the placeholder is replaced
for _, d in ipairs(server.docs) do
    if d.id == c3.id then d.image_url = "https://img.com/cover.jpg"; d.updated_at = "2026-12-31T00:00:00Z" end
end
covers = {}
csync:syncAll()
check(covers[c3.file] == "jpg" and c3.cover == 2 and last_info.ours_size == 1000 and not last_info.replace,
    "covers: placeholder replaced once there's an image")
-- a document that already has a custom cover keeps it
cover_answer = "exists"
c1.cover = nil
csync:syncAll()
check(c1.cover == 2, "covers: existing custom cover kept and recorded")
-- a plain cover from v1.2.0 is redrawn with the title
cover_answer = "set"
c1.cover = 1
covers = {}
csync:syncAll()
check(covers[c1.file] == "jpg" and last_info.replace == true and c1.cover == 2, "covers: older plain cover replaced")
cover_answer = "set"
-- older entry from before covers existed: its preview image isn't known yet, so it's fetched
c1.cover, c1.image_url, c1.image_url_known = nil, nil, nil
c1.reading_progress = 0.3 -- started, so kept on the device when it falls outside the newest N
for _, d in ipairs(server.docs) do if d.id == c1.id then d.reading_progress = 0.3 end end
lib:set("max_per_location", 1)
covers = {}
csync:syncAll()
check(covers[c1.file] == "jpg" and c1.cover == 2, "covers: unknown preview image looked up for older documents")
lib:set("max_per_location", 50)
lib:set("covers", false)
c1.cover = nil
covers = {}
csync:syncAll()
check(next(covers) == nil, "covers: setting off")
lib:set("covers", true)
csync:removeLocal(c1)
check(c1.cover == nil and c1.file == nil, "covers: reset when the local copy is removed")

-- 11. collections
local Coll = require("readwisecollections")
local rc = { coll = { favorites = {} }, coll_settings = { favorites = { order = 1 } }, writes = 0 }
function rc:addCollection(n) self.coll_settings[n] = { order = 9 }; self.coll[n] = {} end
function rc:removeCollection(n) self.coll[n] = nil; self.coll_settings[n] = nil end
function rc:addItem(file, n)
    local max = 0
    for _, it in pairs(self.coll[n]) do if it.order > max then max = it.order end end
    self.coll[n][file] = { file = file, order = max + 1 }
end
function rc:write() self.writes = self.writes + 1 end
stats = isync:syncAll() -- re-downloads "Pictures"
local L = Sync.LOCATIONS
local N = Sync.LOCATION_NAMES
check(Coll.update(lib, rc, L, N) == true and rc.writes == 1, "collections: created")
local inbox = rc.coll["Readwise · Inbox"]
local newest, newest_at
for _, e in pairs(lib:allDocs()) do
    if e.location == "new" and e.file and Sync.fileExists(e.file) and (not newest_at or (e.saved_at or "") > newest_at
            or ((e.saved_at or "") == newest_at and e.id < newest.id)) then
        newest, newest_at = e, e.saved_at or ""
    end
end
newest = newest.file
check(inbox and inbox[newest] and inbox[newest].order == 1, "collections: Inbox newest first")
check(rc.coll["Readwise · #news"] and rc.coll["Readwise · #AI"], "collections: one per tag")
check(rc.coll["Readwise · Archive"] == nil, "collections: none for empty locations")
local function ord(n) return rc.coll_settings[n] and rc.coll_settings[n].order end
check(ord("Readwise · Inbox") == 2 and ord("Readwise · Later") == 3 and ord("Readwise · #AI") == 4
    and ord("Readwise · #news") == 5, "collections: after favorites, locations then tags A-Z ("
    .. tostring(ord("Readwise · Inbox")) .. "," .. tostring(ord("Readwise · Later")) .. "," .. tostring(ord("Readwise · #AI")) .. ")")
check(Coll.update(lib, rc, L, N) == false and rc.writes == 1, "collections: no change, no write")
-- the user's own collection with one of our names is left alone
rc:addCollection("Readwise · Later")
local mine = rc.coll["Readwise · Later"]
lib:set("managed_collections", (function() local m = lib:get("managed_collections"); m["Readwise · Later"] = nil; return m end)())
Coll.update(lib, rc, L, N)
check(rc.coll["Readwise · Later"] == mine and next(mine) == nil, "collections: user's same-named collection untouched")
rc:removeCollection("Readwise · Later")
-- tag removed in Readwise -> its collection goes
lib:getDoc("01IMGAAAAAAAAAAAAAAAAAAAA1").tags = { "news" }
Coll.update(lib, rc, L, N)
check(rc.coll["Readwise · #AI"] == nil and rc.coll["Readwise · #news"] ~= nil, "collections: emptied tag collection removed")
-- PDFs and EPUBs also get their own collection, after the locations
local function bookFile(id, category, saved)
    local path = lib:getDirectory() .. "/" .. id .. "." .. category
    local fh = assert(io.open(path, "w")) fh:write("x") fh:close()
    lib:upsertFromApi({ id = id, title = id, category = category, location = "later", saved_at = saved })
    lib:getDoc(id).file = path
    return path
end
check(rc.coll["Readwise · Books"] == nil, "collections: no Books without PDFs or EPUBs")
local epub = bookFile("BOOKEPUB", "epub", "2026-01-01T00:00:00Z")
local pdf = bookFile("BOOKPDF", "pdf", "2026-02-01T00:00:00Z")
Coll.update(lib, rc, L, N)
local books, nbooks = rc.coll["Readwise · Books"] or {}, 0
for _ in pairs(books) do nbooks = nbooks + 1 end
check(nbooks == 2 and books[pdf] and books[pdf].order == 1 and books[epub] and books[epub].order == 2,
    "collections: Books has just the PDF and EPUB, newest first")
check(rc.coll["Readwise · Later"][epub] ~= nil, "collections: books stay in their location too")
check(ord("Readwise · Books") == ord("Readwise · Later") + 1 and ord("Readwise · #news") == ord("Readwise · Books") + 1,
    "collections: Books between locations and tags")
check(Coll.update(lib, rc, L, N) == false, "collections: Books unchanged, no write")
lib:set("book_collection", false)
Coll.update(lib, rc, L, N)
check(rc.coll["Readwise · Books"] == nil and rc.coll["Readwise · Later"][epub] ~= nil, "collections: Books off")
lib:set("book_collection", true)
Coll.update(lib, rc, L, N)
check(rc.coll["Readwise · Books"] ~= nil, "collections: Books back on")
lib:set("tag_collections", false)
Coll.update(lib, rc, L, N)
check(rc.coll["Readwise · #news"] == nil and rc.coll["Readwise · Inbox"] ~= nil, "collections: tag collections off")
-- your own, with a query
do
    local Q = require("readwisequery")
    local doc = { tags = { "AI", "news", "Long Reads" }, location = "shortlist", category = "article", title = "Big Story",
        author = "Jo Doe", source_url = "https://www.example.com/a", word_count = 900, reading_progress = 0.25 }
    local function is(q, want)
        local m, err = Q.parse(q)
        check(m and m(doc) == want, "query: " .. q .. (err and " -> " .. err or ""))
    end
    is("tag:ai AND tag:news AND location:shortlist", true)
    is("tag:ai and tag:tech", false)
    is("tag:tech OR tag:news", true)
    is("tag:news OR tag:tech AND location:inbox", true)
    is("(tag:news OR tag:tech) AND location:inbox", false)
    is('tag:"long reads" AND in:shortlist', true)
    is("tag:\226\128\156long reads\226\128\157", true)
    is("tag:long", false) is("tag__contains:long", true) is("tag__exact:ai", false)
    is("tag__not:politics", true) is("tag__not:news", false) is("location__not:later", true)
    is("type:article AND domain:example.com AND author:doe AND title:story", true)
    is("words__lt:900", false) is("words__lte:900", true) is("progress__gt:20 AND progress__lt:30", true)
    is("has:tags", true)
    local bad = { "", "tag:", "news", "tag:a tag:b", "tag:a AND", "AND tag:a", "(tag:a", "tag:a)", 'tag:"a', "feed:true", "seen:false",
        "location:feed", "words:many", "tag__gt:3", "saved__after:2026-01-01", "has:highlights", "tag:a OR OR tag:b", "()", "NOT tag:a" }
    for _, q in ipairs(bad) do
        local m, err = Q.parse(q)
        check(m == nil and type(err) == "string", "query refused: " .. q .. " -> " .. tostring(err))
    end
    check(Q.build({ "tech", "long reads" }, "new") == 'tag:tech AND tag:"long reads" AND location:inbox' and Q.parse(Q.build({ "a:b(c" })),
        "query: made from tags and location")

    lib:set("tag_collections", true)
    local news
    for _, e in pairs(lib:allDocs()) do
        for _, t in ipairs(e.tags or {}) do if t == "news" and e.file and Sync.fileExists(e.file) then news = e end end
    end
    local function save(name, q, old)
        local c, err = Coll.checkCustom(name, q, N)
        if c then Coll.setCustom(lib, c, old) end
        return c, err
    end
    check(save(" My  News ", "tag:news AND location:" .. (news.location == "new" and "inbox" or news.location)), "custom: saved")
    check(save("None", "tag:nothing"), "custom: without documents")
    check(not save("later", "tag:news") and not save("Books", "tag:news") and not save("#x", "tag:news") and not save("", "tag:news")
        and not save("X", "tag"), "custom: names and queries checked")
    Coll.update(lib, rc, L, N)
    check(rc.coll["Readwise · My News"] and rc.coll["Readwise · My News"][news.file] and rc.coll["Readwise · None"] == nil,
        "custom: collection made, none when empty")
    check(ord("Readwise · My News") == ord("Readwise · Books") + 1 and ord("Readwise · #news") > ord("Readwise · My News"), "custom: between books and tags")
    check(Coll.update(lib, rc, L, N) == false, "custom: unchanged, no write")
    check(Coll.count(lib, "tag:nothing") == 0 and Coll.count(lib, "tag:news") >= 1, "custom: counted")
    local was = news.location
    news.location = "archive"
    Coll.update(lib, rc, L, N)
    check(not (rc.coll["Readwise · My News"] or {})[news.file], "custom: leaves when moved elsewhere")
    news.location = was
    save("Fresh", "tag:news", "My News")
    Coll.update(lib, rc, L, N)
    check(rc.coll["Readwise · My News"] == nil and rc.coll["Readwise · Fresh"] and #lib:get("custom_collections") == 2, "custom: renamed")
    lib:set("collections", false)
    Coll.update(lib, rc, L, N)
    check(rc.coll["Readwise · Fresh"] and not rc.coll["Readwise · #news"], "custom: also without the automatic ones")
    lib:set("collections", true)

    local file = TMP .. "/" .. Coll.FILENAME
    local function import(text)
        local fh = io.open(file, "wb") fh:write(text) fh:close()
        return Coll.importFile(lib, { TMP .. "/nowhere", TMP }, N)
    end
    check(Coll.importFile(lib, { TMP .. "/nowhere" }, N) == nil, "custom file: none")
    local n, _, err = import("A = tag:a\nB = tag:")
    check(n == false and err:find("Line 2", 1, true) and #lib:get("custom_collections") == 2 and Sync.fileExists(file), "custom file: a mistake, nothing imported")
    n = import("\239\187\191# mine\r\nfresh = tag:ai\r\n\r\nA = tag:a AND progress__gte:5\r\n")
    local list = lib:get("custom_collections")
    check(n == 2 and #list == 3 and list[1].query == "tag:ai" and list[3].query == "tag:a AND progress__gte:5", "custom file: added and replaced")
    check(not Sync.fileExists(file) and Sync.fileExists(TMP .. "/readwise_collections.imported.txt"), "custom file: read once")
    for _, c in ipairs(list) do Coll.removeCustom(lib, c.name) end
    Coll.update(lib, rc, L, N)
    check(#lib:get("custom_collections") == 0 and rc.coll["Readwise · fresh"] == nil, "custom: deleted")
    lib:set("tag_collections", false)
    Coll.update(lib, rc, L, N)
end
lib:set("collections", false)
Coll.update(lib, rc, L, N)
local left = 0
for name in pairs(rc.coll) do if name:find("^Readwise") then left = left + 1 end end
check(left == 0 and rc.coll.favorites ~= nil, "collections: all ours removed when off, favorites kept")
check(Coll.update(lib, {}, L, N) == nil, "collections: old KOReader API detected")

-- newer position from Reader
local p = { id = "POS", reading_progress = 0.3, progress_base = 0.3 }
lib:allDocs()[p.id] = p
check(sync:newerPosition(p, 0.3, 0.3) == nil, "position: unchanged, no question")
check(sync:newerPosition(p, 0.3, 0.62) == 0.62, "position: Reader moved on, asks")
check(p.reading_progress == 0.62, "position: shown progress updated")
check(sync:newerPosition(p, 0.3, 0.62) == nil, "position: asked only once")
check(sync:newerPosition(p, 0.3, 0.2) == 0.2, "position: moved back in Reader, asks")
check(sync:newerPosition(p, 0.41, 0.4) == nil, "position: same place apart from rounding")
p.reading_progress = 0.7 -- from a sync, now offline
check(sync:newerPosition(p, 0.4) == 0.7, "position: offline, uses the last sync")
check(sync:newerPosition(p, 0.4, 0) == nil, "position: Reader at the start, no question")
p.progress_base, p.reading_progress = 0.3, 0.5
lib:setQueue({})
lib:queueUpdate(p.id, { reading_progress = 0.5, location = "later" })
check(sync:newerPosition(p, 0.5) == nil and p.progress_base == 0.3, "position: unsent progress isn't mistaken for Reader's")
check(sync:newerPosition(p, 0.5, 0.3) == nil, "position: unsent progress is ahead of Reader")
check(sync:newerPosition(p, 0.5, 0.8) == 0.8 and p.reading_progress == 0.5, "position: both moved, asks")
lib:dropQueuedProgress(p.id)
check(#lib:queue() == 1 and lib:queue()[1].fields.location == "later" and not lib:queuedProgress(p.id), "position: going there drops unsent progress only")
lib:queueUpdate(p.id, { reading_progress = 0.9 })
sync:flushQueue()
check(p.progress_base == 0.9 and sync:newerPosition(p, 0.9, 0.9) == nil, "position: our own sent progress isn't news")
lib:queueUpdate(p.id, { reading_progress = 0.95 })
lib:dropQueuedProgress(p.id)
check(#lib:queue() == 0, "position: empty update removed from queue")
-- before sleep
p.progress_base = 0.4
lib:queueUpdate(p.id, { reading_progress = 0.5, location = "later" })
check(sync:sendPosition(p, nil) == false, "sleep: not sent if Reader can't be checked")
check(sync:sendPosition(p, 0.7) == false and lib:queuedProgress(p.id) == 0.5, "sleep: not sent over a newer Reader position")
check(sync:newerPosition(p, 0.5, 0.7) == 0.7, "wake: asked about it instead")
p.progress_base = 0.4
server.fail_network = true
check(sync:sendPosition(p, 0.4) == false and lib:queuedProgress(p.id) == 0.5, "sleep: kept if sending fails")
server.fail_network = false
check(sync:sendPosition(p, 0.4) == true and p.progress_base == 0.5 and lib:queuedProgress(p.id) == nil, "sleep: position sent")
check(#lib:queue() == 1 and lib:queue()[1].fields.location == "later", "sleep: other changes stay queued")
check(sync:sendPosition(p, 0.5) == false, "sleep: nothing new, nothing sent")
lib:setQueue({})
-- a chapter in a long book is under 2% of it
p.progress_base, p.reading_progress = 0.2882, 0.2882
check(sync:newerPosition(p, 0.28817, 0.3011, 1336) == 0.3011, "long book: asks about a chapter read elsewhere")
check(sync:newerPosition(p, 0.28817, 0.3011, 1336) == nil, "long book: asks once")
p.progress_base = 0.2882
check(sync:newerPosition(p, 0.28817, 0.2885, 1336) == nil, "long book: less than a page isn't asked about")
check(sync:newerPosition(p, 0.28817, 0.2890, 1336) == 0.2890, "long book: one page further on is asked about")
p.progress_base = 0.2882
check(sync:newerPosition(p, 0.28817, 0.2868, 1336) == nil and sync:newerPosition(p, 0.28817, 0.2855, 1336) == 0.2855,
    "long book: turned back a page or two isn't asked about, more is")
do -- the text at the top of the other device's page is on the page gone to, or barely before it
    local exact, skipped, early = true, 0, 0
    for _, other in ipairs({ 1571, 1200 }) do
        for page = 2, other do
            local sent = math.floor(page / other * 10000 + 0.5) / 10000
            exact = exact and Sync.landingPage(sent, other) == page
            local start = (page - 1) / other * 1336 -- in pages here
            local landed = Sync.landingPage(sent, 1336)
            skipped = math.max(skipped, landed - 1 - start)
            early = math.max(early, start - landed)
        end
    end
    check(exact, "landing: with the same page sizes, exactly that page")
    check(skipped < 0.3 and early < 0.3, "landing: with other page sizes, the text being read ("
        .. string.format("%.2f, %.2f", skipped, early) .. ")")
    check(Sync.landingPage(0.3049, 1336) == 407 and Sync.landingPage(0, 10) == 1 and Sync.landingPage(1, 10) == 10, "landing: examples")
end

p.progress_base = 0.3031
check(sync:newerPosition(p, 0.303144, 0.3049, 1336) == 0.3049, "long book: 2.3 pages between two Kindles is asked about")
p.progress_base = 0.2882
lib:queueUpdate(p.id, { reading_progress = 0.2890 })
check(sync:sendPosition(p, 0.2915, 1336) == false, "long book: a few pages read elsewhere aren't replaced at sleep")
lib:setQueue({})
check(Sync.turnGap(1571) < 1 / 1571 and Sync.turnGap(1571) > 0.0002 and Sync.turnGap(20) == 0.005 and Sync.turnGap(nil) == 0.005,
    "long book: one page turned counts as moving")
-- closing sends the position, unless someone read further on elsewhere
p.progress_base = 0.2882
server.progress = { [p.id] = 0.303 }
lib:queueUpdate(p.id, { reading_progress = 0.2890 })
server.calls = {}
sync:flushQueue()
check(#server.calls == 0 and #lib:queue() == 0 and p.progress_base == 0.2882, "closing: a place further on in Reader is kept")
check(sync:newerPosition(p, 0.2890, 0.303, 1336) == 0.303, "closing: and it's asked about next time")
p.progress_base = 0.2882
lib:queueUpdate(p.id, { reading_progress = 0.2890, location = "later" })
sync:flushQueue()
check(#server.calls == 1 and server.calls[1] == "update POS later nil", "closing: other changes are still sent")
server.progress[p.id] = 0.2882
lib:queueUpdate(p.id, { reading_progress = 0.303 })
sync:flushQueue()
check(p.progress_base == 0.303, "closing: sent when Reader hasn't changed")
server.progress[p.id] = 0.35
p.progress_base = 0.35 -- asked about, and you stayed
lib:queueUpdate(p.id, { reading_progress = 0.304 })
sync:flushQueue()
check(p.progress_base == 0.304, "closing: sent after you chose to stay")
server.progress = nil
server.looked_up = 0
for i = 1, Sync.POSITION_CHECKS + 5 do
    lib:allDocs()["Q" .. i] = { id = "Q" .. i, progress_base = 0.1 }
    lib:queueUpdate("Q" .. i, { reading_progress = 0.2 })
end
sync:flushQueue()
check(server.looked_up == Sync.POSITION_CHECKS and #lib:queue() == 0, "closing: a limited number is looked up, all are sent")
for i = 1, Sync.POSITION_CHECKS + 5 do lib:removeDoc("Q" .. i) end
p.progress_base = 0.4
check(sync:newerPosition(p, 0.4, 0.415, 20) == nil, "short document: still 2%")
p.progress_base = nil
check(sync:newerPosition(p, 0.2, 0.6) == 0.6, "position: first check after an upgrade asks if different")
lib:removeDoc(p.id)

-- an EPUB uploaded from this device isn't downloaded next to the original
do
    local up = { title = "My Own Book!", file = TMP .. "/own.epub" }
    local own = Sync:new(lib, sync.api, { uploads = function() return { up } end })
    check(not own:isOwnUpload({ category = "epub", title = "My own book" }), "own upload: original gone, downloaded")
    local fh = io.open(up.file, "w") fh:write("x") fh:close()
    own.own_uploads = nil
    check(own:isOwnUpload({ category = "epub", title = "My own book" }), "own upload: recognized")
    check(not own:isOwnUpload({ category = "epub", title = "Other" }) and not own:isOwnUpload({ category = "article", title = "My Own Book" }),
        "own upload: other documents aren't")
    server.docs = { { id = "01OWN", title = "My Own Book", location = "new", category = "epub", raw_source_url = "https://x/own.epub",
        saved_at = "2027-01-01", parent_id = NULL } }
    local st = own:syncAll()
    check(st and lib:getDoc("01OWN") and lib:getDoc("01OWN").file == nil, "own upload: listed, not downloaded")
    lib:removeDoc("01OWN")
end

-- unfinished EPUBs from any location
do
    local old = { locations = lib:get("locations"), max = lib:get("max_per_location"), download = api.downloadFile, docs = server.docs }
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:setQueue({})
    local fetched = {}
    api.downloadFile = function(url, path) table.insert(fetched, url) local fh = io.open(path, "w") fh:write("x") fh:close() return true end
    local function doc(id, location, progress, category)
        return { id = "01EPUB" .. id, title = "Epub " .. id, location = location, category = category or "epub",
            raw_source_url = id, reading_progress = progress, saved_at = "2027-01-01", parent_id = NULL }
    end
    local later, started, arch = doc("later", "later", 0), doc("started", "later", 0.4), doc("arch", "archive", 0)
    server.docs = { later, doc("inbox", "new", NULL), started, arch, doc("paper", "later", 0, "pdf"),
        doc("end", "later", 1), doc("shelf", "later", 0.6882) }
    server.finished = { "EPUB: Shelf" }
    lib:set("locations", {})
    local used = {}
    local function run(opts)
        fetched = {}
        opts = opts or {}
        opts.is_used = function(path) return used[path] == true end
        return Sync:new(lib, api, opts):syncAll()
    end
    run()
    check(#fetched == 0, "unfinished epubs: off by default")
    lib:set("unfinished_epubs", true)
    local st = run()
    check(table.concat(fetched, ",") == "later,inbox,started" and st.downloaded == 3 and st.removed == 0,
        "unfinished epubs: unread and in progress, not archived, read to the end or on the Finished shelf")
    check(lib:getDoc("01EPUBstarted").reading_progress == 0.4, "unfinished epubs: position kept for opening")
    st = run()
    check(#fetched == 0 and st.removed == 0 and Sync.fileExists(lib:getDoc("01EPUBlater").file), "unfinished epubs: once, and they stay")
    later.reading_progress = 0.5
    st = run()
    check(st.removed == 0 and Sync.fileExists(lib:getDoc("01EPUBlater").file), "unfinished epubs: stay once started")
    later.reading_progress = 1
    st = run()
    check(st.removed == 0 and Sync.fileExists(lib:getDoc("01EPUBlater").file), "unfinished epubs: stay once finished")
    later.location, later.updated = "archive", true
    st = run()
    check(st.removed == 1 and #fetched == 0 and lib:getDoc("01EPUBlater") == nil, "unfinished epubs: removed when archived, not fetched again")
    check(run({}) and Sync:new(lib, api):wantsAnyEpub(), "unfinished epubs: on")
    lib:set("include_pdf_epub", false)
    check(not Sync:new(lib, api):wantsAnyEpub(), "unfinished epubs: not when EPUBs are off")
    lib:set("include_pdf_epub", true)
    -- the limit, together with a synced location's own
    lib:set("max_per_location", 1)
    lib:set("locations", { later = true })
    server.docs = { doc("a1", "later", 0, "article"), doc("e1", "later", 0), doc("e2", "new", 0) }
    server.docs[1].html_content = "<p>x</p>"
    server.calls = {}
    run()
    check(table.concat(fetched, ",") == "e1", "unfinished epubs: newest N")
    st = run()
    check(#fetched == 0 and Sync.fileExists(lib:getDoc("01EPUBe1").file) and (st.trimmed or 0) == 0, "unfinished epubs: not trimmed as an older document of its location")
    server.calls = {}
    run()
    local asked = false
    for _, c in ipairs(server.calls) do if c == "finished" then asked = true end end
    check(not asked, "unfinished epubs: shelves not looked up when nothing is missing")
    -- a finished one doesn't use up the limit; without the shelves it goes by position
    lib:set("locations", {})
    server.docs = { doc("shelf", "later", 0.6882), doc("nofile", "later", 0.3), doc("next", "new", 0.2) }
    server.docs[2].raw_source_url = NULL
    run()
    check(table.concat(fetched, ",") == "next", "unfinished epubs: finished ones, and ones without a file, don't count towards the limit")
    lib:set("max_per_location", 100)
    server.fail_books = true
    st = run()
    check(st and table.concat(fetched, ",") == "shelf", "unfinished epubs: goes by position when the shelves can't be read")
    server.fail_books, server.finished = nil, nil
    lib:set("locations", { later = true })
    server.docs = { doc("e2", "new", 0) }
    -- this device's own file
    lib:set("max_per_location", 100)
    local own = TMP .. "/mine.epub"
    local fh = io.open(own, "w") fh:write("x") fh:close()
    run{ uploads = function() return { { title = "Epub e2", file = own } } end }
    check(#fetched == 0, "unfinished epubs: not next to the original")
    -- stopping, and trouble
    server.docs = { doc("z", "new", 0) }
    local none, err = Sync:new(lib, api):syncAll(function(text) return not text:find("Unfinished EPUBs: downloading", 1, true) end)
    check(none == nil and err == "aborted", "unfinished epubs: can be stopped")
    lib:set("unfinished_epubs", false)
    st = run()
    check(lib:getDoc("01EPUBinbox") == nil, "unfinished epubs: turned off, those from unsynced locations go")
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    -- finished books you removed from the device aren't downloaded again by a sync
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:set("max_per_location", 10)
    lib:set("locations", { later = true })
    lib:set("unfinished_epubs", true)
    server.docs = { doc("mine", "later", 0.5), doc("gone", "later", 0.5), doc("any", "new", 0.5) }
    lib:set("cleared_books", { { title = "Epub gone", book_id = 1 }, { title = "Other title", id = "01EPUBany", book_id = 2 } })
    st = run()
    check(table.concat(fetched, ",") == "mine" and st.downloaded == 1, "cleared: not downloaded again, by title or document (" .. table.concat(fetched, ",") .. ")")
    api.getDocument = function(_, id) for _, d in ipairs(server.docs) do if d.id == id then return true, d end end end
    Sync:new(lib, api):downloadDocument("01EPUBgone")
    check(Sync.fileExists(lib:getDoc("01EPUBgone").file) and #lib:get("cleared_books") == 1, "cleared: downloaded when you ask for it")
    lib:set("cleared_books", {})
    run()
    check(table.concat(fetched, ",") == "any", "cleared: downloaded again once it's not cleared")
    lib:set("unfinished_epubs", false)
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:set("locations", old.locations) lib:set("max_per_location", old.max)
    api.downloadFile, server.docs = old.download, old.docs
end

-- text sizes in emails
do
    local Html = require("readwisehtml")
    local rel = Html.relativeSizes
    local body = string.rep("word ", 40)
    local plain = '<p style="color:red">x 14px</p>'
    check(rel(plain) == plain, "sizes: nothing to change")
    local out = rel('<h1 style="font-size:28px;color:red">Hi</h1><p style="Font-Size: 14px !important; line-height:20px">' .. body
        .. '</p><p style=\'font-size:10px\'>small</p>')
    check(out == '<h1 style="font-size:2rem;color:red">Hi</h1><p style="font-size:1rem !important; ">' .. body
        .. '</p><p style=\'font-size:0.8rem\'>small</p>', "sizes: main text is 1, the rest in proportion")
    out = rel('<table style="font-size:18px"><tr><td>' .. body .. '<br><b style="font-size:27px">T</b>' .. body .. '</td></tr></table>')
    check(out:find('table style="font-size:1rem"', 1, true) and out:find('b style="font-size:1.5rem"', 1, true), "sizes: main size is inherited")
    out = rel('<p>' .. body .. '</p><p style="font-size:24px">x</p><p style="font-size:12pt">y</p>')
    check(out:find("1.5rem", 1, true) and out:find("font-size:1rem", 1, true), "sizes: text without a size counts as 16px; points")
    out = rel('<div style="font-size:1px;line-height:1px">hidden</div><p style="font-size:80px">big</p><p>' .. body .. '</p>')
    check(out:find("font-size:1px", 1, true) and out:find("font-size:2rem", 1, true), "sizes: hidden text stays hidden, huge is capped")
    out = rel('<p style="font:bold 14px/20px Arial,sans-serif;mso-line-height-rule:exactly;line-height:1.4">' .. body .. '</p>')
    check(out:find('style="font:bold 1rem Arial,sans-serif;mso-line-height-rule:exactly;line-height:1.4"', 1, true), "sizes: font shorthand")
    out = rel('<p style="font-family:&quot;Open Sans&quot;,Arial;font-size:15px;width:600px;padding:10px">' .. body .. '</p>')
    check(out:find('style="font-family:&quot;Open Sans&quot;,Arial;font-size:1rem;width:600px;padding:10px"', 1, true), "sizes: other styles untouched")
    check(rel(out) == out, "sizes: doing it again changes nothing")
    check(rel("<p>costs 14px</p style=> <") == "<p>costs 14px</p style=> <", "sizes: broken HTML survives")
    -- files from before
    local s, open = nil, {}
    s = Sync:new(lib, api, { is_open = function(p) return open[p] end })
    local path = TMP .. "/old mail.html"
    local function write(text) local f = io.open(path, "w") f:write(text) f:close() end
    local function read() local f = io.open(path) local x = f:read("*a") f:close() return x end
    write('<p style="font-size:14px">' .. body .. '</p>')
    local e = lib:upsertFromApi({ id = "MAIL", title = "m", category = "email", location = "later", parent_id = NULL })
    e.file = path open[path] = true
    check(s:fixFontSizes() == 0 and read():find("14px", 1, true), "sizes: an open email waits")
    open = {}
    check(s:fixFontSizes() == 1 and read() == '<p style="font-size:1rem">' .. body .. '</p>', "sizes: older email changed")
    check(e.relative_sizes and s:fixFontSizes() == 0, "sizes: once")
    lib:removeDoc("MAIL")
end

-- a folder per location
do
    local old = { locations = lib:get("locations"), docs = server.docs }
    lib:set("locations", { new = true, later = true, shortlist = true })
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:setQueue({})
    local root = TMP .. "/Readwise"
    local function has(path) local f = io.open(path) if f then f:close() return true end return false end
    local function put(path, text) local f = assert(io.open(path, "w")) f:write(text or "x") f:close() end
    local function doc(id, location) return { id = id, title = id, category = "article", location = location,
        html_content = "<p>" .. id .. "</p>", saved_at = "2026-01-01", parent_id = NULL } end
    server.docs = { doc("F1", "new"), doc("F2", "shortlist") }
    local moved, open = {}, {}
    local s = Sync:new(lib, api, { files_moved = function(l) for _, m in ipairs(l) do table.insert(moved, m) end end,
        is_open = function(p) return open[p] end })
    local st = s:syncAll()
    local f1, f2 = lib:getDoc("F1"), lib:getDoc("F2")
    check(f1.file == root .. "/Inbox/F1 [F1].html" and has(f1.file), "folders: inbox document in Inbox")
    check(f2.file == root .. "/Shortlist/F2 [F2].html" and has(f2.file) and st.sorted == 0, "folders: shortlist in Shortlist")
    -- moved in Readwise: the file and its images follow
    os.execute('mkdir -p "' .. root .. '/Inbox/.images/F1"') put(root .. "/Inbox/.images/F1/1.jpg")
    server.docs[1].location, server.docs[1].updated = "later", true
    st = s:syncAll()
    check(st.sorted == 1 and st.downloaded == 0 and f1.file == root .. "/Later/F1 [F1].html" and has(f1.file)
        and not has(root .. "/Inbox/F1 [F1].html"), "folders: a moved document's file follows")
    check(has(root .. "/Later/.images/F1/1.jpg") and not has(root .. "/Inbox/.images/F1/1.jpg"), "folders: so do its images")
    check(#moved == 1 and moved[1].from == root .. "/Inbox/F1 [F1].html" and moved[1].to == f1.file, "folders: move reported")
    -- open: later
    f1.location = "shortlist" open[f1.file] = true
    check(s:sortIntoFolders() == 0 and f1.file:find("/Later/", 1, true), "folders: an open file stays")
    open = {}
    check(s:sortIntoFolders() == 1 and f1.file == root .. "/Shortlist/F1 [F1].html", "folders: and moves once closed")
    -- from a version without folders
    os.rename(f1.file, root .. "/F1 [F1].html") f1.file = root .. "/F1 [F1].html"
    check(s:sortIntoFolders() == 1 and has(root .. "/Shortlist/F1 [F1].html"), "folders: older downloads are sorted")
    -- trouble
    f1.location = "later"
    local bad = Sync:new(lib, api, { move_file = function() return false end })
    check(bad:sortIntoFolders() == 0 and f1.file == root .. "/Shortlist/F1 [F1].html"
        and has(root .. "/Shortlist/.images/F1/1.jpg"), "folders: failed move leaves everything in place")
    put(root .. "/Later/F1 [F1].html", "other")
    check(s:sortIntoFolders() == 0 and has(f1.file), "folders: never overwrites a file")
    os.remove(root .. "/Later/F1 [F1].html")
    check(s:sortIntoFolders(nil, function() return false end) == 0 and has(f1.file), "folders: can be stopped")
    f1.location = nil
    check(#s:misplaced() == 0, "folders: unknown location stays put")
    f1.location = "later"
    lib:set("directory", TMP .. "/Elsewhere")
    check(#s:misplaced() == 0, "folders: files in an earlier download folder stay")
    lib:set("directory", root)
    s:sortIntoFolders()
    s:removeLocal(f1)
    check(f1.file == nil and not has(root .. "/Later/F1 [F1].html") and not has(root .. "/Later/.images/F1/1.jpg"),
        "folders: removing deletes file and images there")
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:set("locations", old.locations) server.docs = old.docs
end

-- links added from an article
do
    lib:setQueue({})
    local s = Sync:new(lib, api)
    local function calls() local c = table.concat(server.calls, "; ") server.calls = {} return c end
    calls()
    check(s:saveLink("https://a.example/1") == "added" and calls() == "save https://a.example/1", "link: added, not moved")
    check(s:saveLink("https://a.example/1", "shortlist") == "added"
        and calls() == "save https://a.example/1; update NEW shortlist nil", "link: saved, then moved to the shortlist")
    server.save_exists = true
    check(s:saveLink("https://a.example/1") == "exists", "link: already in Reader")
    calls()
    lib:upsertFromApi({ id = "SL", title = "x", category = "article", location = "shortlist", parent_id = NULL })
    server.save_id = "SL"
    check(s:saveLink("https://a.example/1") == "exists"
        and calls() == "save https://a.example/1; update SL shortlist nil", "link: a shortlisted article stays there")
    lib:getDoc("SL").location = "later"
    check(s:saveLink("https://a.example/1") == "exists" and calls() == "save https://a.example/1", "link: others aren't moved")
    lib:removeDoc("SL")
    server.save_exists = nil
    server.save_id = "GONE"
    check(s:saveLink("https://a.example/1", "shortlist") == "not_moved", "link: saved but not moved")
    server.save_id = nil
    -- offline
    server.fail_network = true
    lib:queueSave("https://a.example/1") lib:queueSave("https://a.example/1", "shortlist")
    lib:queueSave("https://a.example/1") lib:queueSave("https://a.example/2")
    check(#lib:queue() == 2 and lib:queue()[1].location == "shortlist", "link: queued once, shortlist kept")
    local n, err = s:flushQueue()
    check(n == 0 and err == "network_error" and #lib:queue() == 2, "link: stays queued while offline")
    server.fail_network = false
    calls()
    n = s:flushQueue()
    check(n == 2 and #lib:queue() == 0 and calls()
        == "save https://a.example/1; update NEW shortlist nil; save https://a.example/2", "link: queue sent")
    -- refused
    server.save_code = 400
    lib:queueSave("https://a.example/3")
    s:flushQueue()
    check(#lib:queue() == 0, "link: one that Reader refuses is dropped")
    for _, code in ipairs({ 401, 429, 500 }) do
        server.save_code = code
        lib:setQueue({}) lib:queueSave("https://a.example/3")
        s:flushQueue()
        check(#lib:queue() == 1, "link: kept after HTTP " .. code)
    end
    server.save_code = nil
    lib:setQueue({})
end

-- which page a Readwise position is on
do
    local all, rounded = true, true
    for _, n in ipairs({ 1, 2, 3, 14, 100, 333, 1500 }) do
        for page = 1, n do
            if Sync.pageFor(page / n, n) ~= page then all = false end
            if Sync.pageFor(math.floor(page / n * 10000 + 0.5) / 10000, n) ~= page then rounded = false end
        end
    end
    check(all, "page: a page's own position leads back to it")
    check(rounded, "page: also when rounded to 4 decimals")
    check(Sync.pageFor(0.19615940836372, 14) == 3, "page: inside page 3 of 14, not page 2")
    check(Sync.pageFor(0.5, 11) == 6, "page: middle of 11 pages")
    check(Sync.pageFor(0, 14) == 1 and Sync.pageFor(1, 14) == 14 and Sync.pageFor(1.2, 14) == 14, "page: stays in range")
end

-- reading time: 265 words a minute, rounded up, as Reader does
do
    local Html = require("readwisehtml")
    local right = true
    for words, minutes in pairs({ [265] = 1, [266] = 2, [530] = 2, [1800] = 7, [1855] = 7, [1856] = 8, [100000] = 378 }) do
        if Html.readingMinutes(words) ~= minutes then right = false end
    end
    check(right, "reading time: same as Reader's")
    check(Html.readingMinutes(1) == 1 and not Html.readingMinutes(0) and not Html.readingMinutes(nil), "reading time: none without words")

    local old = { locations = lib:get("locations"), docs = server.docs }
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:set("locations", { new = true })
    local function article(id, words) return { id = id, title = id, location = "new", category = "article", html_content = "<p>x</p>",
        saved_at = "2027-01-01", parent_id = NULL, image_url = NULL, word_count = words } end
    server.docs = { article("01TIMEa", 1800), article("01TIMEb", NULL) }
    local drawn, stamped, stamp_answer, cover_result = {}, {}, 2000, "set"
    local function run()
        drawn, stamped = {}, {}
        return Sync:new(lib, api, {
            set_cover = function(_, _, _, info) table.insert(drawn, info.minutes or "none") return cover_result, 1000 end,
            stamp_cover = function(_, minutes, size) table.insert(stamped, minutes .. "/" .. size) return stamp_answer end,
        }):syncAll()
    end
    run()
    local a, b = lib:getDoc("01TIMEa"), lib:getDoc("01TIMEb")
    table.sort(drawn, function(x, y) return tostring(x) < tostring(y) end)
    check(table.concat(drawn, ",") == "7,none" and #stamped == 0 and a.cover_minutes == 7 and b.cover_minutes == nil, "cover time: drawn on new covers")
    a.cover_minutes = nil -- as a cover from before
    local st = run()
    check(#drawn == 0 and table.concat(stamped) == "7/1000" and st.times == 1 and a.cover_size == 2000 and a.cover_minutes == 7,
        "cover time: added to an older cover")
    run()
    check(#stamped == 0, "cover time: added once")
    server.docs[2].word_count = 300
    run()
    check(table.concat(stamped) == "2/1000", "cover time: added once Readwise knows the length")
    a.cover_minutes, stamp_answer = nil, nil
    run()
    run()
    check(#stamped == 0 and a.cover_minutes == false and a.cover_size == 2000, "cover time: not tried again when it can't be added")
    a.cover, a.cover_size, a.cover_minutes, cover_result = nil, nil, nil, "exists"
    run()
    run()
    check(#stamped == 0 and a.cover == 2, "cover time: your own cover left alone")
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:set("locations", old.locations)
    server.docs = old.docs
end

-- one copy of each EPUB
do
    local Epubs = require("readwiseepubs")
    local function book(title, authors) return { title = title, authors = authors } end
    check(Epubs.sameBook(book("The Baker's Umbrella", "Nora Quill"), book("The Baker\226\128\153s Umbrella", "Quill, Nora")),
        "epubs: quotes and name order don't matter")
    check(not Epubs.sameBook(book("Lantern Street", "Nora Quill"), book("Lantern Street: Book 2", "Nora Quill"))
        and not Epubs.sameBook(book("Issue 241", "N"), book("Issue 242", "N")), "epubs: parts of a series differ")
    check(not Epubs.sameBook(book("Selected Poems", "Ann Smith"), book("Selected Poems", "Bob Jones")), "epubs: same title, other author")
    check(Epubs.sameBook(book("Far Harbour", nil), book("Far Harbour", "Ivo Penn")), "epubs: author not known")
    check(not Epubs.sameBook(book(nil, "A"), book(nil, "A")) and not Epubs.sameBook(book("", "A"), book("", "A")), "epubs: no title, no match")
    local t, a = Epubs.parseOpf([[<package><metadata xmlns:dc="x"><dc:title id="t">Orla&#8217;s &amp; Co</dc:title>
        <dc:creator opf:role="aut">Ann B</dc:creator><dc:creator>Cy D</dc:creator><dc:title>Other</dc:title></metadata></package>]])
    check(t == "Orla\226\128\153s & Co" and a == "Ann B, Cy D", "epubs: title and authors read")

    -- finding files
    local root = TMP .. "/dev"
    for _, d in ipairs({ "", "/documents", "/documents/My Books", "/documents/b.sdr", "/koreader", "/koreader/x", "/.hidden", "/Readwise" }) do
        os.execute('mkdir -p "' .. root .. d .. '"')
    end
    local function put(path) local fh = io.open(root .. path, "w") fh:write("x") fh:close() end
    for _, f in ipairs({ "/documents/a.epub", "/documents/My Books/b.EPUB", "/documents/b.sdr/c.epub", "/koreader/x/help.epub",
        "/.hidden/d.epub", "/documents/._a.epub", "/documents/note.txt", "/Readwise/r.epub" }) do put(f) end
    local found = {}
    for _, e in ipairs(Epubs.find({ root .. "/Readwise", root, TMP .. "/none" }, function(p) return p end)) do table.insert(found, e.file:sub(#root + 1)) end
    table.sort(found)
    check(table.concat(found, " ") == "/Readwise/r.epub /documents/My Books/b.EPUB /documents/a.epub", "epubs: found once each, KOReader's and hidden ones left out")
    local reads = 0
    local function read() reads = reads + 1 return "T", "A" end
    local list = { { file = "/1", size = 1, mtime = 1 }, { file = "/2", size = 1, mtime = 1 } }
    local cache = Epubs.addInfo(list, nil, read)
    list[2].mtime = 2
    cache = Epubs.addInfo({ list[2] }, cache, read)
    check(reads == 3 and cache["/1"] == nil and list[2].title == "T", "epubs: only new and changed files are read")

    local ranked = Epubs.rank({ { file = "/dl", id = "x" }, { file = "/own" }, { file = "/old", opened = true, last_read = 5, highlights = 9 },
        { file = "/new", opened = true, last_read = 9 } })
    check(ranked[1].file == "/new" and ranked[2].file == "/old" and ranked[3].file == "/own" and ranked[4].file == "/dl",
        "epubs: last read first, then your own file")

    -- syncing
    local old = { locations = lib:get("locations"), docs = server.docs, download = api.downloadFile }
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:setQueue({})
    lib:set("locations", { new = true })
    local device, fetched = {}, {} -- device: files other than downloads, and what's known about any file
    api.downloadFile = function(url, path) table.insert(fetched, url) local fh = io.open(path, "w") fh:write("x") fh:close() return true end
    local own = root .. "/documents/a.epub"
    local function run()
        fetched = {}
        return Sync:new(lib, api, { epubs = function()
            local out = {}
            for file, info in pairs(device) do
                local e = { file = file, size = 1 }
                for k, v in pairs(info) do e[k] = v end
                if Sync.fileExists(file) then table.insert(out, e) end
            end
            for _, d in pairs(lib:allDocs()) do
                if d.file and Sync.fileExists(d.file) and not device[d.file] then table.insert(out, { file = d.file, size = 2, title = d.title, authors = d.author }) end
            end
            return out
        end, same_content = function(x, y) return x.md5 ~= nil and x.md5 == y.md5 end })
    end
    local function epub(id, title) return { id = id, title = title, author = "Nora Quill", location = "new", category = "epub",
        raw_source_url = id, saved_at = "2027-01-01", parent_id = NULL } end
    server.docs = { epub("01DUPa", "Orla\226\128\153s Day") }
    device[own] = { title = "Orla's Day", authors = "Nora Quill" }
    local st = run():syncAll()
    check(#fetched == 0 and lib:getDoc("01DUPa").file == nil and st.duplicates == 0, "epubs: a book that's already here isn't downloaded")
    check(run():findCopy(lib:getDoc("01DUPa")) == own, "epubs: Browse opens the copy that's here")
    -- both there, from an earlier version
    device[own] = nil
    run():syncAll()
    local dl = lib:getDoc("01DUPa").file
    check(#fetched == 1 and Sync.fileExists(dl), "epubs: downloaded when there's no other copy")
    device[own] = { title = "Orla's Day", authors = "Nora Quill" }
    device[dl] = { title = "x", opened = true, last_read = 3 }
    st = run():syncAll()
    check(st.copies_removed == 0 and st.duplicates == 1 and Sync.fileExists(dl) and Sync.fileExists(own), "epubs: an opened copy is never removed by a sync")
    device[dl] = nil
    st = run():syncAll()
    check(st.copies_removed == 1 and st.duplicates == 0 and not Sync.fileExists(dl) and Sync.fileExists(own), "epubs: unopened download removed, your file kept")
    run():syncAll()
    check(#fetched == 0, "epubs: and not downloaded again")
    -- the same file under another title
    lib:removeDoc("01DUPa")
    device[own] = { title = "Scan 0001", md5 = "m" }
    run():syncAll()
    dl = lib:getDoc("01DUPa").file
    device[dl] = { size = 1, md5 = "m" }
    st = run():syncAll()
    device[dl] = nil
    run():syncAll()
    check(st.copies_removed == 1 and #fetched == 0, "epubs: same file with another title removed, and not downloaded again")
    os.remove(own)
    run():syncAll()
    check(#fetched == 1, "epubs: downloaded again once the other copy is gone")
    -- the same book in Readwise twice
    put("/documents/a.epub") device[own] = nil
    server.docs = { epub("01DUPa", "Orla's Day"), epub("01DUPb", "Orla's Day") }
    st = run():syncAll()
    local n = (lib:getDoc("01DUPa").file and 1 or 0) + (lib:getDoc("01DUPb").file and 1 or 0)
    check(n == 1 and st.duplicates == 0, "epubs: saved to Readwise twice, one copy here")
    -- choosing a copy
    lib:getDoc("01DUPa").copy, lib:getDoc("01DUPb").copy = nil, nil
    dl = lib:getDoc("01DUPa").file or lib:getDoc("01DUPb").file
    device[own] = { title = "Orla's Day", opened = true, last_read = 1 }
    device[dl] = { opened = true, last_read = 2 }
    local s = run()
    local groups = s:duplicateEpubs()
    check(#groups == 1 and groups[1][1].file == dl and groups[1][1].id ~= nil and groups[1][2].id == nil, "epubs: choices, best first")
    check(s:removeCopy(groups[1][2], groups[1][1]) and not Sync.fileExists(own) and Sync.fileExists(dl), "epubs: the other one deleted")
    for id in pairs(lib:allDocs()) do lib:removeDoc(id) end
    lib:set("locations", old.locations)
    api.downloadFile, server.docs = old.download, old.docs
end

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
