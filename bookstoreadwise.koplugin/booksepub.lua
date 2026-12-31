--[[--
Tells whether an EPUB file is free of copy protection (DRM), by looking inside it.

@module readwisebooks.epub
]]

local Epub = {}

-- Scrambled fonts are common in EPUBs without DRM
local FONT_ALGORITHMS = {
    ["http://www.idpf.org/2008/embedding"] = true,
    ["http://ns.adobe.com/pdf/enc#RC"] = true,
}

--- Whether an EPUB's META-INF/encryption.xml means its text is encrypted.
function Epub.isLocked(encryption_xml)
    if not encryption_xml then return false end
    local methods = 0
    for tag in encryption_xml:gmatch("<[^>]*EncryptionMethod[^>]*>") do
        if not tag:match("^</") then
            methods = methods + 1
            local algorithm = tag:match("Algorithm%s*=%s*[\"']([^\"']+)")
            if not FONT_ALGORITHMS[algorithm or ""] then return true end
        end
    end
    -- something is encrypted, but it doesn't say how
    return methods == 0 and encryption_xml:find("EncryptedData", 1, true) ~= nil
end

--- @return "ok", "locked", or "unreadable" (not an EPUB, damaged, or it can't be checked)
function Epub.check(file)
    local loaded, Archiver = pcall(require, "ffi/archiver")
    if not loaded or not Archiver.Reader then return "unreadable" end
    local reader = Archiver.Reader:new()
    local ok, result = pcall(function()
        if not reader:open(file) then return "unreadable" end
        local container, encryption
        for entry in reader:iterate() do
            if entry.path == "META-INF/container.xml" then container = true end
            if entry.path == "META-INF/encryption.xml" then encryption = true end
        end
        if reader.err or not container then return "unreadable" end
        local xml
        if encryption then
            xml = reader:extractToMemory("META-INF/encryption.xml")
            if not xml then return "unreadable" end
        end
        return Epub.isLocked(xml) and "locked" or "ok"
    end)
    pcall(reader.close, reader)
    return ok and result or "unreadable"
end

return Epub
