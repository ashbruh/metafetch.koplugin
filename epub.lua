--[[--
EPUB metadata surgery for the metafetch plugin.

An EPUB is a zip. We read every entry into memory with libarchive,
edit the OPF with conservative string surgery (only the fields asked
for are touched, everything else stays byte-identical), optionally
swap/add the cover image, then rewrite the whole zip to a temp file
and atomically rename it over the original.

@module koplugin.metafetch.epub
--]]--

local Archiver = require("ffi/archiver")
local logger = require("logger")
local util = require("util")

local MetaEpub = {}

-- ---------------------------------------------------------------------
-- small helpers
-- ---------------------------------------------------------------------

local function xmlEscape(s)
    s = tostring(s)
    s = s:gsub("&", "&amp;")
    s = s:gsub("<", "&lt;")
    s = s:gsub(">", "&gt;")
    s = s:gsub('"', "&quot;")
    return s
end

local function xmlUnescape(s)
    if not s then return s end
    s = s:gsub("&lt;", "<")
    s = s:gsub("&gt;", ">")
    s = s:gsub("&quot;", '"')
    s = s:gsub("&apos;", "'")
    s = s:gsub("&#(%d+);", function(n) return string.char(tonumber(n) % 256) end)
    s = s:gsub("&amp;", "&")
    return s
end

-- get an attribute value out of a raw tag string, regardless of
-- attribute order or quote style
local function attr(tag, name)
    return tag:match(name .. '%s*=%s*"([^"]*)"')
        or tag:match(name .. "%s*=%s*'([^']*)'")
end

-- replace first plain (non-pattern) occurrence
local function plainReplace(s, old, new)
    local st, en = s:find(old, 1, true)
    if not st then return s, false end
    return s:sub(1, st - 1) .. new .. s:sub(en + 1), true
end

-- resolve "dir/../file" style relative paths inside the zip
local function normalizePath(p)
    local parts = {}
    for part in p:gmatch("[^/]+") do
        if part == ".." then
            table.remove(parts)
        elseif part ~= "." then
            table.insert(parts, part)
        end
    end
    return table.concat(parts, "/")
end

local function dirname(p)
    return p:match("(.*/)") or ""
end

-- ---------------------------------------------------------------------
-- reading
-- ---------------------------------------------------------------------

--- Reads a whole epub into memory.
-- @treturn table {path=, order={paths}, contents={[path]=bytes}, opf_path=}
function MetaEpub.read(path)
    local reader = Archiver.Reader:new()
    if not reader:open(path) then
        return nil, "cannot open archive: " .. tostring(reader.err)
    end
    local order, contents = {}, {}
    for entry in reader:iterate() do
        if entry.mode == "file" then
            local data = reader:extractToMemory(entry.path)
            if data == nil then
                local err = tostring(reader.err)
                reader:close()
                return nil, "failed to read entry " .. entry.path .. ": " .. err
            end
            table.insert(order, entry.path)
            contents[entry.path] = data
        end
    end
    reader:close()

    local container = contents["META-INF/container.xml"]
    if not container then
        return nil, "no META-INF/container.xml — not a valid epub"
    end
    local opf_path = container:match('full%-path%s*=%s*"([^"]*)"')
        or container:match("full%-path%s*=%s*'([^']*)'")
    if not opf_path or not contents[opf_path] then
        return nil, "OPF file not found in epub"
    end
    return {
        path = path,
        order = order,
        contents = contents,
        opf_path = opf_path,
    }
end

--- Extracts current title/authors from the OPF (no rendering engine needed).
function MetaEpub.getMetadata(epub)
    local opf = epub.contents[epub.opf_path]
    local meta = { authors = {} }
    local title = opf:match("<dc:title[^>]*>%s*(.-)%s*</dc:title>")
    if title and title ~= "" then
        meta.title = xmlUnescape(title)
    end
    for a in opf:gmatch("<dc:creator[^>]*>%s*(.-)%s*</dc:creator>") do
        if a ~= "" then
            table.insert(meta.authors, xmlUnescape(a))
        end
    end
    local series = opf:match('<meta[^>]*name%s*=%s*"calibre:series"[^>]*>')
    if series then
        meta.series = xmlUnescape(attr(series, "content") or "")
    end
    return meta
end

-- ---------------------------------------------------------------------
-- OPF editing
-- ---------------------------------------------------------------------

--- Applies new metadata to the OPF.
-- meta = { title=, authors={}, description=, series=, series_index= }
-- Only fields that are present and non-empty are touched.
function MetaEpub.updateMetadata(epub, meta)
    local opf = epub.contents[epub.opf_path]
    local n

    if meta.title and meta.title ~= "" then
        local esc = xmlEscape(meta.title)
        opf, n = opf:gsub("(<dc:title[^>]*>).-(</dc:title>)",
            function(a, b) return a .. esc .. b end, 1)
        if n == 0 then
            opf = opf:gsub("(<metadata[^>]*>)",
                function(t) return t .. "\n    <dc:title>" .. esc .. "</dc:title>" end, 1)
        end
    end

    if meta.authors and #meta.authors > 0 then
        opf = opf:gsub("[ \t]*<dc:creator[^>]*/>%s*\n?", "")
        opf = opf:gsub("[ \t]*<dc:creator[^>]*>.-</dc:creator>%s*\n?", "")
        local tags = {}
        for _, a in ipairs(meta.authors) do
            table.insert(tags, "\n    <dc:creator>" .. xmlEscape(a) .. "</dc:creator>")
        end
        local ins = table.concat(tags)
        opf, n = opf:gsub("(</dc:title>)", function(t) return t .. ins end, 1)
        if n == 0 then
            opf = opf:gsub("(<metadata[^>]*>)", function(t) return t .. ins end, 1)
        end
    end

    if meta.description and meta.description ~= "" then
        local esc = xmlEscape(meta.description)
        opf, n = opf:gsub("(<dc:description[^>]*>).-(</dc:description>)",
            function(a, b) return a .. esc .. b end, 1)
        if n == 0 then
            opf = opf:gsub("(</metadata>)",
                function(t) return "    <dc:description>" .. esc .. "</dc:description>\n" .. t end, 1)
        end
    end

    if meta.series and meta.series ~= "" then
        -- calibre-convention series meta; KOReader's crengine reads these
        opf = opf:gsub('[ \t]*<meta[^>]*name%s*=%s*"calibre:series_index"[^>]*/>%s*\n?', "")
        opf = opf:gsub('[ \t]*<meta[^>]*name%s*=%s*"calibre:series"[^>]*/>%s*\n?', "")
        local block = '    <meta name="calibre:series" content="' .. xmlEscape(meta.series) .. '"/>\n'
        if meta.series_index then
            block = block .. '    <meta name="calibre:series_index" content="'
                .. tostring(meta.series_index) .. '"/>\n'
        end
        opf = opf:gsub("(</metadata>)", function(t) return block .. t end, 1)
    end

    epub.contents[epub.opf_path] = opf
end

-- ---------------------------------------------------------------------
-- cover
-- ---------------------------------------------------------------------

-- Finds the current cover image entry, epub3-style first, then epub2.
-- @treturn string zip path of the cover image (or nil)
-- @treturn string the raw <item> tag for it (or nil)
function MetaEpub.findCover(epub)
    local opf = epub.contents[epub.opf_path]
    local cover_href, cover_tag

    for tag in opf:gmatch("<item[^>]->") do
        local props = attr(tag, "properties")
        if props and props:find("cover%-image") then
            cover_href, cover_tag = attr(tag, "href"), tag
            break
        end
    end
    if not cover_href then
        local cover_id
        for tag in opf:gmatch("<meta[^>]->") do
            if (attr(tag, "name") or "") == "cover" then
                cover_id = attr(tag, "content")
                break
            end
        end
        if cover_id then
            for tag in opf:gmatch("<item[^>]->") do
                if attr(tag, "id") == cover_id then
                    cover_href, cover_tag = attr(tag, "href"), tag
                    break
                end
            end
        end
    end
    if not cover_href then return end

    local zip_path = normalizePath(dirname(epub.opf_path) .. util.urlDecode(cover_href))
    if epub.contents[zip_path] then
        return zip_path, cover_tag
    end
end

--- Replaces (or adds) the cover image.
-- image = { data = bytes, mime = "image/jpeg"|"image/png", ext = "jpg"|"png" }
function MetaEpub.setCover(epub, image)
    local zip_path, item_tag = MetaEpub.findCover(epub)
    local opf = epub.contents[epub.opf_path]

    if zip_path then
        epub.contents[zip_path] = image.data
        -- keep the declared media-type honest
        if item_tag and attr(item_tag, "media-type") ~= image.mime then
            local new_tag = item_tag:gsub('media%-type%s*=%s*"[^"]*"',
                'media-type="' .. image.mime .. '"')
            opf = plainReplace(opf, item_tag, new_tag)
        end
    else
        local rel = "cover-metafetch." .. image.ext
        local new_path = normalizePath(dirname(epub.opf_path) .. rel)
        epub.contents[new_path] = image.data
        table.insert(epub.order, new_path)
        opf = opf:gsub("(</manifest>)", function(t)
            return '    <item id="metafetch-cover" href="' .. rel
                .. '" media-type="' .. image.mime .. '" properties="cover-image"/>\n' .. t
        end, 1)
        opf = opf:gsub('[ \t]*<meta[^>]*name%s*=%s*"cover"[^>]*/>%s*\n?', "")
        opf = opf:gsub("(</metadata>)", function(t)
            return '    <meta name="cover" content="metafetch-cover"/>\n' .. t
        end, 1)
    end

    epub.contents[epub.opf_path] = opf
    return true
end

-- ---------------------------------------------------------------------
-- writing
-- ---------------------------------------------------------------------

--- Rewrites the epub in place (via temp file + atomic rename).
function MetaEpub.write(epub)
    local tmp = epub.path .. ".metafetch.tmp"
    os.remove(tmp)

    local w = Archiver.Writer:new()
    if not w:open(tmp, "zip") then
        return nil, "cannot create archive: " .. tostring(w.err)
    end

    -- spec: mimetype must be the first entry, stored uncompressed
    w:setZipCompression("store")
    local mimetype = epub.contents["mimetype"] or "application/epub+zip"
    if not w:addFileFromMemory("mimetype", mimetype) then
        local err = tostring(w.err)
        w:close()
        os.remove(tmp)
        return nil, "write failed (mimetype): " .. err
    end
    w:setZipCompression("deflate")

    for _, p in ipairs(epub.order) do
        if p ~= "mimetype" then
            if not w:addFileFromMemory(p, epub.contents[p]) then
                local err = tostring(w.err)
                w:close()
                os.remove(tmp)
                return nil, "write failed (" .. p .. "): " .. err
            end
        end
    end
    w:close()

    -- paranoia: make sure the temp file is sane before replacing
    local f = io.open(tmp, "rb")
    if not f then
        return nil, "temp file missing after write"
    end
    local size = f:seek("end")
    f:close()
    if not size or size < 100 then
        os.remove(tmp)
        return nil, "temp file suspiciously small, keeping original"
    end

    local ok, err = os.rename(tmp, epub.path)
    if not ok then
        os.remove(tmp)
        return nil, "rename failed: " .. tostring(err)
    end
    logger.info("metafetch: rewrote", epub.path)
    return true
end

return MetaEpub
