--[[--
Turns a Reader document's html_content into a standalone HTML file for KOReader.

@module readwise.html
]]

local Html = {}

local function escape(text)
    if not text then return "" end
    return (tostring(text):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end
Html.escape = escape

local CSS = [[
body { margin: 0 0.4em; line-height: 1.45; }
h1.rw-title { font-size: 1.5em; margin: 0.6em 0 0.2em 0; text-align: left; }
p.rw-meta { font-size: 0.85em; margin: 0 0 1.2em 0; font-style: italic; }
p.rw-source { font-size: 0.8em; margin-top: 2em; border-top: 1px solid black; padding-top: 0.4em; }
img { max-width: 100%; }
pre, code { font-size: 0.85em; white-space: pre-wrap; }
blockquote { margin: 0.5em 1em; font-style: italic; }
figure { margin: 0.5em 0; }
]]

--- Remove elements that are useless or harmful on an e-reader.
-- @param keep_images keep <img> tags (they are localized afterwards); otherwise drop them,
-- because the renderer can't load remote images and would show empty boxes
local function clean(html, keep_images)
    html = html:gsub("<[sS][cC][rR][iI][pP][tT].-</[sS][cC][rR][iI][pP][tT]%s*>", "")
    html = html:gsub("<[sS][tT][yY][lL][eE].-</[sS][tT][yY][lL][eE]%s*>", "")
    html = html:gsub("<[iI][fF][rR][aA][mM][eE].-</[iI][fF][rR][aA][mM][eE]%s*>", "")
    if not keep_images then
        html = html:gsub("<[iI][mM][gG][^>]*>", "")
        html = html:gsub("<[sS][oO][uU][rR][cC][eE][^>]*>", "")
    end
    -- Reader sometimes returns a full document; keep only the body
    local body = html:match("<[bB][oO][dD][yY][^>]*>(.*)</[bB][oO][dD][yY]>")
    return body or html
end
Html.clean = clean

-- Font sizes -----------------------------------------------------------------
-- Emails set their text in pixels. On an e-reader's sharp screen a pixel is tiny, and such
-- text ignores KOReader's font size. So they're made relative to it.

local BROWSER_SIZE = 16 -- px, for text without a size
local HIDDEN_SIZE = 2   -- px; up to this it's a trick to hide text, which should stay hidden
local VOID = { br = true, img = true, hr = true, input = true, meta = true, link = true, area = true,
    base = true, col = true, source = true, wbr = true }

--- A fixed size ("14px", "10.5pt") in pixels, or nil.
local function toPixels(value)
    local number, unit = value:lower():match("^%s*([%d%.]+)(p[xt])%f[^%w]")
    number = tonumber(number)
    return number and (unit == "pt" and number * 4 / 3 or number)
end

--- The size in a "font" shorthand ("bold 14px/20px Arial"), as it's written there.
local function shorthandSize(value)
    return value:lower():match("%f[%d%.][%d%.]+p[xt]%f[^%w]")
end

--- Call fn(property, value) for each declaration of a style attribute; it returns the
-- declaration's replacement, or nil to keep it.
local function mapStyle(style, fn)
    return (style:gsub("([%w%-]+)%s*:%s*([^;]*)", function(prop, value) return fn(prop:lower(), value) end))
end

local function mapStyles(html, fn)
    return (html:gsub("<%a[^>]*>", function(tag)
        return (tag:gsub("(%s[sS][tT][yY][lL][eE]%s*=%s*)([\"'])(.-)%2", function(attr, quote, style)
            return attr .. quote .. mapStyle(style, fn) .. quote
        end))
    end))
end

--- The size in pixels of most of the text.
local function mainSize(html)
    local stack, counts = { { size = BROWSER_SIZE } }, {}
    for closing, name, attrs, text in html:gmatch("<(/?)(%a[%w:]*)([^>]*)>([^<]*)") do
        name = name:lower()
        if closing == "/" then
            for i = #stack, 2, -1 do
                if stack[i].name == name then
                    for j = #stack, i, -1 do stack[j] = nil end
                    break
                end
            end
        elseif not VOID[name] and attrs:sub(-1) ~= "/" then
            local size = stack[#stack].size
            local _, style = attrs:match("%s[sS][tT][yY][lL][eE]%s*=%s*([\"'])(.-)%1")
            if style then
                mapStyle(style, function(prop, value)
                    size = prop == "font-size" and toPixels(value)
                        or prop == "font" and toPixels(shorthandSize(value) or "") or size
                end)
            end
            table.insert(stack, { name = name, size = size })
        end
        local size = stack[#stack].size
        if size > HIDDEN_SIZE then counts[size] = (counts[size] or 0) + #text:gsub("%s+", "") end
    end
    local best, most = BROWSER_SIZE, 0
    for size, n in pairs(counts) do
        if n > most or n == most and size > best then best, most = size, n end
    end
    return best
end

--- Make font sizes set in pixels or points relative to KOReader's font size: most of the text
-- gets that size, and headings and small print keep their proportion to it, within reason.
-- Line heights set that way are dropped, since lines would overlap. Only style attributes
-- change, so highlights and positions stay valid.
function Html.relativeSizes(html)
    if not html:find("%d[pP][xXtT]") then return html end
    local main = mainSize(html)
    local function relative(value)
        local px = toPixels(value)
        if not px or px <= HIDDEN_SIZE then return nil end
        local ratio = px / main
        if ratio > 0.9 and ratio < 1.1 then ratio = 1 end
        ratio = math.max(0.8, math.min(ratio, 2))
        return (string.format("%.2f", ratio):gsub("%.?0+$", "")) .. "rem"
    end
    return mapStyles(html, function(prop, value)
        if prop == "font-size" then
            local size = relative(value)
            return size and prop .. ":" .. size .. (value:find("!%s*important") and " !important" or "")
        elseif prop == "font" then
            local size = relative(shorthandSize(value) or "")
            -- the size, and the line height after a slash
            return size and prop .. ":" .. value:gsub("[%d%.]+[pP][xXtT]%s*/%s*[%d%.]+[%a%%]*", size, 1)
                :gsub("%f[%d%.][%d%.]+[pP][xXtT]", size, 1)
        elseif prop == "line-height" and toPixels(value) then
            return ""
        end
    end)
end

--- Estimated reading time in minutes, the same number Reader shows; nil when there are no words.
function Html.readingMinutes(word_count)
    if type(word_count) ~= "number" or word_count < 1 then return nil end
    return math.ceil(word_count / 265)
end

--- Build the article page.
-- @param images optional function(cleaned_html) -> html with local images; without it images are removed
function Html.build(entry, html_content, images)
    local content = Html.relativeSizes(clean(html_content, images ~= nil))
    if images then content = images(content) end
    local meta = {}
    if entry.author and entry.author ~= "" then table.insert(meta, escape(entry.author)) end
    if entry.site_name and entry.site_name ~= "" and entry.site_name ~= entry.author then
        table.insert(meta, escape(entry.site_name))
    end
    local minutes = Html.readingMinutes(entry.word_count)
    if minutes then table.insert(meta, minutes .. " min") end
    local source = entry.source_url or entry.url
    local parts = {
        '<?xml version="1.0" encoding="UTF-8"?>\n',
        '<!DOCTYPE html>\n<html xmlns="http://www.w3.org/1999/xhtml">\n<head>\n',
        '<meta http-equiv="Content-Type" content="text/html; charset=utf-8"/>\n',
        '<title>', escape(entry.title), '</title>\n',
        entry.author and ('<meta name="author" content="' .. escape(entry.author) .. '"/>\n') or "",
        '<style type="text/css">', CSS, '</style>\n</head>\n<body>\n',
        '<h1 class="rw-title">', escape(entry.title), '</h1>\n',
        #meta > 0 and ('<p class="rw-meta">' .. table.concat(meta, " · ") .. '</p>\n') or "",
        '<div class="rw-content">\n', content, '\n</div>\n',
        source and ('<p class="rw-source">Source: ' .. escape(source) .. '</p>\n') or "",
        '</body>\n</html>\n',
    }
    return table.concat(parts)
end

--- Make a filesystem-safe base name (no extension), at most `limit` bytes.
function Html.safeName(title, limit)
    limit = limit or 80
    local name = tostring(title or "Untitled")
    name = name:gsub('[%c\\/:%*%?"<>|]', " "):gsub("%s+", " "):gsub("^[%s%.]+", ""):gsub("[%s%.]+$", "")
    if name == "" then name = "Untitled" end
    if #name > limit then
        name = name:sub(1, limit)
        -- don't cut a UTF-8 sequence in half
        while #name > 0 do
            local last = name:byte(#name)
            if last < 0x80 then break end
            if last >= 0xC0 then name = name:sub(1, -2) break end
            -- continuation byte: find the lead byte
            local i = #name
            while i > 0 and name:byte(i) >= 0x80 and name:byte(i) < 0xC0 do i = i - 1 end
            local lead = name:byte(i)
            local need = lead >= 0xF0 and 4 or lead >= 0xE0 and 3 or 2
            if #name - i + 1 == need then break end
            name = name:sub(1, i - 1)
            break
        end
        name = name:gsub("%s+$", "")
    end
    return name
end

return Html
