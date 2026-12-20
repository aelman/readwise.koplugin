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

--- Build the article page.
-- @param images optional function(cleaned_html) -> html with local images; without it images are removed
function Html.build(entry, html_content, images)
    local content = clean(html_content, images ~= nil)
    if images then content = images(content) end
    local meta = {}
    if entry.author and entry.author ~= "" then table.insert(meta, escape(entry.author)) end
    if entry.site_name and entry.site_name ~= "" and entry.site_name ~= entry.author then
        table.insert(meta, escape(entry.site_name))
    end
    if entry.word_count then
        table.insert(meta, string.format("%d min", math.max(1, math.floor(entry.word_count / 230 + 0.5))))
    end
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
