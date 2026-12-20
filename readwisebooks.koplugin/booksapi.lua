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

function API:new(token)
    return setmetatable({ token = token }, self)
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
function API:request(method, path, body)
    if not self.token or self.token == "" then return false, "no_token", nil end
    local url = path:match("^https?://") and path or (BASE .. path)
    for attempt = 1, MAX_RETRIES do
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
        socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
        logger.dbg("Readwise Books API:", method, url)
        local code, resp_headers, status = socket.skip(1, http.request{
            url = url, method = method, headers = headers, source = source, sink = ltn12.sink.table(sink),
        })
        socketutil:reset_timeout()
        if resp_headers == nil then
            logger.warn("Readwise Books API: network error", status or code)
            return false, "network_error", nil
        end
        if code == 429 and attempt < MAX_RETRIES then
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
            return false, "http_error", code
        end
    end
    return false, "rate_limited", 429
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
        for _, b in ipairs(res.results or {}) do table.insert(all, b) end
        url = type(res.next) == "string" and res.next ~= "" and res.next or nil
        pages = pages + 1
    end
    return true, all
end

--- POST/PATCH a batch endpoint in chunks of `size`; returns ok, per-item results (in order).
function API:batch(method, path, items, size)
    local results = {}
    for i = 1, #items, size do
        local chunk = {}
        for j = i, math.min(i + size - 1, #items) do table.insert(chunk, items[j]) end
        local ok, res = self:request(method, path, { items = chunk })
        if not ok then return false, res, results end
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

return API
