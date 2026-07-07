--[[--
Metadata fetcher plugin for KOReader.

Two modes:

  * Manual: pick an epub, search Google Books / Open Library, choose a
    match, review and edit the fields, apply. Metadata (title, authors,
    series, synopsis) and the cover are written INTO the epub itself.

  * Auto: watch a folder. Whenever new epubs appear (e.g. Z-library
    downloads), fetch metadata automatically. High-confidence matches
    are applied directly; uncertain ones are queued for manual review.

@module koplugin.metafetch
--]]--

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local LuaSettings = require("luasettings")
local MetaEpub = require("epub")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local PathChooser = require("ui/widget/pathchooser")
local Sources = require("sources")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local AUTO_CONFIDENCE = 0.6   -- auto-apply threshold
local SETTLE_SECONDS = 60     -- ignore files younger than this (may still be downloading)

local MetaFetch = WidgetContainer:extend{
    name = "metafetch",
    is_doc_only = false,
}

-- module-level so the FileManager and Reader instances share state
local scan_running = false

-- ---------------------------------------------------------------------
-- settings & bookkeeping
-- ---------------------------------------------------------------------

function MetaFetch:init()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/metafetch.lua")
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.settings:isTrue("auto_enabled") then
        UIManager:scheduleIn(25, function() self:autoScan() end)
    end
end

function MetaFetch:onDispatcherRegisterActions()
    Dispatcher:registerAction("metafetch_scan", {
        category = "none",
        event = "MetaFetchScan",
        title = _("Fetch metadata for new books"),
        general = true,
    })
end

function MetaFetch:onMetaFetchScan()
    self:autoScan(true)
    return true
end

function MetaFetch:onNetworkConnected()
    if self.settings:isTrue("auto_enabled") then
        UIManager:scheduleIn(10, function() self:autoScan() end)
    end
end

function MetaFetch:onResume()
    if self.settings:isTrue("auto_enabled") then
        UIManager:scheduleIn(20, function() self:autoScan() end)
    end
end

function MetaFetch:getSeen()
    return self.settings:readSetting("seen", {})
end

function MetaFetch:markSeen(path, status)
    local seen = self:getSeen()
    seen[path] = { size = lfs.attributes(path, "size") or 0, status = status }
    self.settings:saveSetting("seen", seen)
    self.settings:flush()
end

-- is this file currently open in the reader?
local function isBookOpen(path)
    local ReaderUI = require("apps/reader/readerui")
    local inst = ReaderUI.instance
    return inst and inst.document and inst.document.file == path
end

-- best-effort: invalidate the coverbrowser cache entry for this file
local function purgeBookInfoCache(path)
    local bim = package.loaded["bookinfomanager"]
    if bim and bim.deleteBookInfo then
        pcall(bim.deleteBookInfo, bim, path)
    end
end

local function fileManagerRefresh(self)
    if self.ui.file_chooser then
        pcall(function() self.ui.file_chooser:refreshPath() end)
    end
end

-- title guess from filename: strip extension, z-lib suffixes, separators
local function titleFromFilename(path)
    local name = path:match("([^/]+)$"):gsub("%.epub$", "")
    name = name:gsub("%s*%([Zz]%-?[Ll]ib[^)]*%)", "")
    name = name:gsub("[_%.]+", " ")
    return name:gsub("^%s+", ""):gsub("%s+$", "")
end

-- ---------------------------------------------------------------------
-- menu
-- ---------------------------------------------------------------------

function MetaFetch:addToMainMenu(menu_items)
    menu_items.metafetch = {
        text = _("Metadata fetcher"),
        sorting_hint = "more_tools",
        sub_item_table_func = function()
            return self:getMenuTable()
        end,
    }
end

function MetaFetch:getMenuTable()
    local watch = self.settings:readSetting("watch_folder")
    local items = {
        {
            text = _("Fetch metadata for a book…"),
            callback = function()
                self:pickBook()
            end,
        },
        {
            text_func = function()
                return T(_("Watched folder: %1"), watch or _("not set"))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local chooser = PathChooser:new{
                    title = _("Select folder to watch"),
                    select_directory = true,
                    select_file = false,
                    path = watch or G_reader_settings:readSetting("inbox_dir"),
                    onConfirm = function(dir_path)
                        self.settings:saveSetting("watch_folder", dir_path)
                        self.settings:flush()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                }
                UIManager:show(chooser)
            end,
        },
        {
            text = _("Automatically fetch for new books"),
            checked_func = function()
                return self.settings:isTrue("auto_enabled")
            end,
            callback = function()
                self.settings:toggle("auto_enabled")
                self.settings:flush()
            end,
        },
        {
            text = _("Download covers"),
            checked_func = function()
                return self.settings:nilOrTrue("fetch_covers")
            end,
            callback = function()
                if self.settings:nilOrTrue("fetch_covers") then
                    self.settings:saveSetting("fetch_covers", false)
                else
                    self.settings:saveSetting("fetch_covers", true)
                end
                self.settings:flush()
            end,
            separator = true,
        },
        {
            text = _("Scan watched folder now"),
            enabled_func = function() return watch ~= nil end,
            callback = function()
                self:autoScan(true)
            end,
        },
    }

    -- books flagged for manual review
    local review = {}
    for path, info in pairs(self:getSeen()) do
        if info.status == "review" and util.fileExists(path) then
            table.insert(review, path)
        end
    end
    if #review > 0 then
        table.sort(review)
        local sub = {}
        for _, path in ipairs(review) do
            table.insert(sub, {
                text = path:match("([^/]+)$"),
                callback = function()
                    self:manualFlow(path)
                end,
            })
        end
        table.insert(items, {
            text = T(_("Needs review (%1)"), #review),
            sub_item_table = sub,
        })
    end

    table.insert(items, {
        text = _("Help"),
        keep_menu_open = true,
        callback = function()
            UIManager:show(InfoMessage:new{
                text = _([[Fetches metadata (title, authors, series, synopsis) and covers from Google Books and Open Library and writes them directly into your EPUB files.

Manual: "Fetch metadata for a book…", pick the file, choose the right match, review, apply.

Auto: set a watched folder and enable auto-fetch. New epubs are picked up on startup, on resume, and when Wi-Fi connects. Confident matches are applied automatically; uncertain ones land under "Needs review".

Requests are throttled (1 per second) and cached, so it stays friendly to the metadata servers. The book must not be open while it's being modified.]]),
            })
        end,
    })
    return items
end

-- ---------------------------------------------------------------------
-- manual flow
-- ---------------------------------------------------------------------

function MetaFetch:pickBook()
    local chooser = PathChooser:new{
        title = _("Select a book"),
        select_file = true,
        select_directory = false,
        file_filter = function(filename)
            return filename:lower():match("%.epub$") ~= nil
        end,
        path = self.settings:readSetting("watch_folder")
            or G_reader_settings:readSetting("inbox_dir"),
        onConfirm = function(file_path)
            self:manualFlow(file_path)
        end,
    }
    UIManager:show(chooser)
end

function MetaFetch:manualFlow(path)
    if isBookOpen(path) then
        UIManager:show(InfoMessage:new{
            text = _("This book is currently open. Close it first, then fetch metadata from the file manager."),
        })
        return
    end
    local epub, err = MetaEpub.read(path)
    if not epub then
        UIManager:show(InfoMessage:new{ text = T(_("Could not read epub:\n%1"), err) })
        return
    end
    local current = MetaEpub.getMetadata(epub)
    epub = nil -- free memory; re-read at apply time

    local dialog
    dialog = MultiInputDialog:new{
        title = _("Search for book metadata"),
        fields = {
            { text = current.title or titleFromFilename(path), hint = _("Title") },
            { text = table.concat(current.authors or {}, ", "), hint = _("Author") },
        },
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Search"),
                is_enter_default = true,
                callback = function()
                    local fields = dialog:getFields()
                    UIManager:close(dialog)
                    Trapper:wrap(function()
                        self:searchAndChoose(path, fields[1], fields[2])
                    end)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function MetaFetch:searchAndChoose(path, title, author)
    if NetworkMgr:willRerunWhenOnline(function() self:searchAndChoose(path, title, author) end) then
        return
    end
    Trapper:info(_("Searching Google Books and Open Library…"))
    local results = Sources.search(title, author)
    Trapper:clear()
    if #results == 0 then
        UIManager:show(InfoMessage:new{ text = _("No results found. Try tweaking the title or author.") })
        return
    end

    local rows = {}
    local choice_dialog
    for i = 1, math.min(#results, 6) do
        local c = results[i]
        local label = c.title
        if c.authors and #c.authors > 0 then
            label = label .. " — " .. table.concat(c.authors, ", ")
        end
        if c.year then
            label = label .. " (" .. c.year .. ")"
        end
        label = label .. (c.source == "google" and "  [GB]" or "  [OL]")
        table.insert(rows, {{
            text = label,
            callback = function()
                UIManager:close(choice_dialog)
                Trapper:wrap(function()
                    self:previewCandidate(path, c)
                end)
            end,
        }})
    end
    choice_dialog = ButtonDialog:new{
        title = _("Select the correct book:"),
        buttons = rows,
    }
    UIManager:show(choice_dialog)
end

function MetaFetch:previewCandidate(path, c)
    Trapper:info(_("Fetching details…"))
    Sources.getDetails(c)
    Trapper:clear()

    local meta = {
        title = c.title,
        authors = c.authors or {},
        description = c.description,
        series = c.series,
        series_index = c.series_index,
    }

    local function preview_text()
        local lines = {
            T(_("Title: %1"), meta.title or ""),
            T(_("Authors: %1"), table.concat(meta.authors, ", ")),
        }
        if meta.series then
            table.insert(lines, T(_("Series: %1 #%2"), meta.series, meta.series_index or "?"))
        end
        table.insert(lines, "")
        table.insert(lines, meta.description or _("(no synopsis available)"))
        return table.concat(lines, "\n")
    end

    local viewer
    viewer = TextViewer:new{
        title = _("Fetched metadata"),
        text = preview_text(),
        buttons_table = {
            {
                {
                    text = _("Cancel"),
                    callback = function() UIManager:close(viewer) end,
                },
                {
                    text = _("Edit"),
                    callback = function()
                        UIManager:close(viewer)
                        self:editFields(path, c, meta)
                    end,
                },
                {
                    text = _("Apply"),
                    callback = function()
                        UIManager:close(viewer)
                        Trapper:wrap(function()
                            local ok, err = self:applyToBook(path, meta, c.cover_url, true)
                            if ok then
                                self:markSeen(path, "done")
                                fileManagerRefresh(self)
                                UIManager:show(InfoMessage:new{
                                    text = T(_("Metadata written to:\n%1"), path:match("([^/]+)$")),
                                })
                            else
                                UIManager:show(InfoMessage:new{
                                    text = T(_("Failed to write metadata:\n%1"), err),
                                })
                            end
                        end)
                    end,
                },
            },
        },
    }
    UIManager:show(viewer)
end

function MetaFetch:editFields(path, c, meta)
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Edit metadata before applying"),
        fields = {
            { text = meta.title or "", hint = _("Title") },
            { text = table.concat(meta.authors, ", "), hint = _("Authors (comma separated)") },
            { text = meta.series or "", hint = _("Series") },
            { text = meta.series_index and tostring(meta.series_index) or "", hint = _("Series index") },
        },
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Continue"),
                is_enter_default = true,
                callback = function()
                    local f = dialog:getFields()
                    UIManager:close(dialog)
                    meta.title = f[1] ~= "" and f[1] or meta.title
                    meta.authors = {}
                    for a in f[2]:gmatch("[^,]+") do
                        a = a:gsub("^%s+", ""):gsub("%s+$", "")
                        if a ~= "" then table.insert(meta.authors, a) end
                    end
                    meta.series = f[3] ~= "" and f[3] or nil
                    meta.series_index = tonumber(f[4])
                    Trapper:wrap(function()
                        self:previewCandidate2(path, c, meta)
                    end)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- re-show preview after editing (details already fetched)
function MetaFetch:previewCandidate2(path, c, meta)
    c.title = meta.title
    c.authors = meta.authors
    c.series = meta.series
    c.series_index = meta.series_index
    c.description = meta.description
    self:previewCandidate(path, c)
end

-- ---------------------------------------------------------------------
-- applying
-- ---------------------------------------------------------------------

--- Writes meta (+cover) into the epub at path.
function MetaFetch:applyToBook(path, meta, cover_url, show_progress)
    if isBookOpen(path) then
        return nil, _("book is currently open")
    end

    local cover
    if cover_url and self.settings:nilOrTrue("fetch_covers") then
        if show_progress then Trapper:info(_("Downloading cover…")) end
        cover = Sources.downloadCover(cover_url)
    end

    if show_progress then Trapper:info(_("Rewriting epub…")) end
    local epub, err = MetaEpub.read(path)
    if not epub then
        return nil, err
    end
    MetaEpub.updateMetadata(epub, meta)
    if cover then
        MetaEpub.setCover(epub, cover)
    end
    local ok, werr = MetaEpub.write(epub)
    if show_progress then Trapper:clear() end
    if not ok then
        return nil, werr
    end
    purgeBookInfoCache(path)
    return true
end

-- ---------------------------------------------------------------------
-- auto mode
-- ---------------------------------------------------------------------

function MetaFetch:findNewBooks(dir)
    local seen = self:getSeen()
    local now = os.time()
    local new_books = {}
    local function walk(d)
        local ok, iter, dir_obj = pcall(lfs.dir, d)
        if not ok then return end
        for entry in iter, dir_obj do
            if entry ~= "." and entry ~= ".." and not entry:match("^%.") then
                local fullpath = d .. "/" .. entry
                local mode = lfs.attributes(fullpath, "mode")
                if mode == "directory" then
                    if not entry:match("%.sdr$") then
                        walk(fullpath)
                    end
                elseif mode == "file" and entry:lower():match("%.epub$") then
                    if not seen[fullpath] then
                        local mtime = lfs.attributes(fullpath, "modification") or 0
                        if (now - mtime) >= SETTLE_SECONDS then
                            table.insert(new_books, fullpath)
                        end
                    end
                end
            end
        end
    end
    walk(dir)
    table.sort(new_books)
    return new_books
end

function MetaFetch:autoScan(manual_trigger)
    if scan_running then return end
    local watch = self.settings:readSetting("watch_folder")
    if not watch then
        if manual_trigger then
            UIManager:show(InfoMessage:new{ text = _("No watched folder set.") })
        end
        return
    end
    local new_books = self:findNewBooks(watch)
    if #new_books == 0 then
        if manual_trigger then
            UIManager:show(InfoMessage:new{ text = _("No new books in the watched folder.") })
        end
        return
    end
    if not NetworkMgr:isConnected() then
        if manual_trigger then
            NetworkMgr:promptWifiOn()
        end
        return -- files stay unseen; we'll retry on onNetworkConnected
    end

    scan_running = true
    UIManager:show(InfoMessage:new{
        text = T(_("Metadata fetcher: processing %1 new book(s)…"), #new_books),
        timeout = 3,
    })
    UIManager:forceRePaint()

    local done, review, failed = 0, 0, 0
    for _idx, path in ipairs(new_books) do
        local ok, err = pcall(function()
            local applied = self:autoProcess(path)
            if applied == true then
                done = done + 1
            elseif applied == "review" then
                review = review + 1
            else
                failed = failed + 1
            end
        end)
        if not ok then
            logger.warn("metafetch: auto processing failed for", path, err)
            self:markSeen(path, "error")
            failed = failed + 1
        end
    end
    scan_running = false
    fileManagerRefresh(self)

    local parts = {}
    if done > 0 then table.insert(parts, T(_("%1 updated"), done)) end
    if review > 0 then table.insert(parts, T(_("%1 need review (see Metadata fetcher menu)"), review)) end
    if failed > 0 then table.insert(parts, T(_("%1 failed"), failed)) end
    UIManager:show(InfoMessage:new{
        text = T(_("Metadata fetcher: %1."), table.concat(parts, ", ")),
    })
end

--- Returns true (applied), "review" (queued), or nil (error/skipped).
function MetaFetch:autoProcess(path)
    if isBookOpen(path) then
        return nil
    end
    local epub, err = MetaEpub.read(path)
    if not epub then
        logger.warn("metafetch:", path, err)
        self:markSeen(path, "error")
        return nil
    end
    local current = MetaEpub.getMetadata(epub)
    epub = nil

    local title = current.title or titleFromFilename(path)
    local author = table.concat(current.authors or {}, " ")
    local results = Sources.search(title, author)
    local best = results[1]

    if not best or best.confidence < AUTO_CONFIDENCE then
        self:markSeen(path, "review")
        return "review"
    end

    Sources.getDetails(best)
    local ok = self:applyToBook(path, {
        title = best.title,
        authors = best.authors,
        description = best.description,
        series = best.series,
        series_index = best.series_index,
    }, best.cover_url, false)
    if ok then
        self:markSeen(path, "done")
        return true
    else
        self:markSeen(path, "error")
        return nil
    end
end

return MetaFetch
