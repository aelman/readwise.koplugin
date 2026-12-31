--[[--
Minimal client for the Readwise Books API (https://readwise.io/books_api, v1, experimental).

Every request returns: ok (bool), result (decoded JSON table, or error string), http_code.

@module readwisebooks.api
]]

local http = require("socket.http")
local ltn12 = require("ltn12")
local logger = require("logger")
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")

local BASE = "https://readwise.io/books/api/v1"
local MAX_RETRIES = 3
local USER_AGENT = "KOReader-Readwise-Books-Plugin/1.0"

local API = {}
API.__index = API

--- @param quick true for requests made while you're reading or the device is going to
--   sleep: shorter timeouts, and no waiting when rate limited
function API:new(token, quick)
    return setmetatable({ token = token, quick = quick }, self)
end

local function urlencode(str)
    return (tostring(str):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", string.byte(c)) end))
end

function API.buildQuery(params)
    local keys, parts = {}, {}
    for k in pairs(params or {}) do table.insert(keys, k) end
    table.sort(keys)
    for _, k in ipairs(keys) do
        table.insert(parts, urlencode(k) .. "=" .. urlencode(params[k]))
    end
    return #parts > 0 and ("?" .. table.concat(parts, "&")) or ""
end

--- Perform a request. `body` is a Lua table that is JSON-encoded.
-- @param no_wait true to return "rate_limited" right away instead of waiting
function API:request(method, path, body, no_wait)
    if not self.token or self.token == "" then return false, "no_token", nil end
    local url = path:match("^https?://") and path or (BASE .. path)
    local tries = (self.quick or no_wait) and 1 or MAX_RETRIES
    for attempt = 1, tries do
        local sink = {}
        local headers = {
            ["Authorization"] = "Token " .. self.token,
            ["Accept"] = "application/json",
            ["User-Agent"] = USER_AGENT,
        }
        local source
        if body ~= nil then
            local encoded = rapidjson.encode(body)
            headers["Content-Type"] = "application/json"
            headers["Content-Length"] = tostring(#encoded)
            source = ltn12.source.string(encoded)
        end
        if self.quick then
            socketutil:set_timeout(5, 10)
        else
            socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
        end
        logger.dbg("Readwise Books API:", method, url)
        local code, resp_headers, status = socket.skip(1, http.request{
            url = url, method = method, headers = headers, source = source, sink = ltn12.sink.table(sink),
        })
        socketutil:reset_timeout()
        if resp_headers == nil then
            logger.warn("Readwise Books API: network error", status or code)
            return false, "network_error", nil
        end
        if code == 429 and attempt < tries then
            local wait = tonumber(resp_headers["retry-after"] or resp_headers["Retry-After"]) or 30
            socket.sleep(math.min(math.max(wait, 1), 90))
        else
            local content = table.concat(sink)
            if code >= 200 and code < 300 then
                local ok, decoded = pcall(rapidjson.decode, content)
                return true, (ok and type(decoded) == "table") and decoded or {}, code
            end
            logger.warn("Readwise Books API: HTTP", code, method, url, content:sub(1, 300))
            if code == 401 then return false, "unauthorized", code end
            if code == 403 then return false, "forbidden", code end
            if code == 429 then return false, "rate_limited", code end
            return false, "http_error", code
        end
    end
    return false, "rate_limited", 429
end

--- JSON null fields become nil, so `field == nil` works.
local function dropNulls(t)
    for k, v in pairs(t) do if v == rapidjson.null then t[k] = nil end end
    return t
end

--- All books in the library (follows pagination).
-- @return ok, list_or_error
function API:listBooks(params)
    local all = {}
    local p = { limit = 1000 }
    for k, v in pairs(params or {}) do p[k] = v end
    local url = "/books" .. API.buildQuery(p)
    local pages = 0
    while url and pages < 50 do
        local ok, res = self:request("GET", url)
        if not ok then return false, res end
        for _, b in ipairs(res.results or {}) do table.insert(all, dropNulls(b)) end
        url = type(res.next) == "string" and res.next ~= "" and res.next or nil
        pages = pages + 1
    end
    return true, all
end

--- One book of the library. Returns ok, book (nil if it's no longer there) or error.
-- @param editions true to include its editions (the files and other sources it comes from)
function API:getBook(id, editions)
    local ok, res = self:request("GET", "/books" .. API.buildQuery({ ids = id,
        include_fields = editions and "editions" or nil }))
    if not ok then return false, res end
    local b = (res.results or {})[1]
    return true, b and b.id == id and dropNulls(b) or nil
end

--- Sessions of one or more books that started after `started_after` (ISO time).
-- @param book_ids an id or a list of ids
function API:listSessions(book_ids, started_after)
    if type(book_ids) ~= "table" then book_ids = { book_ids } end
    local all = {}
    for i = 1, #book_ids, 100 do
        local url = "/sessions" .. API.buildQuery({ started_after = started_after, limit = 1000,
            book_ids = table.concat(book_ids, ",", i, math.min(i + 99, #book_ids)) })
        local pages = 0
        while url do
            -- (a part of the list would look like the rest was never recorded)
            if pages >= 50 then return false, "too_many" end
            local ok, res = self:request("GET", url)
            if not ok then return false, res end
            for _, s in ipairs(res.results or {}) do table.insert(all, dropNulls(s)) end
            url = type(res.next) == "string" and res.next ~= "" and res.next or nil
            pages = pages + 1
        end
    end
    return true, all
end

--- POST/PATCH a batch endpoint in chunks of `size`; returns ok, per-item results (in order);
-- or false, error, the results so far and the HTTP code.
function API:batch(method, path, items, size)
    local results = {}
    for i = 1, #items, size do
        local chunk = {}
        for j = i, math.min(i + size - 1, #items) do table.insert(chunk, items[j]) end
        local ok, res, code = self:request(method, path, { items = chunk })
        if not ok then return false, res, results, code end
        for j = 1, #chunk do
            table.insert(results, (res.results or {})[j] or { status = "error", error = "missing result" })
        end
    end
    return true, results
end

--- Add books (10 per request). Items: { product = { isbn | title, author }, status = ... }
function API:createBooks(items) return self:batch("POST", "/books", items, 10) end
--- Change books (100 per request). Items: { id, status, started_reading_at, finished_reading_at }
function API:updateBooks(items) return self:batch("PATCH", "/books", items, 100) end
--- Record finished reading sessions (10 per request).
function API:createSessions(items) return self:batch("POST", "/sessions", items, 10) end

--- Merge an edition into another book of the library. Returns ok, error.
function API:moveEdition(edition_id, to_book_id)
    local ok, res = self:request("POST", "/grouping", { items = {
        { action = "move", edition_id = edition_id, to_book_id = to_book_id } } })
    if not ok then return false, res end
    local r = (res.results or {})[1]
    if r and r.status == "done" then return true end
    return false, "refused"
end

-- An uploaded EPUB is also a document in Readwise Reader, and that document's position is
-- where the Readwise apps open the book. These don't wait when rate limited.
local READER = "https://readwise.io/api/v3"

--- Your uploaded EPUBs in Reader. Returns ok, list of { id, title, reading_progress } or error.
function API:listReaderEpubs()
    local all, cursor = {}, nil
    for _ = 1, 20 do
        local ok, res = self:request("GET", READER .. "/list/" .. API.buildQuery({ category = "epub",
            pageCursor = cursor }), nil, true)
        if not ok then return false, res end
        for _, doc in ipairs(res.results or {}) do table.insert(all, dropNulls(doc)) end
        cursor = type(res.nextPageCursor) == "string" and res.nextPageCursor ~= "" and res.nextPageCursor or nil
        if not cursor then return true, all end
    end
    return false, "too_many"
end

--- One Reader document. Returns ok, document (nil if it's no longer there) or error.
function API:getReaderDoc(id)
    local ok, res = self:request("GET", READER .. "/list/" .. API.buildQuery({ id = id }), nil, true)
    if not ok then return false, res end
    local doc = (res.results or {})[1]
    return true, doc and doc.id == id and dropNulls(doc) or nil
end

--- Set a Reader document's position (0-1). Returns ok, error.
function API:setReaderProgress(id, position)
    return self:request("PATCH", READER .. "/update/" .. urlencode(id) .. "/", { reading_progress = position }, true)
end

--- Highlight a passage in a Reader document (or, if it's highlighted already, set its note).
-- Readwise refuses text that isn't in the document exactly like that.
-- @return ok, error, http_code
function API:createReaderHighlight(id, text, note)
    local ok, res, code = self:request("POST", READER .. "/save/", { parent_id = id, content = text,
        notes = note, saved_using = "koreader" }, true)
    return ok, res, code
end

--- Add highlights that aren't tied to a Reader document. Readwise leaves out ones it has
-- already, going by title, author, text and source_url.
-- @return ok, error, http_code
function API:createHighlights(items)
    return self:request("POST", "https://readwise.io/api/v2/highlights/", { highlights = items }, true)
end

--- Start uploading an EPUB. Readwise allows 10 an hour, so this doesn't wait when limited.
-- @return ok, { upload = { id }, upload_url, upload_headers } or error
function API:createUpload(file_name, size)
    local ok, res = self:request("POST", "/uploads", { items = { { file_name = file_name, size = size } } }, true)
    if not ok then return false, res end
    local r = (res.results or {})[1]
    if r and r.status == "created" and type(r.upload) == "table" and type(r.upload_url) == "string" then
        return true, r
    end
    return false, "refused"
end

--- Send a file to the address createUpload gave (it's not Readwise's own: no token here).
-- @param on_sent optional function(bytes sent so far), called often; it must not yield
function API:putFile(url, headers, file, size, on_sent)
    local fh = io.open(file, "rb")
    if not fh then return false, "cannot_open_file" end
    local h = { ["User-Agent"] = USER_AGENT }
    for k, v in pairs(type(headers) == "table" and headers or {}) do h[k:lower()] = tostring(v) end
    h["content-length"] = tostring(size)
    local sink, sent = {}, 0
    local function source()
        local chunk = fh:read(16384)
        if chunk then
            sent = sent + #chunk
            if on_sent then on_sent(sent) end
        end
        return chunk
    end
    -- no limit on the whole transfer (books can be large), only on standing still
    socketutil:set_timeout(30, -1)
    local ok, code, resp_headers, status = pcall(function()
        return socket.skip(1, http.request{
            url = url, method = "PUT", headers = h,
            source = source, sink = ltn12.sink.table(sink),
        })
    end)
    socketutil:reset_timeout()
    fh:close()
    if not ok or resp_headers == nil then
        logger.warn("Readwise Books API: upload failed", status or code)
        return false, "network_error"
    end
    if code >= 200 and code < 300 then return true end
    logger.warn("Readwise Books API: upload refused, HTTP", code)
    return false, "http_error"
end

--- Add an uploaded file to the library, on shelf `status`. Doing it twice does no harm.
function API:completeUpload(id, status)
    local ok, res = self:request("POST", "/uploads/complete", { items = { { id = id, status = status } } })
    if not ok then return false, res end
    local r = (res.results or {})[1]
    if r and (r.status == "processing" or r.status == "existing") then return true end
    return false, "refused"
end

--- Uploads by id. Returns ok, { [id] = upload } or error.
function API:getUploads(ids)
    local ok, res = self:request("GET", "/uploads" .. API.buildQuery({ ids = table.concat(ids, ","), limit = 100 }))
    if not ok then return false, res end
    local out = {}
    for _, u in ipairs(res.results or {}) do
        dropNulls(u)
        if u.book then dropNulls(u.book) end
        out[u.id] = u
    end
    return true, out
end

return API
