--[[--
Online metadata sources for the metafetch plugin.

Google Books is the primary source (rich descriptions, no API key),
Open Library the fallback. All requests go through one throttled,
cached GET helper:

  * minimum 1.1s between any two network requests (global)
  * identifying User-Agent (Open Library asks for this)
  * responses cached on disk, so re-running a lookup costs nothing
  * one attempt per request, no retry storms

@module koplugin.metafetch.sources
--]]--

local DataStorage = require("datastorage")
local ffiutil = require("ffi/util")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local md5 = require("ffi/sha2").md5
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")
local util = require("util")

local USER_AGENT = "KOReader-metafetch/0.1 (on-device ebook metadata plugin)"
local MIN_INTERVAL = 1.1 -- seconds between requests
local CACHE_TTL = 7 * 24 * 3600
local COVER_TTL = 30 * 24 * 3600

local Sources = {
    last_request = 0,
}

local cache_dir = DataStorage:getDataDir() .. "/cache/metafetch"

-- ---------------------------------------------------------------------
-- throttled, cached GET
-- ---------------------------------------------------------------------

local function throttle()
    local now = socket.gettime()
    local wait = Sources.last_request + MIN_INTERVAL - now
    if wait > 0 then
        ffiutil.usleep(math.floor(wait * 1000000))
    end
    Sources.last_request = socket.gettime()
end

function Sources.get(url, ttl)
    util.makePath(cache_dir)
    local cfile = cache_dir .. "/" .. md5(url)
    local cattr = lfs.attributes(cfile)
    if cattr and cattr.mode == "file"
        and (os.time() - cattr.modification) < (ttl or CACHE_TTL) then
        local f = io.open(cfile, "rb")
        if f then
            local data = f:read("*a")
            f:close()
            if data and #data > 0 then
                return data
            end
        end
    end

    throttle()
    local sink = {}
    socketutil:set_timeout(15, 45)
    local code, _headers, status = socket.skip(1, http.request{
        url = url,
        method = "GET",
        headers = {
            ["User-Agent"] = USER_AGENT,
        },
        sink = ltn12.sink.table(sink),
    })
    socketutil:reset_timeout()

    if code ~= 200 then
        logger.warn("metafetch: HTTP failure", code, status, url)
        return nil, "HTTP " .. tostring(status or code)
    end
    local body = table.concat(sink)
    local f = io.open(cfile, "wb")
    if f then
        f:write(body)
        f:close()
    end
    return body
end

local function getJson(url, ttl)
    local body, err = Sources.get(url, ttl)
    if not body then return nil, err end
    local ok, json = pcall(rapidjson.decode, body)
    if not ok or type(json) ~= "table" then
        return nil, "bad JSON from server"
    end
    return json
end

-- ---------------------------------------------------------------------
-- text helpers
-- ---------------------------------------------------------------------

local function htmlToPlain(s)
    if not s then return s end
    s = s:gsub("<[bB][rR]%s*/?>", "\n")
    s = s:gsub("</[pP]>", "\n\n")
    s = s:gsub("<[^>]->", "")
    s = s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"')
    s = s:gsub("&#(%d+);", function(n) return string.char(tonumber(n) % 256) end)
    s = s:gsub("&nbsp;", " "):gsub("&amp;", "&")
    s = s:gsub("\n\n\n+", "\n\n")
    return s:gsub("^%s+", ""):gsub("%s+$", "")
end

local function tokenize(s)
    local set, count = {}, 0
    for w in tostring(s or ""):lower():gsub("[%p]", " "):gmatch("%S+") do
        if not set[w] then
            set[w] = true
            count = count + 1
        end
    end
    return set, count
end

-- fraction of query tokens present in the candidate
local function overlap(query, candidate)
    local qset, qcount = tokenize(query)
    if qcount == 0 then return 0 end
    local cset = tokenize(candidate)
    local hit = 0
    for w in pairs(qset) do
        if cset[w] then hit = hit + 1 end
    end
    return hit / qcount
end

--- Confidence that a candidate matches the query, 0..1
function Sources.score(q_title, q_author, candidate)
    local t = overlap(q_title, candidate.title or "")
    if not q_author or q_author == "" then
        return t
    end
    local a = overlap(q_author, table.concat(candidate.authors or {}, " "))
    return 0.7 * t + 0.3 * a
end

-- Google Books often encodes series in the title, e.g.
-- "Leviathan Wakes (The Expanse, #1)" or "... (The Expanse Book 1)"
local function extractSeries(title)
    if not title then return end
    local inner, idx = title:match("%(([^()]-),%s*#%s*(%d+%.?%d*)%)")
    if not inner then
        inner, idx = title:match("%(([^()]-)%s*#%s*(%d+%.?%d*)%)")
    end
    if not inner then
        inner, idx = title:match("%(([^()]-)%s+[Bb]ook%s+(%d+%.?%d*)%)")
    end
    if inner and inner ~= "" then
        local clean = title
        local st = title:find("(", 1, true)
        if st then
            clean = title:sub(1, st - 1):gsub("%s+$", "")
        end
        return inner, tonumber(idx), clean
    end
end

local function fixCoverUrl(url)
    if not url then return end
    url = url:gsub("^http:", "https:")
    url = url:gsub("&edge=curl", "")
    return url
end

local function pickGoogleCover(image_links)
    if type(image_links) ~= "table" then return end
    for _, k in ipairs({ "extraLarge", "large", "medium", "small", "thumbnail", "smallThumbnail" }) do
        if image_links[k] then
            return fixCoverUrl(image_links[k])
        end
    end
end

-- ---------------------------------------------------------------------
-- Google Books
-- ---------------------------------------------------------------------

local function googleSearch(title, author)
    local q = "intitle:" .. title
    if author and author ~= "" then
        q = q .. " inauthor:" .. author
    end
    local url = "https://www.googleapis.com/books/v1/volumes?maxResults=5&printType=books&q="
        .. util.urlEncode(q)
    local json = getJson(url)
    if not json or type(json.items) ~= "table" then return {} end

    local results = {}
    for _, item in ipairs(json.items) do
        local v = item.volumeInfo or {}
        if v.title then
            local series, series_index, clean_title = extractSeries(v.title)
            local c = {
                source = "google",
                id = item.id,
                title = clean_title or v.title,
                subtitle = v.subtitle,
                authors = v.authors or {},
                year = tostring(v.publishedDate or ""):match("%d%d%d%d"),
                description = v.description, -- plain text in list responses
                cover_url = pickGoogleCover(v.imageLinks),
                series = series,
                series_index = series_index,
            }
            table.insert(results, c)
        end
    end
    return results
end

local function googleDetails(c)
    local json = getJson("https://www.googleapis.com/books/v1/volumes/" .. c.id)
    if not json then return end
    local v = json.volumeInfo or {}
    -- detail endpoint descriptions are HTML and often longer
    if v.description then
        c.description = htmlToPlain(v.description)
    end
    local better = pickGoogleCover(v.imageLinks)
    if better then
        c.cover_url = better
    end
    if not c.series then
        local series, idx, clean = extractSeries(v.title)
        if series then
            c.series, c.series_index, c.title = series, idx, clean or c.title
        end
    end
end

-- ---------------------------------------------------------------------
-- Open Library
-- ---------------------------------------------------------------------

local function openLibrarySearch(title, author)
    local url = "https://openlibrary.org/search.json?limit=5"
        .. "&fields=key,title,author_name,first_publish_year,cover_i"
        .. "&title=" .. util.urlEncode(title)
    if author and author ~= "" then
        url = url .. "&author=" .. util.urlEncode(author)
    end
    local json = getJson(url)
    if not json or type(json.docs) ~= "table" then return {} end

    local results = {}
    for _, doc in ipairs(json.docs) do
        if doc.title and doc.key then
            table.insert(results, {
                source = "openlibrary",
                key = doc.key, -- "/works/OL12345W"
                title = doc.title,
                authors = doc.author_name or {},
                year = doc.first_publish_year and tostring(doc.first_publish_year),
                cover_url = doc.cover_i
                    and string.format("https://covers.openlibrary.org/b/id/%d-L.jpg", doc.cover_i),
            })
        end
    end
    return results
end

local function openLibraryDetails(c)
    local json = getJson("https://openlibrary.org" .. c.key .. ".json")
    if not json then return end
    local d = json.description
    if type(d) == "table" then d = d.value end
    if type(d) == "string" then
        c.description = htmlToPlain(d)
    end
end

-- ---------------------------------------------------------------------
-- public API
-- ---------------------------------------------------------------------

--- Search both sources. Google first (better descriptions), Open Library
-- appended as fallback candidates. Results carry a .confidence score.
function Sources.search(title, author)
    local results = googleSearch(title, author)
    local ol = openLibrarySearch(title, author)
    for _, c in ipairs(ol) do
        table.insert(results, c)
    end
    for _, c in ipairs(results) do
        c.confidence = Sources.score(title, author, c)
    end
    table.sort(results, function(a, b) return a.confidence > b.confidence end)
    return results
end

--- Fill in details (full description, better cover) for a chosen candidate.
function Sources.getDetails(c)
    local ok, err = pcall(function()
        if c.source == "google" then
            googleDetails(c)
        elseif c.source == "openlibrary" then
            openLibraryDetails(c)
        end
    end)
    if not ok then
        logger.warn("metafetch: getDetails failed:", err)
    end
    return c
end

--- Download a cover image; returns {data=, mime=, ext=} or nil.
function Sources.downloadCover(url)
    if not url then return end
    local body = Sources.get(url, COVER_TTL)
    if not body then return end
    if body:sub(1, 3) == "\255\216\255" then
        return { data = body, mime = "image/jpeg", ext = "jpg" }
    elseif body:sub(1, 8) == "\137PNG\r\n\026\n" then
        return { data = body, mime = "image/png", ext = "png" }
    end
    logger.warn("metafetch: cover URL did not return an image:", url)
end

return Sources
