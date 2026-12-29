--[[--
Minimal client for the Readwise Reader (v3) and Readwise highlights (v2) APIs.

Every request returns: ok (bool), result (decoded JSON table, or error string), http_code.

@module readwise.api
]]

local http = require("socket.http")
local ltn12 = require("ltn12")
local logger = require("logger")
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")

local BASE = "https://readwise.io"
local MAX_RETRIES = 3
local USER_AGENT = "KOReader-Readwise-Plugin/1.0"

local API = {}
API.__index = API

function API:new(token)
    return setmetatable({ token = token }, self)
end

local function urlencode(str)
    str = tostring(str)
    return (str:gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function buildQuery(params)
    local parts = {}
    -- sorted for deterministic URLs (helps testing)
    local keys = {}
    for k in pairs(params or {}) do table.insert(keys, k) end
    table.sort(keys)
    for _, k in ipairs(keys) do
        local v = params[k]
        if v ~= nil and v ~= false then
            table.insert(parts, urlencode(k) .. "=" .. urlencode(v == true and "true" or v))
        end
    end
    if #parts == 0 then return "" end
    return "?" .. table.concat(parts, "&")
end
API.buildQuery = buildQuery

local function sleep(seconds)
    -- socket.sleep is always available in KOReader's luasocket
    socket.sleep(seconds)
end

--- Perform a request. `body` is a Lua table that is JSON-encoded.
-- @param mode nil, "large" (long timeouts), or "quick" (short timeouts, no waiting
--   when rate limited: for requests made while you're reading)
function API:request(method, path, body, mode)
    if not self.token or self.token == "" then
        return false, "no_token", nil
    end
    local url = path:match("^https?://") and path or (BASE .. path)

    local tries = mode == "quick" and 1 or MAX_RETRIES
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

        if mode == "large" then
            -- list pages with HTML content can be several MB
            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        elseif mode == "quick" then
            socketutil:set_timeout(5, 10)
        else
            socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
        end
        logger.dbg("Readwise API:", method, url)
        local code, resp_headers, status = socket.skip(1, http.request{
            url = url,
            method = method,
            headers = headers,
            source = source,
            sink = ltn12.sink.table(sink),
        })
        socketutil:reset_timeout()

        if resp_headers == nil then
            logger.warn("Readwise API: network error", status or code)
            return false, "network_error", nil
        end

        if code == 429 and attempt < tries then
            local wait = tonumber(resp_headers["retry-after"] or resp_headers["Retry-After"]) or 30
            wait = math.min(math.max(wait, 1), 90)
            logger.info("Readwise API: rate limited, waiting", wait, "s")
            sleep(wait)
        else
            local content = table.concat(sink)
            if code >= 200 and code < 300 then
                if content == "" then
                    return true, {}, code
                end
                local ok, decoded = pcall(rapidjson.decode, content)
                if ok and decoded ~= nil then
                    return true, decoded, code
                end
                return true, {}, code
            end
            logger.warn("Readwise API: HTTP", code, method, url, content:sub(1, 300))
            return false, "http_error", code
        end
    end
    return false, "rate_limited", 429
end

--- Returns true if the token is valid.
function API:checkAuth()
    local ok, _, code = self:request("GET", "/api/v2/auth/")
    return ok and code == 204, code
end

--- List documents, following pagination.
-- @param params table: location, updatedAfter, category, id, withHtmlContent, withRawSourceUrl
-- @param on_page optional function(page_results, page_no) -> return false to abort
-- @return ok, list_or_error
function API:listDocuments(params, on_page)
    local all = {}
    local cursor
    local page_no = 0
    repeat
        local p = {}
        for k, v in pairs(params or {}) do p[k] = v end
        p.pageCursor = cursor
        local ok, result = self:request("GET", "/api/v3/list/" .. buildQuery(p), nil, "large")
        if not ok then return false, result end
        page_no = page_no + 1
        local results = result.results or {}
        for _, doc in ipairs(results) do
            -- highlights and notes are also "documents"; skip them
            if doc.parent_id == nil or doc.parent_id == rapidjson.null then
                table.insert(all, doc)
            end
        end
        if on_page then
            local r = on_page(results, page_no)
            if r == false then return false, "aborted" end
            if r == "stop" then return true, all end -- caller has enough
        end
        cursor = result.nextPageCursor
        if cursor == rapidjson.null then cursor = nil end
    until not cursor
    return true, all
end

--- Titles of the uploaded files whose book is on the Finished or Did not finish shelf in
-- Readwise Books.
-- @return ok, list_or_error
function API:listFinishedUploads()
    local titles = {}
    for _, shelf in ipairs({ "finished", "did_not_finish" }) do
        local url = "/books/api/v1/books" .. buildQuery({ status = shelf, include_fields = "editions", limit = 1000 })
        local pages = 0
        while url and pages < 20 do
            local ok, res = self:request("GET", url, nil, "large")
            if not ok then return false, res end
            for _, book in ipairs(type(res.results) == "table" and res.results or {}) do
                for _, e in ipairs(type(book.editions) == "table" and book.editions or {}) do
                    if e.kind == "upload" and type(e.title) == "string" then table.insert(titles, e.title) end
                end
            end
            url = type(res.next) == "string" and res.next ~= "" and res.next or nil
            pages = pages + 1
        end
    end
    return true, titles
end

--- Fetch a single document with its HTML content.
function API:getDocument(id)
    local ok, list = self:listDocuments({ id = id, withHtmlContent = true, withRawSourceUrl = true })
    if not ok then return false, list end
    if not list[1] then return false, "not_found" end
    return true, list[1]
end

--- Reader's current position (0-1) in a document, or nil if it can't be fetched quickly.
function API:getProgress(id)
    local ok, result = self:request("GET", "/api/v3/list/" .. buildQuery({ id = id }), nil, "quick")
    local doc = ok and type(result.results) == "table" and result.results[1]
    if doc and type(doc.reading_progress) == "number" then return doc.reading_progress end
    return nil
end

--- PATCH /api/v3/update/<id>/  (location, reading_progress, seen, ...)
-- @param mode see API:request
function API:updateDocument(id, fields, mode)
    return self:request("PATCH", "/api/v3/update/" .. urlencode(id) .. "/", fields, mode)
end

--- Save a web page to Reader, which fetches it itself.
-- The API has no "shortlist" here: move the document afterwards with updateDocument.
-- @return ok, { id, url } or error, code (201: new, 200: it was already in Reader)
function API:saveUrl(url, mode)
    return self:request("POST", "/api/v3/save/", { url = url, saved_using = "koreader" }, mode)
end

--- Create a highlight attached to a Reader document.
-- Readwise requires `content` to match the document text exactly.
function API:createReaderHighlight(parent_id, content, note)
    return self:request("POST", "/api/v3/save/", {
        parent_id = parent_id,
        content = content,
        notes = note,
        saved_using = "koreader",
    })
end

--- Fallback: create a highlight through the classic Readwise v2 API.
function API:createV2Highlights(highlights)
    return self:request("POST", "/api/v2/highlights/", { highlights = highlights })
end

--- Download an arbitrary URL (e.g. raw_source_url for PDF/EPUB) to a file.
function API.downloadFile(url, filepath)
    local fh = io.open(filepath, "wb")
    if not fh then return false, "cannot_open_file" end
    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
    local code, headers, status = socket.skip(1, http.request{
        url = url,
        method = "GET",
        headers = { ["User-Agent"] = USER_AGENT },
        sink = ltn12.sink.file(fh),
    })
    socketutil:reset_timeout()
    if headers == nil or code ~= 200 then
        os.remove(filepath)
        logger.warn("Readwise: file download failed", code, status)
        return false, "download_failed"
    end
    return true
end

local function resolveLocation(location, base)
    if location:match("^[hH][tT][tT][pP][sS]?://") then return location end
    if location:sub(1, 2) == "//" then return (base:match("^(%a+):") or "https") .. ":" .. location end
    local origin = base:match("^(%a+://[^/]+)")
    if origin and location:sub(1, 1) == "/" then return origin .. location end
    return nil
end

--- Download a (small) file into memory, e.g. an image. Follows up to 5 redirects.
-- @return data | nil, err
function API.fetchBytes(url, max_bytes)
    for _ = 1, 6 do
        local chunks, size, too_big = {}, 0, false
        local sink = function(chunk)
            if chunk then
                size = size + #chunk
                if size > max_bytes then
                    too_big = true
                    return nil, "too_big"
                end
                chunks[#chunks + 1] = chunk
            end
            return 1
        end
        socketutil:set_timeout(10, 30)
        local ok, code, headers = pcall(function()
            return socket.skip(1, http.request{
                url = url,
                method = "GET",
                redirect = false,
                headers = { ["User-Agent"] = "Mozilla/5.0 (KOReader; Readwise plugin)", ["Accept"] = "image/*" },
                sink = sink,
            })
        end)
        socketutil:reset_timeout()
        if too_big then return nil, "too_big" end
        if not ok or headers == nil then return nil, "network_error" end
        if code == 200 then return table.concat(chunks) end
        local location = (code == 301 or code == 302 or code == 303 or code == 307 or code == 308)
            and (headers.location or headers.Location)
        if not location then return nil, "http_" .. tostring(code) end
        url = resolveLocation(location, url)
        if not url then return nil, "bad_redirect" end
    end
    return nil, "too_many_redirects"
end

return API
