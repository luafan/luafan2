-- Static files rely on the OS page cache; only CPU-expensive gzip output is retained.
-- Each request checks existence and reads current bytes, including conditional requests.
local fan = require "fan"
local lru = require "lru"
local mimetypes = require "mimetypes"
local config = require "config"
local posix, crypto, zlib = fan.posix, fan.crypto, fan.zlib
local maximum, budget = 1024, 100 * 1024 * 1024
local gzip_cache

local function rebuild(old)
    local cache = lru.new(math.max(1, maximum), budget)
    if old and maximum > 0 then
        local entries = {}
        for key, value in old:pairs() do entries[#entries + 1] = {key, value} end
        for i = #entries, 1, -1 do
            local entry = entries[i]
            if #entry[2].body <= budget then cache:set(entry[1], entry[2], #entry[2].body) end
        end
    end
    return cache
end
local function reset_cache() gzip_cache = rebuild() end
reset_cache()
local ok_manager, manager = pcall(require, "cache_manager")
if ok_manager then
    manager.register("webfile.gzip_cache", {label = "Static gzip bodies", default = 1024,
        description = "Compressed output only; source bytes are read on every request. Disk files are not deleted."}, {
        stats = function() local stats = gzip_cache:stats(); stats.max_size = maximum; return stats end,
        clear = reset_cache,
        resize = function(value)
            if value ~= maximum then maximum = value; gzip_cache = rebuild(gzip_cache) end
        end,
    })
end

local function html_escape(value)
    return value:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
        :gsub('"', "&quot;"):gsub("'", "&#39;")
end
local function accepts_encoding(value, wanted)
    if type(value) ~= "string" then return wanted == "identity" end
    local wildcard
    for part in value:lower():gmatch("[^,]+") do
        local coding = part:match("^%s*([^;%s]+)")
        local quality = tonumber(part:match(";%s*q%s*=%s*([%d.]+)")) or 1
        if coding == wanted then return quality > 0 end
        if coding == "*" then wildcard = quality > 0 end
    end
    -- Identity is acceptable by default unless explicitly excluded by *;q=0.
    if wanted == "identity" then return wildcard ~= false end
    return wildcard == true
end
local function read_body(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local body = file:read("*a")
    file:close()
    return body
end
local function compressed(path, body, digest)
    local entry = gzip_cache:get(path)
    if entry and entry.digest == digest then return entry.body end
    -- A mismatched digest is never served, even when size/mtime did not change.
    gzip_cache:delete(path)
    local ok, zipped = pcall(zlib.gzip_compress, body)
    if not ok or type(zipped) ~= "string" then return nil end
    if maximum > 0 and #zipped <= budget then
        gzip_cache:set(path, {body = zipped, digest = digest}, #zipped)
    end
    return zipped
end
local function matches_etag(value, etag)
    if type(value) ~= "string" then return false end
    for candidate in value:gmatch("[^,]+") do
        candidate = candidate:match("^%s*(.-)%s*$")
        if candidate == "*" or candidate:gsub("^W/", "") == etag:gsub("^W/", "") then return true end
    end
    return false
end
local function web(req, resp)
    local parts = {config.webroot}
    for segment in req.path:gmatch("[^/]+") do
        local decoded = segment:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
        if decoded:find("\0", 1, true) or decoded:find("/", 1, true) then
            return resp:reply(400, "Invalid Request", "")
        end
        if decoded == ".." then
            if #parts == 1 then return resp:reply(400, "Invalid Request", "") end
            table.remove(parts)
        elseif decoded ~= "." then parts[#parts + 1] = decoded end
    end
    local path = table.concat(parts, "/")
    local attr = posix.stat(path)
    if not attr then
        gzip_cache:delete(path)
        return resp:reply(404, "Not Found", "Not Found")
    end
    if attr.mode == "directory" then
        local index = path .. "/" .. (config.directory_index or "index.html")
        local index_attr = posix.stat(index)
        if index_attr and index_attr.mode == "file" then path, attr = index, index_attr
        else
            gzip_cache:delete(index)
            local headers = req.headers or {}
            if not accepts_encoding(headers["Accept-Encoding"] or headers["accept-encoding"], "identity") then
                return resp:reply(406, "Not Acceptable", "")
            end
            resp:addheader("Content-Type", "text/html; charset=utf-8")
            resp:addheader("Vary", "Accept-Encoding")
            resp:addheader("Cache-Control", "no-cache")
            local listing = {}
            local relative = path:sub(#config.webroot + 1)
            for _, name in ipairs(posix.readdir(path) or {}) do
                if name:sub(1, 1) ~= "." then
                    local item = posix.stat(path .. "/" .. name)
                    local label = html_escape(name)
                    if item and item.mode == "directory" then label = "[" .. label .. "]" end
                    -- Encode the filename as one URL component, not executable markup.
                    local href = relative .. "/" .. name:gsub("[^%w%-%._~]", function(char)
                        return string.format("%%%02X", char:byte())
                    end)
                    listing[#listing + 1] = string.format('<a href="%s">%s</a><br/>', html_escape(href), label)
                end
            end
            local body = table.concat(listing)
            resp:addheader("Content-Length", #body)
            return resp:reply(200, "OK", req.method == "HEAD" and "" or body)
        end
    end
    if attr.mode ~= "file" then return resp:reply(404, "Not Found", "Not Found") end
    local body = read_body(path)
    if not body then
        gzip_cache:delete(path)
        return resp:reply(404, "Not Found", "Not Found")
    end
    local digest = crypto.md5(body)
    -- Weak validators can identify equivalent identity/gzip representations.
    local etag = 'W/"' .. digest .. '"'
    local headers = req.headers or {}
    local ext = path:match("%.([^%.]+)$")
    if ext and mimetypes[ext] then resp:addheader("Content-Type", mimetypes[ext]) end
    resp:addheader("Vary", "Accept-Encoding")
    -- Revalidate all URLs against current source bytes.
    resp:addheader("Cache-Control", "no-cache")
    resp:addheader("ETag", etag)
    local encoding = headers["Accept-Encoding"] or headers["accept-encoding"]
    local gzip_ok, identity_ok = accepts_encoding(encoding, "gzip"), accepts_encoding(encoding, "identity")
    if not gzip_ok and not identity_ok then return resp:reply(406, "Not Acceptable", "") end
    if matches_etag(headers["If-None-Match"] or headers["if-none-match"], etag) then
        return resp:reply(304, "Not Modified", "")
    end
    if gzip_ok then
        local zipped = compressed(path, body, digest)
        if zipped then body = zipped; resp:addheader("Content-Encoding", "gzip")
        elseif not identity_ok then return resp:reply(406, "Not Acceptable", "") end
    end
    resp:addheader("Content-Length", #body)
    return resp:reply(200, "OK", req.method == "HEAD" and "" or body)
end
return {web = web, reset_cache = reset_cache, stats = function() return {gzip_cache = gzip_cache:stats()} end}
