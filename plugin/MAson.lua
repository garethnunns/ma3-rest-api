local pluginName = select(1, ...)
local signalTable = select(3, ...) or {}
local componentHandle = select(4, ...)

-- MAson, a REST API for grandMA3: serves the show over plain HTTP for other programs to read
-- and, once allowed, change.
--
-- grandMA3 has no network API that can read a show's data (OSC takes
-- commands in, the web remote is a picture of the screen), so this plugin
-- answers HTTP requests from inside MA. Reading is always allowed;
-- creating, updating, deleting and playback are each off until allowed.
--
-- Tap the plugin's pool item for its settings: start or stop it, its port,
-- and what it allows. `Plugin "MAson" "start"` and `"stop"` do the
-- same without the window. What it allows and its port are kept in the
-- show's global variables, so it starts the same way next time.
--
-- Every route is under /api/v1. See README.md for each.

local PLUGIN_VERSION = "0.4.0"
local API_VERSION = 1
local DEFAULT_PORT = 8089
local SUPPORT = "https://github.com/garethnunns/mason"
-- How long the accept loop sleeps between checks for a new connection.
-- Yielding hands control back to grandMA3, so the console never blocks.
local IDLE_SECONDS = 0.02
local CLIENT_TIMEOUT_SECONDS = 0.5
-- The most a request body may be, in bytes.
local MAX_BODY = 1048576
-- The deepest a tree is read in one request, and the most children of one
-- object it lists unless asked for more: a pool's children, properties
-- and all, are heavy (600 sequences took 1.8 s).
local MAX_DEPTH = 10
local DEFAULT_LIMIT = 200

-- Shared across calls of the plugin (each call is a fresh run of Main), so
-- a second call can change what the running server allows, or stop it.
MAsonState = MAsonState or { running = false, stop = false, port = nil }
local state = MAsonState

local VAR_PREFIX = 'MAson_'
local PERMISSIONS = { 'create', 'read', 'update', 'delete', 'playback' }
local DEFAULT_ALLOWED = { read = true, create = false, update = false, delete = false, playback = false }


-- JSON ---------------------------------------------------------------------

local ARRAY = {}
-- Marks a table as a JSON array (an empty Lua table is otherwise ambiguous).
local function array(t)
    return setmetatable(t or {}, ARRAY)
end

local ESCAPES = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

local function escape(c)
    return ESCAPES[c] or string.format('\\u%04x', c:byte())
end

local function encodeString(s)
    -- Most text has nothing to escape: only that which has is searched.
    if s:find('[%c"\\]') then s = s:gsub('[%c"\\]', escape) end
    return '"' .. s .. '"'
end

-- Keys are a few names used over and over: each is encoded once.
local KEYS = {}

-- Everything goes into one buffer, joined once at the end, and the work
-- for each value is kept small: grandMA3's Lua is slow enough that
-- encoding is most of what a big answer (every sequence, the whole patch)
-- costs.
local function encodeInto(buffer, n, value)
    local kind = type(value)
    if kind == 'string' then
        n = n + 1; buffer[n] = encodeString(value)
    elseif kind == 'number' then
        n = n + 1
        if value ~= value or value == math.huge or value == -math.huge then
            -- NaN and infinity aren't JSON.
            buffer[n] = 'null'
        elseif value % 1 == 0 and value > -1e15 and value < 1e15 then
            buffer[n] = string.format('%d', value)
        else
            buffer[n] = string.format('%.14g', value)
        end
    elseif kind == 'boolean' then
        n = n + 1; buffer[n] = value and 'true' or 'false'
    elseif kind == 'table' then
        if getmetatable(value) == ARRAY then
            n = n + 1; buffer[n] = '['
            for i = 1, #value do
                if i > 1 then n = n + 1; buffer[n] = ',' end
                n = encodeInto(buffer, n, value[i])
            end
            n = n + 1; buffer[n] = ']'
            return n
        end
        local keys = {}
        for key in pairs(value) do keys[#keys + 1] = tostring(key) end
        table.sort(keys)
        n = n + 1; buffer[n] = '{'
        for i = 1, #keys do
            local key = keys[i]
            local encoded = KEYS[key]
            if not encoded then
                encoded = encodeString(key) .. ':'
                KEYS[key] = encoded
            end
            n = n + 1; buffer[n] = i > 1 and (',' .. encoded) or encoded
            n = encodeInto(buffer, n, value[key])
        end
        n = n + 1; buffer[n] = '}'
    elseif kind == 'nil' then
        n = n + 1; buffer[n] = 'null'
    else
        n = n + 1; buffer[n] = encodeString(tostring(value))
    end
    return n
end

local function encode(value)
    local buffer = {}
    encodeInto(buffer, 0, value)
    return table.concat(buffer)
end

-- A small JSON reader, for request bodies.
local function decode(text)
    local pos = 1
    local function fail(what)
        error({ status = 400, message = 'Invalid JSON: ' .. what .. ' at character ' .. pos }, 0)
    end
    local function space()
        pos = text:find('[^ \t\r\n]', pos) or (#text + 1)
    end
    local value
    local function str()
        local out = {}
        pos = pos + 1
        while true do
            local c = text:sub(pos, pos)
            if c == '' then fail('unfinished text') end
            if c == '"' then pos = pos + 1; break end
            if c == '\\' then
                local e = text:sub(pos + 1, pos + 1)
                local simple = { b = '\b', f = '\f', n = '\n', r = '\r', t = '\t', ['"'] = '"', ['\\'] = '\\', ['/'] = '/' }
                if simple[e] then
                    out[#out + 1] = simple[e]; pos = pos + 2
                elseif e == 'u' then
                    local code = tonumber(text:sub(pos + 2, pos + 5), 16)
                    if not code then fail('bad \\u escape') end
                    out[#out + 1] = utf8.char(code); pos = pos + 6
                else
                    fail('bad escape')
                end
            else
                out[#out + 1] = c; pos = pos + 1
            end
        end
        return table.concat(out)
    end
    value = function()
        space()
        local c = text:sub(pos, pos)
        if c == '{' then
            local obj = {}
            pos = pos + 1; space()
            if text:sub(pos, pos) == '}' then pos = pos + 1; return obj end
            while true do
                space()
                if text:sub(pos, pos) ~= '"' then fail('expected a name') end
                local key = str(); space()
                if text:sub(pos, pos) ~= ':' then fail('expected :') end
                pos = pos + 1
                obj[key] = value(); space()
                local sep = text:sub(pos, pos); pos = pos + 1
                if sep == '}' then return obj end
                if sep ~= ',' then fail('expected , or }') end
            end
        elseif c == '[' then
            local list = array()
            pos = pos + 1; space()
            if text:sub(pos, pos) == ']' then pos = pos + 1; return list end
            while true do
                list[#list + 1] = value(); space()
                local sep = text:sub(pos, pos); pos = pos + 1
                if sep == ']' then return list end
                if sep ~= ',' then fail('expected , or ]') end
            end
        elseif c == '"' then
            return str()
        elseif text:sub(pos, pos + 3) == 'true' then
            pos = pos + 4; return true
        elseif text:sub(pos, pos + 4) == 'false' then
            pos = pos + 5; return false
        elseif text:sub(pos, pos + 3) == 'null' then
            pos = pos + 4; return nil
        end
        local number = text:match('^-?%d+%.?%d*[eE]?[-+]?%d*', pos)
        if not number or number == '' then fail('unexpected character') end
        pos = pos + #number
        return tonumber(number)
    end
    local result = value()
    space()
    if pos <= #text then fail('more after the value') end
    return result
end


-- Show data ----------------------------------------------------------------

-- Property reads can throw on objects that don't have the property, so
-- every one goes through here: nil instead of an error.
local function prop(object, name)
    local ok, value = pcall(function() return object[name] end)
    if ok then return value end
    return nil
end

local function displayProp(object, name)
    local ok, value = pcall(function() return object:Get(name, Enums.Roles.Display) end)
    if ok and value ~= nil then return tostring(value) end
    return nil
end

local function children(object)
    local ok, list = pcall(function() return object:Children() end)
    if ok and list then return list end
    return {}
end

local function childCount(object)
    local ok, count = pcall(function() return object:Count() end)
    if ok and tonumber(count) then return tonumber(count) end
    return #children(object)
end

local function className(object)
    local ok, value = pcall(function() return object:GetClass() end)
    if ok then return value end
    return nil
end

local function isHandle(value)
    if type(value) == 'userdata' then return true end
    -- The tests' stand-ins for grandMA3's objects are tables.
    return MAsonTest ~= nil and type(value) == 'table' and value.GetClass ~= nil
end

local function addr(object)
    local ok, value = pcall(function() return object:Addr() end)
    if ok then return value end
    return nil
end

local function nativeAddr(object)
    local ok, value = pcall(function() return object:AddrNative() end)
    if ok then return value end
    return nil
end

-- "<Sequence 3>" style auto-names come back wrapped in angle brackets.
local function cleanName(name)
    if name == nil then return nil end
    name = tostring(name)
    return (name:gsub('^<(.*)>$', '%1'))
end

local function trim(text)
    if text == nil then return nil end
    return (tostring(text):gsub('^%s+', ''):gsub('%s+$', ''))
end

-- A number out of a displayed value such as "-7.676", "  30.00°" or "1.00m".
local function number(text)
    if text == nil then return nil end
    return tonumber((tostring(text):match('-?%d+%.?%d*')))
end

local function poolNo(object)
    return tonumber(prop(object, 'no')) or tonumber(prop(object, 'index'))
end

-- Every property of an object, as grandMA3 displays it.
local function properties(object, only)
    local out = {}
    if only then
        for _, name in ipairs(only) do
            out[name] = displayProp(object, name)
        end
        return out
    end
    local ok, count = pcall(function() return object:PropertyCount() end)
    if ok and count then
        for i = 0, count - 1 do
            local okName, name = pcall(function() return object:PropertyName(i) end)
            if okName and name then out[name] = displayProp(object, name) end
        end
    end
    return out
end

-- One object, and its children to the depth asked for. Given an href (its
-- /show path), its children get theirs from options.segment. `offset`
-- skips that many of its own children, for paging through a big pool.
local function describe(object, depth, options, href, offset)
    local described = {
        class = className(object),
        name = cleanName(prop(object, 'name')),
        no = poolNo(object),
        addr = addr(object),
        path = nativeAddr(object),
        href = href,
        childCount = childCount(object),
    }
    if options.props then described.properties = properties(object, options.only) end
    if depth > 0 then
        local list = array()
        local all = children(object)
        local skip = math.max(0, math.floor(offset or 0))
        if skip > 0 then described.offset = skip end
        for index = skip + 1, #all do
            local child = all[index]
            if index - skip > options.limit then
                described.truncated = true
                break
            end
            local childHref = href and options.segment and (href .. '/' .. options.segment(child, object)) or nil
            list[#list + 1] = describe(child, depth - 1, options, childHref)
        end
        described.children = list
    end
    return described
end

local ALIASES = {
    Root = function() return Root() end,
    ShowData = function() return ShowData() end,
    Patch = function() return Patch() end,
    DataPool = function() return DataPool() end,
}

-- An object from an `addr` (as answered in `addr`, "14.9.6.2") or a
-- `path`: names or numbers from the root, split by dots, such as
-- "ShowData.LivePatch.FixtureTypes.2" or "Patch.Stages.1.Fixtures".
-- A number is a child's place (from 1); a name is a property holding an
-- object, or a child of that name.
local function resolve(query)
    if query.addr and query.addr ~= '' then
        local ok, object = pcall(FromAddr, query.addr)
        if ok and isHandle(object) then return object end
        error({ status = 404, message = 'Nothing at addr ' .. query.addr }, 0)
    end
    local path = query.path or 'Root'
    local object
    for segment in path:gmatch('[^%.]+') do
        if not object then
            local alias = ALIASES[segment]
            object = alias and alias() or Root()
            if alias then goto continue end
        end
        do
            local index = tonumber(segment)
            local found
            if index then
                found = children(object)[index]
            else
                local value = prop(object, segment)
                if isHandle(value) then
                    found = value
                else
                    for _, child in ipairs(children(object)) do
                        if cleanName(prop(child, 'name')) == segment then found = child; break end
                    end
                end
            end
            if not found then error({ status = 404, message = 'Nothing at ' .. segment .. ' in ' .. path }, 0) end
            object = found
        end
        ::continue::
    end
    return object or Root()
end

local function split(list)
    if not list or list == '' then return nil end
    local out = {}
    for name in list:gmatch('[^,]+') do out[#out + 1] = trim(name) end
    return out
end

local function urlDecode(s)
    s = s:gsub('+', ' ')
    return (s:gsub('%%(%x%x)', function(hex) return string.char(tonumber(hex, 16)) end))
end

local function urlEncode(s)
    return (tostring(s):gsub('[^%w%-%._~]', function(c) return string.format('%%%02X', c:byte()) end))
end


-- Show paths ---------------------------------------------------------------
--
-- /api/v1/show/... reads the show from ShowData down, a segment each:
-- a name (`Appearances`, `DataPools`) or a number. A number is what
-- grandMA3 numbers it by, not its place: pools hold only what is in them,
-- so `Sequences/646` is sequence 646 wherever it falls, and in a sequence
-- `Cues` are by cue number (`5`, `1.5`). `DataPool` first is the data pool
-- in use: /api/v1/show/DataPool/Sequences/646.

-- Cue numbers are kept in thousandths: cue 1.5 is 1500.
local function cueNumber(cue)
    local no = poolNo(cue)
    if no == nil then return nil end
    return no / 1000
end

local function childByNumber(object, n)
    if className(object) == 'Sequence' then
        local scaled = math.floor(n * 1000 + 0.5)
        for _, child in ipairs(children(object)) do
            if poolNo(child) == scaled then return child end
        end
        return nil
    end
    for _, child in ipairs(children(object)) do
        if poolNo(child) == n then return child end
    end
    return nil
end

local function childByName(object, name)
    local value = prop(object, name)
    if isHandle(value) then return value end
    for _, child in ipairs(children(object)) do
        if cleanName(prop(child, 'name')) == name then return child end
    end
    return nil
end

local function showObject(rest)
    rest = rest or ''
    if rest ~= '' and rest:sub(1, 1) ~= '/' then error({ status = 404, message = 'Unknown path /api/v1/show' .. rest }, 0) end
    local object = ShowData()
    local first = true
    for raw in rest:gmatch('[^/]+') do
        -- In a path, + is a plus, not a space.
        local segment = urlDecode((raw:gsub('%+', '%%2B')))
        local found
        if first and segment == 'DataPool' then
            found = DataPool()
        else
            local n = tonumber(segment)
            if n then found = childByNumber(object, n) end
            if not found then found = childByName(object, segment) end
        end
        if not found then
            error({ status = 404, message = 'Nothing at ' .. segment .. ' in /show' .. (rest or '') }, 0)
        end
        object = found
        first = false
    end
    return object
end

local function parentOf(object)
    local ok, parent = pcall(function() return object:Parent() end)
    if ok and isHandle(parent) then return parent end
    return nil
end

-- How an object is named in a /show path: ShowData's own (LivePatch,
-- Appearances) and collections (Sequences) by name, a cue by its number,
-- anything else numbered by its number, and the rest by name.
local function showSegment(object, parent)
    local name = cleanName(prop(object, 'name'))
    local class = className(object)
    local underShowData = parent and className(parent) == 'ShowData'
    if not underShowData and class ~= name then
        if class == 'Cue' then
            local number = cueNumber(object)
            if number then return encode(number) end
        elseif poolNo(object) then
            return tostring(poolNo(object))
        end
    end
    return urlEncode(name or '')
end

-- The /show path of an object under ShowData, or nil.
local function showHref(object)
    local segments = {}
    local top = addr(ShowData())
    local current = object
    for _ = 1, 32 do
        if current == nil then return nil end
        if addr(current) == top then
            local reversed = {}
            for i = #segments, 1, -1 do reversed[#reversed + 1] = segments[i] end
            return '/api/v1/show' .. (#reversed > 0 and ('/' .. table.concat(reversed, '/')) or '')
        end
        local parent = parentOf(current)
        segments[#segments + 1] = showSegment(current, parent)
        current = parent
    end
    return nil
end


-- The patch ----------------------------------------------------------------

local function vector(object, prefix)
    return array({ number(displayProp(object, prefix .. 'X')) or 0,
                   number(displayProp(object, prefix .. 'Y')) or 0,
                   number(displayProp(object, prefix .. 'Z')) or 0 })
end

-- "40.001" as universe 40, address 1.
local function patchAddress(text)
    if not text or text == '' then return nil end
    local universe, address = tostring(text):match('(%d+)%.(%d+)')
    if not universe then return nil end
    return { universe = tonumber(universe), address = tonumber(address) }
end

local function describeFixture(fixture, stageName)
    local fixtureType = prop(fixture, 'fixturetype')
    local mode = prop(fixture, 'modedirect')
    local breaks = array()
    for i = 1, 8 do
        local value = displayProp(fixture, 'BREAK' .. i)
        if not value then break end
        local where = patchAddress(value)
        if where then where['break'] = i; breaks[#breaks + 1] = where end
    end
    local patch = patchAddress(displayProp(fixture, 'PATCH'))
    return {
        fid = tonumber(prop(fixture, 'fid')),
        cid = displayProp(fixture, 'CID'),
        idType = displayProp(fixture, 'IDTYPE'),
        name = trim(cleanName(prop(fixture, 'name'))),
        guid = displayProp(fixture, 'GUID'),
        addr = addr(fixture),
        stage = stageName,
        layer = displayProp(fixture, 'LAYER'),
        fixtureType = isHandle(fixtureType) and {
            no = poolNo(fixtureType),
            name = trim(cleanName(prop(fixtureType, 'name'))),
            manufacturer = displayProp(fixtureType, 'MANUFACTURER'),
            shortName = displayProp(fixtureType, 'SHORTNAME'),
            addr = addr(fixtureType),
        } or nil,
        mode = isHandle(mode) and {
            no = poolNo(mode),
            name = trim(cleanName(prop(mode, 'name'))),
            addr = addr(mode),
        } or nil,
        patch = patch,
        breaks = breaks,
        position = vector(fixture, 'POS'),
        rotation = vector(fixture, 'ROT'),
        subfixtures = childCount(fixture),
    }
end

-- Every fixture of every stage, however deep it is grouped, but not the
-- subfixtures inside one.
local function patchFixtures(query)
    local onlyPatched = query.patched == '1' or query.patched == 'true'
    local list = array()
    local function walk(object, stageName, depth)
        for _, child in ipairs(children(object)) do
            local class = className(child)
            if class == 'Fixture' then
                local described = describeFixture(child, stageName)
                if not onlyPatched or described.patch then list[#list + 1] = described end
                -- A fixture may hold grouped fixtures as well as subfixtures.
                if depth < 8 then walk(child, stageName, depth + 1) end
            elseif class ~= 'SubFixture' and depth < 8 then
                walk(child, stageName, depth + 1)
            end
        end
    end
    for _, stage in ipairs(children(Patch().Stages)) do
        walk(prop(stage, 'Fixtures') or stage, trim(cleanName(prop(stage, 'name'))), 0)
    end
    return { fixtures = list }
end

local function fixtureTypes()
    local list = array()
    for _, fixtureType in ipairs(children(Patch().FixtureTypes)) do
        local modes = array()
        for _, mode in ipairs(children(prop(fixtureType, 'DMXModes'))) do
            local footprint = 0
            for _, channel in ipairs(children(prop(mode, 'DMXChannels'))) do
                for _, key in ipairs({ 'COARSE', 'FINE', 'ULTRA', 'UBER' }) do
                    local offset = tonumber(displayProp(channel, key))
                    if offset and offset > footprint then footprint = offset end
                end
            end
            modes[#modes + 1] = { no = poolNo(mode), name = trim(cleanName(prop(mode, 'name'))), addr = addr(mode) }
        end
        list[#list + 1] = {
            no = poolNo(fixtureType),
            name = trim(cleanName(prop(fixtureType, 'name'))),
            shortName = displayProp(fixtureType, 'SHORTNAME'),
            manufacturer = displayProp(fixtureType, 'MANUFACTURER'),
            addr = addr(fixtureType),
            modes = modes,
        }
    end
    return { fixtureTypes = list }
end

-- The colour a channel's attribute mixes, if it is one of the additive
-- ones a pixel is made of.
local COLOURS = {
    ColorRGB_R = 'r', ColorRGB_G = 'g', ColorRGB_B = 'b', ColorRGB_W = 'w',
    ColorAdd_R = 'r', ColorAdd_G = 'g', ColorAdd_B = 'b', ColorAdd_W = 'w',
    ColorAdd_WW = 'w', ColorAdd_CW = 'w', ColorAdd_A = 'a', ColorRGB_A = 'a',
    ColorAdd_RY = 'a',
}

-- "Geometry 6 'Body'.Beam 1 'Main Module'" names its last geometry last.
local function lastGeometryName(text)
    if not text then return nil end
    local name
    for found in tostring(text):gmatch("'([^']*)'") do name = found end
    return name
end

local function findMode(fixtureType, modeNo)
    for _, mode in ipairs(children(prop(fixtureType, 'DMXModes'))) do
        if poolNo(mode) == modeNo then return mode end
    end
    return nil
end

local function findFixtureType(no)
    for _, fixtureType in ipairs(children(Patch().FixtureTypes)) do
        if poolNo(fixtureType) == no then return fixtureType end
    end
    return nil
end

-- Where each pixel of a mode is: every geometry with colour channels on it,
-- the offsets of those channels within the fixture (from 1, as in its
-- footprint), and where it sits. A geometry used through geometry
-- references (as most pixel fixtures' are) is a pixel for each reference,
-- its channels moved on by the reference's break offset, and placed by the
-- reference's grid position.
local function modePixels(fixtureType, mode)
    -- The colour channels, by the geometry they are on, and the highest
    -- channel of every geometry, for the footprint.
    local byGeometry, order = {}, {}
    local highest = {}
    local footprint, bits = 0, 8
    for _, channel in ipairs(children(prop(mode, 'DMXChannels'))) do
        local coarse = tonumber(displayProp(channel, 'COARSE'))
        local fine = tonumber(displayProp(channel, 'FINE'))
        local on = lastGeometryName(displayProp(channel, 'GEOMETRY'))
        for _, key in ipairs({ 'COARSE', 'FINE', 'ULTRA', 'UBER' }) do
            local offset = tonumber(displayProp(channel, key))
            if offset and offset > footprint then footprint = offset end
            if offset and on and offset > (highest[on] or 0) then highest[on] = offset end
        end
        local logical = children(channel)[1]
        local attribute = logical and displayProp(logical, 'ATTRIBUTE')
        local colour = attribute and COLOURS[attribute]
        if colour and coarse then
            local geometry = lastGeometryName(displayProp(channel, 'GEOMETRY'))
            if not byGeometry[geometry] then
                byGeometry[geometry] = { channels = {}, breakNo = tonumber(displayProp(channel, 'DMXBREAK')) or 1 }
                order[#order + 1] = geometry
            end
            byGeometry[geometry].channels[colour] = { coarse = coarse, fine = fine }
            if fine then bits = 16 end
        end
    end

    -- The references to those geometries, anywhere under the mode's own
    -- geometry, in the order they come.
    local references = {}
    local function walk(object, depth)
        for _, child in ipairs(children(object)) do
            if className(child) == 'GeometryReference' then
                local target = lastGeometryName(displayProp(child, 'GEOMETRY'))
                local offset = 1
                for _, brk in ipairs(children(child)) do
                    local patch = tonumber(displayProp(brk, 'DMXPATCH'))
                    if patch then offset = patch; break end
                end
                -- Whatever the geometry is (a white cell beside each pixel),
                -- its channels here are part of the footprint.
                if target and highest[target] and highest[target] + offset - 1 > footprint then
                    footprint = highest[target] + offset - 1
                end
                if target and byGeometry[target] then
                    references[#references + 1] = {
                        geometry = target,
                        name = cleanName(prop(child, 'name')),
                        offset = offset,
                        grid = array({ tonumber(displayProp(child, 'GRIDX')) or 0,
                                       tonumber(displayProp(child, 'GRIDY')) or 0,
                                       tonumber(displayProp(child, 'GRIDZ')) or 0 }),
                        position = vector(child, 'POS'),
                    }
                end
            end
            if depth < 12 then walk(child, depth + 1) end
        end
    end
    local root = prop(mode, 'geometry')
    if isHandle(root) then walk(root, 0) else walk(prop(fixtureType, 'Geometries'), 0) end

    local pixels = array()
    local function channelsAt(geometry, shift)
        local out = {}
        for colour, offsets in pairs(byGeometry[geometry].channels) do
            out[colour] = offsets.coarse + shift
            if offsets.fine then out[colour .. 'Fine'] = offsets.fine + shift end
        end
        return out
    end
    if #references > 0 then
        for _, reference in ipairs(references) do
            local pixel = channelsAt(reference.geometry, reference.offset - 1)
            pixel.geometry = reference.geometry
            pixel.name = reference.name
            pixel.grid = reference.grid
            pixel.position = reference.position
            pixels[#pixels + 1] = pixel
        end
    end
    -- Geometries with colour channels of their own, that no reference uses.
    local referenced = {}
    for _, reference in ipairs(references) do referenced[reference.geometry] = true end
    for index, geometry in ipairs(order) do
        if not referenced[geometry] then
            local pixel = channelsAt(geometry, 0)
            pixel.geometry = geometry
            pixel.name = geometry
            pixel.grid = array({ index - 1, 0, 0 })
            pixels[#pixels + 1] = pixel
        end
    end
    -- The references' own footprint can reach past the template channels'.
    for _, pixel in ipairs(pixels) do
        for _, key in ipairs({ 'r', 'g', 'b', 'w', 'a', 'rFine', 'gFine', 'bFine', 'wFine', 'aFine' }) do
            if pixel[key] and pixel[key] > footprint then footprint = pixel[key] end
        end
    end
    return {
        fixtureType = { no = poolNo(fixtureType), name = trim(cleanName(prop(fixtureType, 'name'))),
                        manufacturer = displayProp(fixtureType, 'MANUFACTURER') },
        mode = { no = poolNo(mode), name = trim(cleanName(prop(mode, 'name'))) },
        footprint = footprint,
        bits = bits,
        pixels = pixels,
    }
end


-- Sequences and playback ---------------------------------------------------

-- A time or level as a number: grandMA3 gives its own value without the
-- display role (0.5 for "0.50"), and the displayed one is read if not.
local function numberProp(object, name)
    local ok, value = pcall(function() return object:Get(name) end)
    if ok and type(value) == 'number' then return value end
    return number(displayProp(object, name))
end

local function yes(object, name)
    local value = displayProp(object, name)
    if value == nil then return nil end
    return value == 'Yes' or value == 'On' or value == '<Yes>'
end

local function call(object, method, ...)
    local args = table.pack(...)
    local ok, value = pcall(function() return object[method](object, table.unpack(args, 1, args.n)) end)
    if ok then return value end
    return nil
end

-- Whether a sequence is running. HasActivePlayback still works in 2.5.1.1
-- but writes a deprecation warning to the System Monitor each time; earlier
-- versions may not have IsRunningPlayback.
local function isRunning(object)
    local value = call(object, 'IsRunningPlayback')
    if value == nil then value = call(object, 'HasActivePlayback') end
    return value == true
end

-- A fader's level, 0 to 100, to hundredths: grandMA3 reads back a little
-- under what was set (59.999996 for 60).
local function faderLevel(object)
    local value = tonumber(call(object, 'GetFader', {}))
    if not value then return nil end
    return math.floor(value * 100 + 0.5) / 100
end

-- OffCue (no number) and CueZero (number 0) come first in every sequence:
-- they are grandMA3's own, not cues anyone wrote. A sequence holds only
-- cues, so its children's numbers say which they are.
local function isCue(object)
    local no = poolNo(object)
    return no ~= nil and no > 0
end

local function cueList(sequence)
    local list = {}
    for _, child in ipairs(children(sequence)) do
        if isCue(child) then list[#list + 1] = child end
    end
    return list
end

-- A cue's href is its sequence's, and its number.
local function cueHref(cue, sequenceHref)
    local number = cueNumber(cue)
    if sequenceHref and number then return sequenceHref .. '/' .. encode(number) end
    return showHref(cue)
end

local function cueSummary(cue, sequenceHref)
    if not isHandle(cue) then return nil end
    return { number = cueNumber(cue), name = trim(cleanName(prop(cue, 'name'))), href = cueHref(cue, sequenceHref) }
end

local function describePart(part)
    return {
        part = poolNo(part),
        name = trim(cleanName(prop(part, 'name'))),
        inFade = numberProp(part, 'CueInFade'),
        outFade = numberProp(part, 'CueOutFade'),
        inDelay = numberProp(part, 'CueInDelay'),
        outDelay = numberProp(part, 'CueOutDelay'),
        command = displayProp(part, 'Command'),
        commandDelay = numberProp(part, 'CommandDelay'),
        note = displayProp(part, 'Note'),
    }
end

local function describeCue(cue, sequenceHref)
    local parts = array()
    for _, part in ipairs(children(cue)) do parts[#parts + 1] = describePart(part) end
    local first = parts[1] or {}
    return {
        number = cueNumber(cue),
        name = trim(cleanName(prop(cue, 'name'))),
        href = cueHref(cue, sequenceHref),
        trigger = { type = displayProp(cue, 'TrigType'), time = numberProp(cue, 'TrigTime') },
        inFade = first.inFade,
        outFade = first.outFade,
        inDelay = first.inDelay,
        outDelay = first.outDelay,
        command = first.command,
        note = displayProp(cue, 'Note'),
        parts = parts,
    }
end

-- Listing them all, sequencesHref (the pool's href, worked out once) saves
-- walking up from each one.
local function describeSequence(sequence, withCues, sequencesHref)
    local cues = cueList(sequence)
    local no = poolNo(sequence)
    local href = (sequencesHref and no) and (sequencesHref .. '/' .. no) or showHref(sequence)
    local described = {
        no = no,
        name = trim(cleanName(prop(sequence, 'name'))),
        addr = addr(sequence),
        href = href,
        cueCount = #cues,
        running = isRunning(sequence),
        currentCue = cueSummary(prop(sequence, 'CurrentCue'), href),
        fader = faderLevel(sequence),
    }
    -- Its settings and cues only for one sequence: grandMA3's Lua is slow
    -- enough that every field of every sequence would hold the console up.
    if withCues then
        described.priority = displayProp(sequence, 'Priority')
        described.tracking = yes(sequence, 'Tracking')
        described.wrapAround = yes(sequence, 'WrapAround')
        described.autoStart = yes(sequence, 'AutoStart')
        described.autoStop = yes(sequence, 'AutoStop')
        described.restartMode = displayProp(sequence, 'RestartMode')
        local list = array()
        for _, cue in ipairs(cues) do list[#list + 1] = describeCue(cue, href) end
        described.cues = list
    end
    return described
end

local function sequencesList(query)
    local onlyRunning = query.running == '1' or query.running == 'true'
    local list = array()
    local pool = DataPool().Sequences
    local href = showHref(pool)
    for _, sequence in ipairs(children(pool)) do
        if not onlyRunning or isRunning(sequence) then
            list[#list + 1] = describeSequence(sequence, false, href)
        end
    end
    return { sequences = list }
end

local function findSequence(no)
    local sequence = childByNumber(DataPool().Sequences, tonumber(no))
    if not sequence then error({ status = 404, message = 'No sequence ' .. no }, 0) end
    return sequence
end

local function findCue(sequence, number)
    local wanted = tonumber(number)
    for _, cue in ipairs(cueList(sequence)) do
        if wanted and cueNumber(cue) == wanted then return cue end
    end
    error({ status = 404, message = 'No cue ' .. tostring(number) .. ' in sequence ' .. tostring(poolNo(sequence)) }, 0)
end

-- What a part takes, as the answers name it, and as grandMA3 names it.
local PART_TIMES = { inFade = 'CueInFade', outFade = 'CueOutFade', inDelay = 'CueInDelay', outDelay = 'CueOutDelay', commandDelay = 'CommandDelay' }
local PART_TEXT = { command = 'Command' }

local function applyPart(part, body)
    for field, property in pairs(PART_TIMES) do
        local value = body[field]
        if value ~= nil then
            if type(value) ~= 'number' or value < 0 then
                error({ status = 400, message = field .. ' must be a number of seconds, 0 or more' }, 0)
            end
            local ok, failure = pcall(function() part:Set(property, tostring(value)) end)
            if not ok then error({ status = 400, message = 'Could not set ' .. field .. ': ' .. tostring(failure) }, 0) end
        end
    end
    for field, property in pairs(PART_TEXT) do
        if body[field] ~= nil then
            local ok, failure = pcall(function() part:Set(property, tostring(body[field])) end)
            if not ok then error({ status = 400, message = 'Could not set ' .. field .. ': ' .. tostring(failure) }, 0) end
        end
    end
end

-- A cue's timing and command are its part 0's, as the answers give them;
-- its name and note are the cue's own.
local function updateCue(no, number, body)
    body = body or {}
    local sequence = findSequence(no)
    local cue = findCue(sequence, number)
    local part = children(cue)[1]
    if part then applyPart(part, body) end
    for _, field in ipairs({ 'name', 'note' }) do
        if body[field] ~= nil then
            local ok, failure = pcall(function() cue:Set(field == 'name' and 'Name' or 'Note', tostring(body[field])) end)
            if not ok then error({ status = 400, message = 'Could not set ' .. field .. ': ' .. tostring(failure) }, 0) end
        end
    end
    return describeCue(cue, showHref(sequence))
end

local function updatePart(no, number, partNo, body)
    local sequence = findSequence(no)
    local cue = findCue(sequence, number)
    local part = childByNumber(cue, tonumber(partNo))
    if not part then error({ status = 404, message = 'No part ' .. tostring(partNo) .. ' in cue ' .. tostring(number) }, 0) end
    applyPart(part, body or {})
    return describePart(part)
end

local function playback()
    local running = array()
    local pool = DataPool().Sequences
    local href = showHref(pool)
    for _, sequence in ipairs(children(pool)) do
        if isRunning(sequence) then running[#running + 1] = describeSequence(sequence, false, href) end
    end
    local selected = SelectedSequence and SelectedSequence() or nil
    local page = CurrentExecPage and CurrentExecPage() or nil
    return {
        running = running,
        selectedSequence = isHandle(selected) and {
            no = poolNo(selected), name = trim(cleanName(prop(selected, 'name'))), href = showHref(selected),
        } or nil,
        page = isHandle(page) and {
            no = poolNo(page), name = trim(cleanName(prop(page, 'name'))), href = showHref(page),
        } or nil,
    }
end


-- Pools --------------------------------------------------------------------

-- grandMA3's own value of a property, without the display role: numbers,
-- booleans, and other objects as handles.
local function native(object, name)
    local ok, value = pcall(function() return object:Get(name) end)
    if ok then return value end
    return nil
end

-- Another object, as an answer links to it.
local function ref(object)
    if not isHandle(object) then return nil end
    return { class = className(object), no = poolNo(object), name = trim(cleanName(prop(object, 'name'))), href = showHref(object) }
end

-- What every pool item has: its number, name, href, appearance and note.
-- A pool's href is worked out once and passed in.
local function poolItem(object, poolHref)
    local no = poolNo(object)
    local note = displayProp(object, 'Note')
    local appearance = native(object, 'Appearance')
    return {
        no = no,
        name = trim(cleanName(prop(object, 'name'))),
        href = (poolHref and no) and (poolHref .. '/' .. no) or showHref(object),
        appearance = isHandle(appearance) and { no = poolNo(appearance), name = trim(cleanName(prop(appearance, 'name'))) } or nil,
        note = note ~= '' and note or nil,
    }
end

-- Every item of a pool, each from poolItem and then `add`, if given.
local function poolList(pool, add)
    local list = array()
    local href = showHref(pool)
    for _, object in ipairs(children(pool)) do
        local item = poolItem(object, href)
        if add then add(item, object) end
        list[#list + 1] = item
    end
    return list
end

local function findIn(pool, no, what)
    local object = pool and childByNumber(pool, tonumber(no))
    if not object then error({ status = 404, message = 'No ' .. what .. ' ' .. tostring(no) }, 0) end
    return object
end

-- "1.0000000000,0.5000000000,0,1" as r, g, b and a from 0 to 1, with its hex.
local function colour(text)
    if not text then return nil end
    local parts = {}
    for value in tostring(text):gmatch('[^,]+') do parts[#parts + 1] = tonumber(value) end
    if #parts < 3 then return nil end
    local a = parts[4] or 1
    local function byte(v) return math.floor(math.max(0, math.min(1, v)) * 255 + 0.5) end
    return {
        r = parts[1], g = parts[2], b = parts[3], a = a,
        hex = string.format('#%02X%02X%02X%02X', byte(parts[1]), byte(parts[2]), byte(parts[3]), byte(a)),
    }
end

-- "FF8000FF" as "#FF8000FF"; "None" as nothing.
local function hexColour(text)
    if not text or not tostring(text):match('^%x%x%x%x%x%x%x%x$') then return nil end
    return '#' .. tostring(text):upper()
end

local function appearances()
    return { appearances = poolList(ShowData().Appearances, function(item, appearance)
        item.appearance = nil
        item.color = colour(displayProp(appearance, 'Color'))
        item.image = ref(native(appearance, 'Image'))
        item.imageColor = hexColour(displayProp(appearance, 'ImageRGBA'))
        item.backColor = hexColour(displayProp(appearance, 'BackRGBA'))
        item.imageMode = displayProp(appearance, 'ImageMode')
    end) }
end

local function macros()
    return { macros = poolList(DataPool().Macros, function(item, macro) item.lineCount = childCount(macro) end) }
end

local function macro(no)
    local object = findIn(DataPool().Macros, no, 'macro')
    local item = poolItem(object)
    local lines = array()
    for _, line in ipairs(children(object)) do
        lines[#lines + 1] = {
            no = poolNo(line),
            command = displayProp(line, 'Command'),
            wait = displayProp(line, 'Wait'),
            enabled = yes(line, 'Enabled'),
        }
    end
    item.lines = lines
    return item
end

-- A group's fixtures are in its `selectiondata`: each entry's subfixture
-- index and grid place. Reading it leaves the operator's selection alone.
local function selectionData(group)
    local ok, data = pcall(function() return group.selectiondata end)
    if ok and type(data) == 'table' then return data end
    return {}
end

local function groups()
    return { groups = poolList(DataPool().Groups, function(item, group) item.fixtureCount = #selectionData(group) end) }
end

-- A group of pixels can hold thousands: `limit` and `offset` page through
-- them. 500 take about 0.2 s in grandMA3, 2000 about 0.8 s.
local GROUP_LIMIT = 500

local function group(no, query)
    local object = findIn(DataPool().Groups, no, 'group')
    local item = poolItem(object)
    local data = selectionData(object)
    local offset = math.max(0, math.floor(tonumber(query.offset) or 0))
    local limit = math.max(0, math.floor(tonumber(query.limit) or GROUP_LIMIT))
    local fixtures = array()
    for i = offset + 1, math.min(#data, offset + limit) do
        local entry = data[i]
        local ok, fixture = pcall(GetSubfixture, entry.sf_index)
        local grid = type(entry.grid) == 'table' and entry.grid or {}
        local listed = { grid = { x = grid.x, y = grid.y, z = grid.z } }
        if ok and isHandle(fixture) then
            listed.fid = tonumber(prop(fixture, 'fid'))
            listed.cid = prop(fixture, 'cid')
            if listed.cid == 'None' or listed.cid == '' then listed.cid = nil end
            listed.name = trim(cleanName(prop(fixture, 'name')))
            listed.href = showHref(fixture)
        end
        fixtures[#fixtures + 1] = listed
    end
    item.fixtureCount = #data
    item.offset = offset
    item.fixtures = fixtures
    return item
end

local function presetPools()
    return { pools = poolList(DataPool().PresetPools, function(item, pool) item.count = #children(pool) end) }
end

-- A preset pool by number (4) or name (Color).
local function presets(which)
    local pools = DataPool().PresetPools
    local pool = tonumber(which) and childByNumber(pools, tonumber(which)) or childByName(pools, which)
    if not pool then error({ status = 404, message = 'No preset pool ' .. tostring(which) }, 0) end
    local item = poolItem(pool)
    item.presets = poolList(pool)
    return item
end

-- An executor is on a page; the answer gives what it runs, its fader and
-- what its key and fader do.
local function describeExecutor(executor, pageNo)
    local object = native(executor, 'Object')
    if not isHandle(object) then object = prop(executor, 'Object') end
    local no = poolNo(executor)
    local running
    if isHandle(object) and className(object) == 'Sequence' then running = isRunning(object) end
    return {
        no = no,
        id = (pageNo and no) and (pageNo .. '.' .. no) or nil,
        object = ref(object),
        running = running,
        fader = faderLevel(executor),
        key = displayProp(executor, 'KeyPress'),
        faderFunction = displayProp(executor, 'Fader'),
    }
end

local function pages()
    return { pages = poolList(DataPool().Pages, function(item, page) item.executorCount = #children(page) end) }
end

local function page(no)
    local object = findIn(DataPool().Pages, no, 'page')
    local item = poolItem(object)
    local executors = array()
    for _, executor in ipairs(children(object)) do executors[#executors + 1] = describeExecutor(executor, item.no) end
    item.executors = executors
    return item
end

-- Times as the timer shows them: its own numbers aren't always seconds
-- (one counting down from 2:00.00 says 2), so they're left as shown.
local function timers()
    return { timers = poolList(DataPool().Timers, function(item, timer)
        item.mode = displayProp(timer, 'TimerMode')
        item.elapsed = trim(displayProp(timer, 'ElapsedTime'))
        item.remaining = trim(displayProp(timer, 'RemainingTime'))
        item.countdown = trim(displayProp(timer, 'CountdownDuration'))
    end) }
end

-- The masters, by the pool they're in: grand, speed, playback, timing and
-- selected, each with its value from 0 to 100.
-- Media: images, gobos, symbols, videos and sounds are in ShowData's
-- MediaPools, meshes in its own Meshes. Each is a file: what it is and
-- where it came from. (Its FileContent stops at the first zero byte, so
-- the file itself isn't served.)
local MEDIA = {
    images = function() return prop(ShowData().MediaPools, 'Images') end,
    gobos = function() return prop(ShowData().MediaPools, 'Gobos') end,
    symbols = function() return prop(ShowData().MediaPools, 'Symbols') end,
    videos = function() return prop(ShowData().MediaPools, 'Videos') end,
    sounds = function() return prop(ShowData().MediaPools, 'Sounds') end,
    meshes = function() return prop(ShowData(), 'Meshes') end,
}

local function mediaPool(kind)
    local pool = MEDIA[kind]()
    if not isHandle(pool) then error({ status = 404, message = 'This show has no ' .. kind }, 0) end
    return pool
end

-- What grandMA3 is running on: onPC, or a console and which.
-- (HostSubType is Undefined on onPC.)
local function hostCall(f)
    local ok, value = pcall(f)
    if ok and type(value) == 'string' and value ~= '' and value ~= 'Undefined' then return value end
    return nil
end

-- On a console, where a file is over SFTP: its path from grandMA3's own
-- folder (the one gma3_library is in), which SFTP shows as /. onPC has no
-- SFTP: its files are on the computer itself, at filePath.
local function sftpPath(folder, fileName)
    if not folder or folder == '' or not fileName or fileName == '' then return nil end
    local kind = hostCall(HostType)
    if not kind or kind == 'onPC' then return nil end
    local library = hostCall(function() return GetPath(Enums.PathType.Library) end)
    local root = library and library:match('^(.*)/[^/]+$')
    if not root or folder:sub(1, #root + 1) ~= root .. '/' then return nil end
    return folder:sub(#root + 1) .. '/' .. fileName
end

-- What every media item has, as a list gives it.
local function mediaItem(item, object)
    item.appearance = nil
    item.fileName = displayProp(object, 'FileName')
    item.fileSize = displayProp(object, 'FileSize')
    item.source = displayProp(object, 'Source')
end

local function mediaList(kind)
    return { [kind] = poolList(mediaPool(kind), mediaItem) }
end

-- One item, with what its kind has: an image's size, a video's length and
-- NDI source, a mesh's vertices, triangles and dimensions.
local function mediaOne(kind, no)
    local pool = mediaPool(kind)
    local object = findIn(pool, no, kind:sub(1, -2))
    -- The same href as the list gives it.
    local item = poolItem(object, showHref(pool))
    mediaItem(item, object)
    item.appearance = nil
    local path = displayProp(object, 'FilePath')
    item.filePath = path ~= '' and path or nil
    item.sftpPath = sftpPath(item.filePath, item.fileName)
    item.resource = yes(object, 'IsResource')
    if kind == 'meshes' then
        item.vertices = numberProp(object, 'VerticesCount')
        item.triangles = numberProp(object, 'TriangleCount')
        item.dimension = displayProp(object, 'Dimension')
        item.boundingBox = displayProp(object, 'BoundingBox')
    elseif kind == 'videos' or kind == 'sounds' then
        item.duration = numberProp(object, 'Duration')
        local ndi = displayProp(object, 'NDISource')
        item.ndiSource = (ndi and ndi ~= '') and ndi or nil
    else
        local width, height = numberProp(object, 'Width'), numberProp(object, 'Height')
        if width and width > 0 then item.width = width; item.height = height end
    end
    return item
end

local function masters()
    local answer = {}
    for _, pool in ipairs(children(ShowData().Masters)) do
        local key = (trim(cleanName(prop(pool, 'name'))) or ''):lower()
        if key ~= '' then
            answer[key] = poolList(pool, function(item, master)
                -- NormedValue is truncated to a whole number: 89.99 is 89.
                item.value = faderLevel(master) or numberProp(master, 'NormedValue')
            end)
        end
    end
    return answer
end


-- Timecodes ----------------------------------------------------------------
--
-- A Timecode holds track groups, each of tracks; a track drives a target
-- (a sequence, say) and holds time ranges, each of sub-tracks of events.
-- Lists only count events, as CueLinker's plugin does: a show can have
-- thousands, and the events are asked for a track at a time.

-- grandMA3 keeps times as 2^24 ticks a second.
local TICKS_PER_SECOND = 16777216

local function offsetSeconds(timecode)
    return (tonumber(native(timecode, 'RawOffsetTCSlot')) or 0) / TICKS_PER_SECOND
end

-- A marker track holds its markers itself, each with a start and a
-- duration; any other holds time ranges, each of sub-tracks of events.
local function isMarkerTrack(track)
    return className(track) == 'MarkerTrack'
end

-- Each event with its id: its place in the marker track (`3`), or its time
-- range, sub-track and place in that (`1.1.3`), each counted from 1.
local function trackEvents(track)
    local events = {}
    if isMarkerTrack(track) then
        for place, marker in ipairs(children(track)) do
            events[#events + 1] = { id = tostring(place), object = marker }
        end
        return events
    end
    for rangePlace, timeRange in ipairs(children(track)) do
        for subPlace, subTrack in ipairs(children(timeRange)) do
            for place, event in ipairs(children(subTrack)) do
                if prop(event, 'time') ~= nil then
                    events[#events + 1] = { id = rangePlace .. '.' .. subPlace .. '.' .. place, object = event }
                end
            end
        end
    end
    return events
end

local function trackEventCount(track)
    if isMarkerTrack(track) then return childCount(track) end
    local count = 0
    for _, timeRange in ipairs(children(track)) do
        for _, subTrack in ipairs(children(timeRange)) do count = count + childCount(subTrack) end
    end
    return count
end

-- Where a timecode's cursor is, in seconds, from how it shows it: days,
-- hours and minutes, then seconds and frames (`4m14:28`, `12:15`), at the
-- frame rate of its readout (`S1<30 fps>`).
local function cursorSeconds(text, readout)
    if type(text) ~= 'string' then return nil end
    local rest, secs, frames = text:match('^%s*(.-)(%d+):(%d+)%s*$')
    if not rest then return nil end
    local total = tonumber(secs)
    local units = { d = 86400, h = 3600, m = 60 }
    for amount, unit in rest:gmatch('(%d+)([dhm])') do total = total + tonumber(amount) * units[unit] end
    local fps = tonumber(tostring(readout or ''):match('(%d+%.?%d*)%s*fps')) or 30
    return total + tonumber(frames) / fps
end

local function describeTimecode(timecode, poolHref)
    local item = poolItem(timecode, poolHref)
    local tracks = array()
    for groupIndex, group in ipairs(children(timecode)) do
        for trackIndex, track in ipairs(children(group)) do
            local target = prop(track, 'target')
            local isSequence = isHandle(target) and className(target) == 'Sequence'
            tracks[#tracks + 1] = {
                key = groupIndex .. '.' .. trackIndex,
                group = trim(cleanName(prop(group, 'name'))),
                name = trim(cleanName(prop(track, 'name'))),
                target = ref(target),
                eventCount = trackEventCount(track),
                cueCount = isSequence and #cueList(target) or nil,
            }
        end
    end
    item.offsetSeconds = offsetSeconds(timecode)
    item.frameReadout = displayProp(timecode, 'FrameReadout')
    item.cursor = displayProp(timecode, 'Cursor')
    item.cursorSeconds = cursorSeconds(item.cursor, item.frameReadout)
    item.tracks = tracks
    return item
end

local function timecodesList()
    local pool = DataPool().Timecodes
    local href = showHref(pool)
    local list = array()
    for _, timecode in ipairs(children(pool)) do list[#list + 1] = describeTimecode(timecode, href) end
    local selected
    if SelectedTimecode then
        local ok, value = pcall(SelectedTimecode)
        if ok then selected = value end
    end
    return { selectedTimecode = isHandle(selected) and poolNo(selected) or nil, timecodes = list }
end

local function findTrack(timecode, key)
    local groupIndex, trackIndex = tostring(key):match('^(%d+)%.(%d+)$')
    local group = groupIndex and children(timecode)[tonumber(groupIndex)]
    local track = group and children(group)[tonumber(trackIndex)]
    if not track then error({ status = 404, message = 'No track ' .. tostring(key) .. ' in timecode ' .. tostring(poolNo(timecode)) }, 0) end
    return track
end

-- A marker with no length has a duration of 57595 days: grandMA3's way of
-- saying none, as it won't take 0.
local NO_DURATION = 1e8

-- A marker's start reads in ticks, so it's read as grandMA3 shows it:
-- seconds. Its duration is in seconds either way.
local function describeEvent(entry, track, targetHref)
    local object = entry.object
    if isMarkerTrack(track) then
        local duration = numberProp(object, 'Duration')
        return {
            id = entry.id,
            href = showHref(object),
            timeSeconds = number(displayProp(object, 'Start')),
            durationSeconds = (duration and duration < NO_DURATION) and duration or nil,
            name = trim(cleanName(prop(object, 'name'))),
        }
    end
    local described = {
        id = entry.id,
        href = showHref(object),
        timeSeconds = tonumber(prop(object, 'time')),
        -- Token as grandMA3 shows it (`Go+`); its native value is a number.
        token = trim(cleanName(displayProp(object, 'Token') or prop(object, 'name'))),
    }
    local cue = prop(object, 'cuedestination')
    if isHandle(cue) then described.cue = cueSummary(cue, targetHref) end
    return described
end

local function findTimecodeTrack(no, key)
    local timecode = findIn(DataPool().Timecodes, no, 'timecode')
    return timecode, findTrack(timecode, key)
end

local function timecodeEvents(no, key)
    local timecode, track = findTimecodeTrack(no, key)
    local target = prop(track, 'target')
    local targetHref = isHandle(target) and showHref(target) or nil
    local events = array()
    for _, entry in ipairs(trackEvents(track)) do events[#events + 1] = describeEvent(entry, track, targetHref) end
    table.sort(events, function(a, b) return (a.timeSeconds or 0) < (b.timeSeconds or 0) end)
    return { offsetSeconds = offsetSeconds(timecode), target = ref(target), events = events }
end

local function findEvent(track, id)
    for _, entry in ipairs(trackEvents(track)) do
        if entry.id == id then return entry end
    end
    error({ status = 404, message = 'No event ' .. tostring(id) .. ' in that track' }, 0)
end

local function setOrRefuse(object, name, value)
    local ok, failure = pcall(function() object:Set(name, tostring(value)) end)
    if not ok then error({ status = 400, message = 'Could not set ' .. name .. ': ' .. tostring(failure) }, 0) end
end

local function seconds(body, name)
    local value = body[name]
    if value == nil then return nil end
    if type(value) ~= 'number' or value < 0 then
        error({ status = 400, message = name .. ' must be a number of seconds, 0 or more' }, 0)
    end
    return value
end

-- Sets what the body gives on an event or marker. A cue is set as the cue
-- itself: grandMA3 reads a number given as text as some other object.
local function applyEvent(object, track, body)
    body = body or {}
    local time = seconds(body, 'timeSeconds')
    if isMarkerTrack(track) then
        if time then setOrRefuse(object, 'Start', time) end
        local duration = seconds(body, 'durationSeconds')
        if duration == 0 then
            error({ status = 400, message = 'grandMA3 won\'t take a duration of 0: give more, or leave it out for a marker with no length' }, 0)
        end
        if duration then setOrRefuse(object, 'Duration', duration) end
        if body.name ~= nil then setOrRefuse(object, 'Name', body.name) end
        return
    end
    if time then setOrRefuse(object, 'Time', time) end
    if body.token ~= nil then setOrRefuse(object, 'Token', body.token) end
    if body.cue ~= nil then
        local target = prop(track, 'target')
        if not (isHandle(target) and className(target) == 'Sequence') then
            error({ status = 400, message = 'This track doesn\'t drive a sequence, so its events have no cue' }, 0)
        end
        local wanted = tonumber(body.cue)
        local found
        for _, cue in ipairs(cueList(target)) do
            if wanted and cueNumber(cue) == wanted then found = cue end
        end
        if not found then error({ status = 400, message = 'No cue ' .. tostring(body.cue) .. ' in its sequence' }, 0) end
        local ok, failure = pcall(function() object.CueDestination = found end)
        if not ok then error({ status = 400, message = 'Could not set its cue: ' .. tostring(failure) }, 0) end
    end
end

local function answerEvent(object, track)
    local target = prop(track, 'target')
    for _, entry in ipairs(trackEvents(track)) do
        if entry.object == object then
            return describeEvent(entry, track, isHandle(target) and showHref(target) or nil)
        end
    end
    return nil
end

-- A new event goes in the track's first sub-track, a new marker in the
-- marker track. A track with no sub-track yet has none to put it in.
local function addEvent(no, key, body)
    local _, track = findTimecodeTrack(no, key)
    if not (body and body.timeSeconds ~= nil) then
        error({ status = 400, message = 'timeSeconds is needed' }, 0)
    end
    local holder = track
    if not isMarkerTrack(track) then
        local timeRange = children(track)[1]
        holder = timeRange and children(timeRange)[1]
        if not holder then
            error({ status = 400, message = 'That track has no events to add beside yet: record one in grandMA3 first' }, 0)
        end
    end
    local ok, object = pcall(function() return holder:Acquire() end)
    if not ok or not isHandle(object) then error({ status = 400, message = 'Could not add an event' }, 0) end
    applyEvent(object, track, body)
    return answerEvent(object, track)
end

local function updateEvent(no, key, id, body)
    local _, track = findTimecodeTrack(no, key)
    local entry = findEvent(track, id)
    applyEvent(entry.object, track, body)
    return answerEvent(entry.object, track)
end

local function deleteEvent(no, key, id)
    local _, track = findTimecodeTrack(no, key)
    local entry = findEvent(track, id)
    local described = answerEvent(entry.object, track)
    local object = entry.object
    local ok, failure = pcall(function() object:Parent():Delete(object.index) end)
    if not ok then error({ status = 400, message = 'Could not delete event ' .. id .. ': ' .. tostring(failure) }, 0) end
    return { deleted = described }
end


-- Changing the show ---------------------------------------------------------

-- Reading is always allowed; the rest only as the window says.
local function allowed(permission)
    if permission == 'read' then return true end
    return state.allowed and state.allowed[permission]
end

local function require_permission(permission)
    if not allowed(permission) then
        error({ status = 403, message = 'MAson does not allow ' .. permission ..
            '. Allow it in the plugin\'s window on the console.' }, 0)
    end
end

local function setProperties(object, values)
    local changed = array()
    for name, value in pairs(values or {}) do
        local ok, failure = pcall(function() object:Set(name, tostring(value)) end)
        if not ok then
            error({ status = 400, message = 'Could not set ' .. name .. ': ' .. tostring(failure) }, 0)
        end
        changed[#changed + 1] = name
    end
    return changed
end


-- Playback -----------------------------------------------------------------
--
-- Going, pausing and stopping sequences, executors, timecodes, timers and
-- macros, and moving faders: each needs `playback` allowed. Each action is
-- the command an operator would type, on the object's own command-line
-- address (`Go+ Sequence 7`, `Off Page 1.101`); faders are set with
-- SetFader, as grandMA3's object API has it.

-- What each kind of object can be asked to do, as a command.
local VERBS = {
    sequence = { go = 'Go+', goback = 'Go-', off = 'Off', pause = 'Pause' },
    executor = { go = 'Go+', goback = 'Go-', off = 'Off', pause = 'Pause' },
    timecode = { go = 'Go+', off = 'Off', pause = 'Pause' },
    timer = { go = 'Go+', off = 'Off', pause = 'Pause' },
    macro = { go = 'Go+' },
}

-- The faders a sequence or executor has. grandMA3 reads an unknown token as
-- the master, so the name is checked here.
local FADERS = { master = 'FaderMaster', x = 'FaderX', temp = 'FaderTemp', rate = 'FaderRate', speed = 'FaderSpeed', crossfade = 'FaderCrossFade' }

local function commandAddr(object)
    local ok, addr = pcall(function() return object:ToAddr() end)
    if ok and type(addr) == 'string' and addr ~= '' then return addr end
    error({ status = 400, message = 'Could not address ' .. tostring(nativeAddr(object)) .. ' on the command line' }, 0)
end

local function runCommand(command)
    local ok, result = pcall(Cmd, command)
    result = tostring(result)
    -- grandMA3 2.5 answers `OK`.
    if not ok or result:upper() ~= 'OK' then
        error({ status = 400, message = command .. ': ' .. result }, 0)
    end
    return { command = command, result = result }
end

local function act(object, kind, action)
    local verb = VERBS[kind][action]
    if not verb then error({ status = 404, message = 'A ' .. kind .. ' can\'t ' .. tostring(action) }, 0) end
    return runCommand(verb .. ' ' .. commandAddr(object))
end

-- The programmer's modes: highlight, solo, freeze, preview and blind, each
-- turned on or off with its keyword (`Blind On`), or toggled as its key
-- would be. Which are on can't be read back: they show only as icons in
-- the command line's status bar, late, and Freeze not even there.
local MODES = { highlight = 'Highlight', solo = 'Solo', freeze = 'Freeze', preview = 'Preview', blind = 'Blind' }

local function setMode(mode, body)
    local keyword = MODES[mode]
    if not keyword then error({ status = 404, message = 'No programmer mode ' .. tostring(mode) }, 0) end
    local on = body and body.on
    if on ~= nil and type(on) ~= 'boolean' then error({ status = 400, message = 'Send {"on": true} or {"on": false}, or nothing to toggle it' }, 0) end
    if on == nil then return runCommand(keyword) end
    return runCommand(keyword .. (on and ' On' or ' Off'))
end

-- Clear as its key does (selection, then active values, then all), or one
-- of them by name.
local CLEARS = { selection = 'ClearSelection', active = 'ClearActive', all = 'ClearAll' }

local function clearProgrammer(body)
    local scope = body and body.scope
    if scope == nil then return runCommand('Clear') end
    local keyword = CLEARS[scope]
    if not keyword then error({ status = 400, message = 'scope is selection, active or all, or left out to clear as the key does' }, 0) end
    return runCommand(keyword)
end

-- {"value": 0 to 100, "fader": "master"}; the fader is the master unless
-- given, and only a sequence or executor has the others.
local function setFader(object, body, others)
    local value = tonumber(body and body.value)
    if not value or value < 0 or value > 100 then
        error({ status = 400, message = 'Send {"value": 0 to 100}' }, 0)
    end
    local name = tostring(body.fader or 'master'):lower()
    local token = FADERS[name]
    if not token or (name ~= 'master' and not others) then
        error({ status = 400, message = 'No fader ' .. tostring(body.fader) }, 0)
    end
    local ok, failure = pcall(function() object:SetFader({ value = value, token = token }) end)
    if not ok then error({ status = 400, message = 'Could not set the fader: ' .. tostring(failure) }, 0) end
    -- grandMA3 moves it once the request is answered: read now, it would
    -- still say where it was.
    return { fader = name, value = value }
end

local function sequenceAction(no, action, body)
    local sequence = findSequence(no)
    if action == 'fader' then return setFader(sequence, body, true) end
    if action == 'goto' then
        local number = tonumber(body and body.cue)
        if not number then error({ status = 400, message = 'Send {"cue": <number>}' }, 0) end
        if not childByNumber(sequence, number) then
            error({ status = 404, message = 'No cue ' .. string.format('%g', number) .. ' in sequence ' .. no }, 0)
        end
        return runCommand('Goto ' .. commandAddr(sequence) .. ' Cue ' .. string.format('%g', number))
    end
    return act(sequence, 'sequence', action)
end

-- Key functions that act while the key is held: pressed, they're turned
-- on, released, off. Swop is Swap on the command line.
local HELD = { Flash = 'Flash', Temp = 'Temp', Swop = 'Swap', Black = 'Black' }

-- Pressing or releasing an executor's key does what it's set to: a custom
-- command (read back with the executor already in it), or its key function
-- on the executor.
local function executorKey(executor, release)
    local addr = commandAddr(executor)
    local prefix = release and 'KeyUnpress' or 'Key'
    if displayProp(executor, prefix .. 'UseCustomCommand') == 'Yes' then
        local command = trim(displayProp(executor, prefix .. 'Command') or '')
        if command ~= '' then return runCommand(command) end
    end
    local key = trim(displayProp(executor, 'KeyPress') or '')
    if release then
        if HELD[key] then return runCommand(HELD[key] .. ' Off ' .. addr) end
        local unpress = trim(displayProp(executor, 'KeyUnpress') or '')
        if unpress == '' or unpress == 'None' then return { command = nil, result = 'Nothing to do' } end
        return runCommand(unpress .. ' ' .. addr)
    end
    if key == '' or key == 'None' then error({ status = 400, message = 'Its key does nothing' }, 0) end
    -- Goto asks which cue: POST .../goto would say.
    if key == 'Goto' then error({ status = 400, message = 'Its key asks for a cue, which a request can\'t answer' }, 0) end
    if HELD[key] then return runCommand(HELD[key] .. ' On ' .. addr) end
    return runCommand(key .. ' ' .. addr)
end

local function executorAction(pageNo, no, action, body)
    local executor = findIn(findIn(DataPool().Pages, pageNo, 'page'), no, 'executor')
    if action == 'fader' then return setFader(executor, body, true) end
    if action == 'press' then return executorKey(executor, false) end
    if action == 'release' then return executorKey(executor, true) end
    return act(executor, 'executor', action)
end

-- Moves a timecode's cursor, playing or not: {"seconds": 12.5}.
local function timecodeAction(no, action, body)
    local timecode = findIn(DataPool().Timecodes, no, 'timecode')
    if action ~= 'goto' then return act(timecode, 'timecode', action) end
    local seconds = tonumber(body and body.seconds)
    if not seconds or seconds < 0 then error({ status = 400, message = 'Send {"seconds": <from its start>}' }, 0) end
    local ok, failure = pcall(function() timecode:Set('Cursor', string.format('%.3f', seconds)) end)
    if not ok then error({ status = 400, message = 'Could not move its cursor: ' .. tostring(failure) }, 0) end
    return { seconds = seconds }
end

-- A master by its pool (`grand`, as GET /masters has it) and number.
local function masterFader(which, no, body)
    for _, pool in ipairs(children(ShowData().Masters)) do
        if (trim(cleanName(prop(pool, 'name'))) or ''):lower() == which:lower() then
            return setFader(findIn(pool, no, which .. ' master'), body, false)
        end
    end
    error({ status = 404, message = 'No masters called ' .. which }, 0)
end


-- Routes -------------------------------------------------------------------

local function info()
    return {
        name = 'MAson',
        version = PLUGIN_VERSION,
        api = API_VERSION,
        grandMA3 = Version(),
        host = { type = hostCall(HostType), model = hostCall(HostSubType), os = hostCall(HostOS) },
        show = prop(prop(Root(), 'manetsocket'), 'showfile'),
        allowed = {
            read = allowed('read') and true or false,
            create = allowed('create') and true or false,
            update = allowed('update') and true or false,
            delete = allowed('delete') and true or false,
            playback = allowed('playback') and true or false,
        },
    }
end

-- What grandMA3's System Info window shows: its build, the parameters and
-- memory the show uses, its drives and who's on the network.
local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }

-- "Oct  6 2026" and "17:36:13" as 2026-10-06T17:36:13 (the console's own time).
local function buildTime(date, time)
    local month, day, year = tostring(date or ''):match('^(%a+)%s+(%d+)%s+(%d+)$')
    if not MONTHS[month or ''] then return nil end
    local stamp = string.format('%s-%02d-%02d', year, MONTHS[month], tonumber(day))
    if tostring(time or ''):match('^%d%d:%d%d:%d%d$') then stamp = stamp .. 'T' .. time end
    return stamp
end

-- "2026-10-06 09:55:15 +0200" as 2026-10-06T09:55:15+02:00.
local function isoTime(text)
    local date, time, sign, hours, minutes = tostring(text or ''):match('^(%d+%-%d+%-%d+) (%d+:%d+:%d+) ([+-])(%d%d)(%d%d)$')
    if not date then return nil end
    return date .. 'T' .. time .. sign .. hours .. ':' .. minutes
end

local function memory(object)
    if not isHandle(object) then return nil end
    return { usedBytes = numberProp(object, 'MemoryFootprint'), maxBytes = numberProp(object, 'MemoryLimit') }
end

local function drives()
    local list = array()
    local selected = hostCall(function() return SelectedDrive().name end)
    for _, drive in ipairs(children(prop(prop(Root(), 'Temp'), 'DriveCollect'))) do
        local function mb(method)
            local ok, value = pcall(function() return drive[method](drive) end)
            if ok and type(value) == 'number' then return value end
            return nil
        end
        local name = displayProp(drive, 'Name')
        list[#list + 1] = {
            no = numberProp(drive, 'No'),
            name = name,
            type = displayProp(drive, 'DriveType'),
            freeMB = mb('GetMBFreeSpace'),
            totalMB = mb('GetMBTotalSpace'),
            selected = name ~= nil and name == selected,
        }
    end
    return list
end

-- The kinds of station System Info counts, as grandMA3 names them.
local STATION_KINDS = { Console = 'console', onPC = 'onPC', PU = 'pu', NetworkNode = 'node' }

local function network()
    local socket = prop(Root(), 'MAnetSocket')
    if not isHandle(socket) then return nil end
    local counts = { console = 0, onPC = 0, pu = 0, node = 0 }
    local list = array()
    for _, kind in ipairs(children(prop(socket, 'HostTypes'))) do
        local kindName = displayProp(kind, 'Name')
        if kindName and kindName ~= 'Undefined' then
            local count = 0
            for _, station in ipairs(children(kind)) do
                count = count + 1
                local ip = displayProp(station, 'IP')
                list[#list + 1] = {
                    name = displayProp(station, 'Name'),
                    type = kindName,
                    ip = (ip and ip:match('^%d+%.%d+%.%d+%.%d+$')) and ip or nil,
                    version = displayProp(station, 'VersionBig'),
                }
            end
            if STATION_KINDS[kindName] then counts[STATION_KINDS[kindName]] = count end
        end
    end
    local primary = displayProp(socket, 'PrimaryIP')
    return {
        hostName = displayProp(socket, 'HostName'),
        session = displayProp(socket, 'Session'),
        status = displayProp(socket, 'Status'),
        ip = (primary and primary:match('^%d+%.%d+%.%d+%.%d+$')) and primary or nil,
        sftp = yes(socket, 'EnableSFTP'),
        counts = counts,
        stations = list,
    }
end

local function system()
    local ok, build = pcall(BuildDetails)
    if not ok or type(build) ~= 'table' then build = {} end
    local livePatch = prop(ShowData(), 'LivePatch')
    return {
        serialNumber = hostCall(SerialNumber),
        host = { type = hostCall(HostType), model = hostCall(HostSubType), os = hostCall(HostOS), revision = hostCall(HostRevision) },
        software = {
            version = hostCall(Version),
            releaseType = hostCall(ReleaseType),
            codeType = build.CodeType,
            built = buildTime(build.CompileDate, build.CompileTime),
            gitHash = build.GitHash,
            gitDate = isoTime(build.GitDate),
        },
        parameters = { used = numberProp(livePatch, 'CountUIChannels'), available = numberProp(ShowData(), 'ParameterCount') },
        patch = { fixtures = numberProp(livePatch, 'CountFixtures'), subfixtures = numberProp(livePatch, 'CountSubFixtures') },
        memory = { showData = memory(ShowData()), mediaPools = memory(prop(ShowData(), 'MediaPools')) },
        drives = drives(),
        network = network(),
    }
end

-- The last requests answered, newest first, for GET /log; and, with
-- logging ticked in the window, each one written to the System Monitor
-- (Echo: not the command line history, where it would bury everything).
-- Anything that fails inside the plugin (a 500) is written to the command
-- line history as well, always, in red, with where to report it.
local LOG_SIZE = 100

local function logRequest(method, target, status, ms, result)
    local entry = {
        time = os.date('!%Y-%m-%dT%H:%M:%SZ'),
        method = method,
        path = target,
        status = status,
        ms = ms,
        error = status >= 400 and type(result) == 'table' and result.error or nil,
    }
    state.recent = state.recent or {}
    table.insert(state.recent, 1, entry)
    state.recent[LOG_SIZE + 1] = nil
    local line = string.format('%s: %s %s %d (%d ms)', pluginName, method, target, status, ms)
    if entry.error then line = line .. ': ' .. tostring(entry.error) end
    if status >= 500 then
        pcall(ErrPrintf, line .. '. Please report it: ' .. SUPPORT .. '/issues')
    elseif state.logRequests then
        pcall(Echo, line)
    end
end

local function recentRequests()
    local list = array()
    for _, entry in ipairs(state.recent or {}) do list[#list + 1] = entry end
    return { logging = state.logRequests and true or false, requests = list }
end

-- What answers at the root, for whoever finds the port: where the docs are.
local DOCS_URL = 'https://garethnunns.github.io/mason/'
local function welcome()
    return {
        name = 'MAson',
        version = PLUGIN_VERSION,
        api = API_VERSION,
        docs = DOCS_URL,
        info = '/api/v1/info',
    }
end

local function depthOf(query, default)
    local depth = tonumber(query.depth) or default
    if depth < 0 then depth = 0 end
    if depth > MAX_DEPTH then depth = MAX_DEPTH end
    return depth
end

local function readObject(query)
    local object = resolve(query)
    return describe(object, depthOf(query, 1), {
        props = query.props ~= '0' and query.props ~= 'false',
        only = split(query.only),
        limit = tonumber(query.limit) or DEFAULT_LIMIT,
    }, nil, tonumber(query.offset))
end

local function readShow(query, rest)
    local object = showObject(rest)
    return describe(object, depthOf(query, 1), {
        props = query.props ~= '0' and query.props ~= 'false',
        only = split(query.only),
        limit = tonumber(query.limit) or DEFAULT_LIMIT,
        segment = showSegment,
    }, showHref(object), tonumber(query.offset))
end

local function readPixels(query, no, modeNo)
    local fixtureType = findFixtureType(tonumber(no))
    if not fixtureType then error({ status = 404, message = 'No fixture type ' .. no }, 0) end
    local mode = findMode(fixtureType, tonumber(modeNo))
    if not mode then error({ status = 404, message = 'No mode ' .. modeNo .. ' in fixture type ' .. no }, 0) end
    return modePixels(fixtureType, mode)
end

-- [method, pattern, permission, handler(query, body, captures...)]
local routes = {
    { 'GET', '^/$', nil, function() return welcome() end },
    { 'GET', '^/api/v1/?$', nil, function() return welcome() end },
    { 'GET', '^/api/v1/info$', nil, function() return info() end },
    { 'GET', '^/api/v1/log$', 'read', function() return recentRequests() end },
    { 'GET', '^/api/v1/system$', 'read', function() return system() end },
    { 'GET', '^/api/v1/object$', 'read', function(query) return readObject(query) end },
    { 'GET', '^/api/v1/patch$', 'read', function(query) return patchFixtures(query) end },
    { 'GET', '^/api/v1/fixturetypes$', 'read', function() return fixtureTypes() end },
    { 'GET', '^/api/v1/fixturetypes/(%d+)/modes/(%d+)/pixels$', 'read',
        function(query, _, no, modeNo) return readPixels(query, no, modeNo) end },
    { 'GET', '^/api/v1/sequences$', 'read', function(query) return sequencesList(query) end },
    { 'GET', '^/api/v1/sequences/([%d%.]+)$', 'read', function(_, _, no) return describeSequence(findSequence(no), true) end },
    { 'GET', '^/api/v1/playback$', 'read', function() return playback() end },
    { 'GET', '^/api/v1/timecodes$', 'read', function() return timecodesList() end },
    { 'GET', '^/api/v1/timecodes/(%d+)$', 'read', function(_, _, no)
        return describeTimecode(findIn(DataPool().Timecodes, no, 'timecode'))
    end },
    { 'GET', '^/api/v1/timecodes/(%d+)/tracks/(%d+%.%d+)/events$', 'read',
        function(_, _, no, key) return timecodeEvents(no, key) end },
    { 'POST', '^/api/v1/timecodes/(%d+)/tracks/(%d+%.%d+)/events$', 'create',
        function(_, body, no, key) return addEvent(no, key, body) end },
    { 'PATCH', '^/api/v1/timecodes/(%d+)/tracks/(%d+%.%d+)/events/([%d%.]+)$', 'update',
        function(_, body, no, key, id) return updateEvent(no, key, id, body) end },
    { 'DELETE', '^/api/v1/timecodes/(%d+)/tracks/(%d+%.%d+)/events/([%d%.]+)$', 'delete',
        function(_, _, no, key, id) return deleteEvent(no, key, id) end },
    { 'PATCH', '^/api/v1/sequences/([%d%.]+)/cues/([%d%.]+)$', 'update',
        function(_, body, no, number) return updateCue(no, number, body) end },
    { 'PATCH', '^/api/v1/sequences/([%d%.]+)/cues/([%d%.]+)/parts/(%d+)$', 'update',
        function(_, body, no, number, part) return updatePart(no, number, part, body) end },
    { 'GET', '^/api/v1/appearances$', 'read', function() return appearances() end },
    { 'GET', '^/api/v1/macros$', 'read', function() return macros() end },
    { 'GET', '^/api/v1/macros/(%d+)$', 'read', function(_, _, no) return macro(no) end },
    { 'GET', '^/api/v1/groups$', 'read', function() return groups() end },
    { 'GET', '^/api/v1/groups/(%d+)$', 'read', function(query, _, no) return group(no, query) end },
    { 'GET', '^/api/v1/presets$', 'read', function() return presetPools() end },
    { 'GET', '^/api/v1/presets/([^/]+)$', 'read', function(_, _, which) return presets(urlDecode(which)) end },
    { 'GET', '^/api/v1/pages$', 'read', function() return pages() end },
    { 'GET', '^/api/v1/pages/(%d+)$', 'read', function(_, _, no) return page(no) end },
    { 'GET', '^/api/v1/timers$', 'read', function() return timers() end },
    { 'GET', '^/api/v1/masters$', 'read', function() return masters() end },
    { 'GET', '^/api/v1/images$', 'read', function() return mediaList('images') end },
    { 'GET', '^/api/v1/images/(%d+)$', 'read', function(_, _, no) return mediaOne('images', no) end },
    { 'GET', '^/api/v1/gobos$', 'read', function() return mediaList('gobos') end },
    { 'GET', '^/api/v1/gobos/(%d+)$', 'read', function(_, _, no) return mediaOne('gobos', no) end },
    { 'GET', '^/api/v1/symbols$', 'read', function() return mediaList('symbols') end },
    { 'GET', '^/api/v1/symbols/(%d+)$', 'read', function(_, _, no) return mediaOne('symbols', no) end },
    { 'GET', '^/api/v1/videos$', 'read', function() return mediaList('videos') end },
    { 'GET', '^/api/v1/videos/(%d+)$', 'read', function(_, _, no) return mediaOne('videos', no) end },
    { 'GET', '^/api/v1/sounds$', 'read', function() return mediaList('sounds') end },
    { 'GET', '^/api/v1/sounds/(%d+)$', 'read', function(_, _, no) return mediaOne('sounds', no) end },
    { 'GET', '^/api/v1/meshes$', 'read', function() return mediaList('meshes') end },
    { 'GET', '^/api/v1/meshes/(%d+)$', 'read', function(_, _, no) return mediaOne('meshes', no) end },
    -- Playback: see Playback.
    { 'POST', '^/api/v1/sequences/([%d%.]+)/(%a+)$', 'playback',
        function(_, body, no, action) return sequenceAction(no, action, body) end },
    { 'POST', '^/api/v1/pages/(%d+)/executors/(%d+)/(%a+)$', 'playback',
        function(_, body, pageNo, no, action) return executorAction(pageNo, no, action, body) end },
    { 'POST', '^/api/v1/masters/(%a+)/(%d+)/fader$', 'playback',
        function(_, body, which, no) return masterFader(which, no, body) end },
    { 'POST', '^/api/v1/timecodes/(%d+)/(%a+)$', 'playback',
        function(_, body, no, action) return timecodeAction(no, action, body) end },
    { 'POST', '^/api/v1/timers/(%d+)/(%a+)$', 'playback', function(_, _, no, action)
        return act(findIn(DataPool().Timers, no, 'timer'), 'timer', action)
    end },
    { 'POST', '^/api/v1/programmer/clear$', 'playback', function(_, body) return clearProgrammer(body) end },
    { 'POST', '^/api/v1/programmer/(%a+)$', 'playback', function(_, body, mode) return setMode(mode, body) end },
    { 'POST', '^/api/v1/macros/(%d+)/(%a+)$', 'playback', function(_, _, no, action)
        return act(findIn(DataPool().Macros, no, 'macro'), 'macro', action)
    end },
    -- The show from ShowData down, by names and numbers: see Show paths.
    { 'GET', '^/api/v1/show(/?.*)$', 'read', function(query, _, rest) return readShow(query, rest) end },
    { 'PATCH', '^/api/v1/show(/?.*)$', 'update', function(_, body, rest)
        local object = showObject(rest)
        local changed = setProperties(object, body and body.properties)
        return { changed = changed, object = describe(object, 0, { props = true, limit = DEFAULT_LIMIT }, showHref(object)) }
    end },
    { 'POST', '^/api/v1/show(/?.*)$', 'create', function(_, body, rest)
        local object = showObject(rest)
        local ok, child = pcall(function() return object:Acquire() end)
        if not ok or not isHandle(child) then
            error({ status = 400, message = 'Could not add a child to ' .. tostring(nativeAddr(object)) }, 0)
        end
        setProperties(child, body and body.properties)
        return { object = describe(child, 0, { props = true, limit = DEFAULT_LIMIT }, showHref(child)) }
    end },
    { 'DELETE', '^/api/v1/show(/?.*)$', 'delete', function(_, _, rest)
        local object = showObject(rest)
        local parent = object:Parent()
        local path = nativeAddr(object)
        local ok, failure = pcall(function() parent:Delete(object.index) end)
        if not ok then error({ status = 400, message = 'Could not delete ' .. tostring(path) .. ': ' .. tostring(failure) }, 0) end
        return { deleted = path }
    end },
    -- Changes the properties given in the body's `properties`.
    { 'PATCH', '^/api/v1/object$', 'update', function(query, body)
        local object = resolve(query)
        local changed = setProperties(object, body and body.properties)
        return { changed = changed, object = describe(object, 0, { props = true, limit = DEFAULT_LIMIT }) }
    end },
    -- Adds a child to the object, with the body's `properties` set on it.
    { 'POST', '^/api/v1/object/children$', 'create', function(query, body)
        local object = resolve(query)
        local ok, child = pcall(function() return object:Acquire() end)
        if not ok or not isHandle(child) then
            error({ status = 400, message = 'Could not add a child to ' .. tostring(nativeAddr(object)) }, 0)
        end
        setProperties(child, body and body.properties)
        return { object = describe(child, 0, { props = true, limit = DEFAULT_LIMIT }) }
    end },
    { 'DELETE', '^/api/v1/object$', 'delete', function(query)
        local object = resolve(query)
        local parent = object:Parent()
        local path = nativeAddr(object)
        local ok, failure = pcall(function() parent:Delete(object.index) end)
        if not ok then error({ status = 400, message = 'Could not delete ' .. tostring(path) .. ': ' .. tostring(failure) }, 0) end
        return { deleted = path }
    end },
    -- A command, as typed on the command line. As a command can do anything,
    -- it needs create, update and delete all allowed.
    { 'POST', '^/api/v1/command$', 'command', function(_, body)
        local command = body and body.command
        if type(command) ~= 'string' or command == '' then
            error({ status = 400, message = 'Send {"command": "..."}' }, 0)
        end
        local ok, result = pcall(Cmd, command)
        return { ok = ok, result = tostring(result) }
    end },
}


-- HTTP ---------------------------------------------------------------------

local STATUS_TEXT = {
    [200] = 'OK', [204] = 'No Content', [400] = 'Bad Request', [403] = 'Forbidden', [404] = 'Not Found',
    [405] = 'Method Not Allowed', [413] = 'Payload Too Large', [500] = 'Internal Server Error',
}

local function parseQuery(queryString)
    local query = {}
    for key, value in (queryString or ''):gmatch('([^&=]+)=([^&]*)') do
        query[urlDecode(key)] = urlDecode(value)
    end
    return query
end

local function respond(client, status, body)
    local payload = body ~= nil and encode(body) or ''
    client:send(table.concat({
        'HTTP/1.1 ' .. status .. ' ' .. (STATUS_TEXT[status] or 'Error'),
        'Content-Type: application/json; charset=utf-8',
        'Content-Length: ' .. #payload,
        'Access-Control-Allow-Origin: *',
        'Access-Control-Allow-Methods: GET, POST, PATCH, DELETE, OPTIONS',
        'Access-Control-Allow-Headers: Content-Type',
        -- Lets a page served from elsewhere on the network (a Designer
        -- plugin, say) reach the console: Chrome asks for this.
        'Access-Control-Allow-Private-Network: true',
        'Connection: close',
        '', ''
    }, '\r\n') .. payload)
end

-- Answers one request: the method and target, the query and the body
-- already read. Separate from the socket, so it can be tested.
local function answer(method, target, body)
    if method == 'OPTIONS' then return 204, nil end
    local path, queryString = target:match('^([^?]*)%??(.*)$')
    local query = parseQuery(queryString)
    local known = false
    for _, route in ipairs(routes) do
        local captures = { path:match(route[2]) }
        if #captures > 0 then
            known = true
            if route[1] == method then
                local permission = route[3]
                local ok, result = pcall(function()
                    if permission == 'command' then
                        require_permission('create'); require_permission('update'); require_permission('delete')
                    elseif permission then
                        require_permission(permission)
                    end
                    local decoded
                    if body and body ~= '' then decoded = decode(body) end
                    -- A pattern with no captures matches with the whole path.
                    if captures[1] == path then captures = {} end
                    return route[4](query, decoded, table.unpack(captures))
                end)
                if ok then return 200, result end
                if type(result) == 'table' and result.status then
                    return result.status, { error = result.message }
                end
                return 500, { error = tostring(result), report = SUPPORT .. '/issues' }
            end
        end
    end
    if known then return 405, { error = method .. ' is not allowed on ' .. path } end
    return 404, { error = 'Unknown path ' .. path }
end

local function handle(client)
    client:settimeout(CLIENT_TIMEOUT_SECONDS)
    local requestLine = client:receive('*l')
    if not requestLine then return end
    local length = 0
    while true do
        local line = client:receive('*l')
        if not line or line == '' then break end
        local value = line:match('^[Cc]ontent%-[Ll]ength:%s*(%d+)')
        if value then length = tonumber(value) end
    end
    local method, target = requestLine:match('^(%u+)%s+(%S+)')
    if not method then return respond(client, 400, { error = 'Not an HTTP request' }) end
    if length > MAX_BODY then return respond(client, 413, { error = 'The body is too large' }) end
    local body = ''
    if length > 0 then body = client:receive(length) or '' end
    -- LuaSocket's clock, as os.clock counts the CPU time of all grandMA3.
    local socket = package.loaded.socket
    local clock = socket and socket.gettime or os.clock
    local started = clock()
    local status, result = answer(method, target, body)
    respond(client, status, result)
    logRequest(method, target, status, math.floor((clock() - started) * 1000 + 0.5), result)
end


-- Settings -----------------------------------------------------------------

local function readSettings()
    local allowedNow = {}
    for _, permission in ipairs(PERMISSIONS) do
        local value = GetVar(GlobalVars(), VAR_PREFIX .. permission)
        if value == nil then
            allowedNow[permission] = DEFAULT_ALLOWED[permission]
        else
            allowedNow[permission] = tostring(value) == '1'
        end
    end
    -- Reading is always allowed, whatever an earlier version saved.
    allowedNow.read = true
    -- GetVar answers nothing at all, not even nil, for a variable not set.
    local saved = GetVar(GlobalVars(), VAR_PREFIX .. 'port')
    local port = tonumber(saved or '') or DEFAULT_PORT
    return allowedNow, port
end

local function saveSettings(allowedNow, port)
    for _, permission in ipairs(PERMISSIONS) do
        SetVar(GlobalVars(), VAR_PREFIX .. permission, allowedNow[permission] and '1' or '0')
    end
    SetVar(GlobalVars(), VAR_PREFIX .. 'port', tostring(port))
end

-- Whether each request is written to the System Monitor: off unless ticked.
local function readLogging()
    return tostring(GetVar(GlobalVars(), VAR_PREFIX .. 'log') or '') == '1'
end

local function saveLogging(on)
    SetVar(GlobalVars(), VAR_PREFIX .. 'log', on and '1' or '0')
    state.logRequests = on
end

local LOG_LABEL = 'Log requests to the System Monitor'

local LABELS = { read = 'Allow reading', create = 'Allow creating', update = 'Allow updating', delete = 'Allow deleting', playback = 'Allow playback' }

-- The plugin's window: whether it is running, its port and what it allows.
-- Answers what to do: 'start', 'stop' or nil to leave it as it is.
local function settingsWindow()
    local allowedNow, port = readSettings()
    local states = {}
    for _, permission in ipairs(PERMISSIONS) do
        if permission ~= 'read' then
            states[#states + 1] = { name = LABELS[permission], state = allowedNow[permission] }
        end
    end
    states[#states + 1] = { name = LOG_LABEL, state = readLogging() }
    local running = state.running
    local commands = running
        and { { value = 1, name = 'Apply' }, { value = 2, name = 'Stop' }, { value = 0, name = 'Cancel' } }
        or { { value = 1, name = 'Start' }, { value = 0, name = 'Cancel' } }
    local result = MessageBox({
        title = 'MAson v' .. PLUGIN_VERSION,
        message = (running and ('Running on port ' .. tostring(state.port) .. '.') or 'Stopped.') ..
            '\nReading is always allowed; creating, updating, deleting and playback each have to be.' ..
            '\nCommands need creating, updating and deleting.',
        commands = commands,
        states = states,
        inputs = { { name = 'Port', value = tostring(port), whiteFilter = '0123456789', vkPlugin = 'NumericInput' } },
        autoCloseOnInput = false,
    })
    if not result or result.result == 0 then return nil end
    for _, permission in ipairs(PERMISSIONS) do
        local value = result.states and result.states[LABELS[permission]]
        if value ~= nil and permission ~= 'read' then allowedNow[permission] = value and true or false end
    end
    local newPort = tonumber(result.inputs and result.inputs.Port) or port
    saveSettings(allowedNow, newPort)
    if result.states and result.states[LOG_LABEL] ~= nil then saveLogging(result.states[LOG_LABEL] and true or false) end
    state.allowed = allowedNow
    if result.result == 2 then return 'stop' end
    if running and newPort ~= state.port then return 'restart' end
    return 'start'
end

-- The addresses it can be reached on: each interface grandMA3 has with a
-- link, but not loopback or link-local (169.254) ones.
local function addresses()
    local list = {}
    local ok, interfaces = pcall(function() return Root().Interfaces end)
    if not ok or not isHandle(interfaces) then return list end
    for _, interface in ipairs(children(interfaces)) do
        if displayProp(interface, 'Link') == 'Yes' then
            for _, ip in ipairs(children(interface)) do
                local address = displayProp(ip, 'IP')
                if address and address ~= '' and not address:match('^127%.') and not address:match('^169%.254%.') then
                    list[#list + 1] = { ip = address, interface = trim(cleanName(prop(interface, 'name'))) }
                end
            end
        end
    end
    return list
end

-- The window, built from grandMA3's UI objects so its tick boxes are one
-- list in order (MessageBox sorts them by name, in a grid). Answers what
-- to do, as settingsWindow does, or nil and why if it couldn't be built.
local WINDOW = 'MAsonWindow'

local function themeColour(group, name)
    local ok, value = pcall(function() return Root().ColorTheme.ColorGroups[group][name] end)
    if ok then return value end
    return nil
end

local function buildWindow(allowedNow, port, logging)
    local display = GetFocusDisplay()
    local overlay = display.ScreenOverlay
    local old = overlay:FindRecursive(WINDOW)
    if old then overlay:Remove(old:Index()) end

    local running = state.running
    local chosen = { result = nil }
    local boxes = {}

    local window = overlay:Append('BaseInput')
    window.Name = WINDOW
    window.H = '0'
    window.W = '620'
    window.MaxSize = string.format('%s,%s', display.W * 0.8, display.H)
    window.MinSize = string.format('%s,0', display.W * 0.25)
    window.Columns = 1
    window.Rows = 2
    window[1][1].SizePolicy = 'Fixed'
    window[1][1].Size = '60'
    window[1][2].SizePolicy = 'Stretch'
    window.AutoClose = 'No'
    window.CloseOnEscape = 'Yes'

    local titleBar = window:Append('TitleBar')
    titleBar.Columns = 2
    titleBar.Rows = 1
    titleBar.Anchors = '0,0'
    titleBar[2][2].SizePolicy = 'Fixed'
    titleBar[2][2].Size = '50'
    titleBar.Texture = 'corner2'
    local title = titleBar:Append('TitleButton')
    title.Text = 'MAson v' .. PLUGIN_VERSION
    title.Texture = 'corner1'
    title.Anchors = '0,0'
    local close = titleBar:Append('CloseButton')
    close.Anchors = '1,0'
    close.Texture = 'corner2'

    -- Where it's running: the heading in green, then each address.
    local heading, lines = 'Stopped.', {}
    if running then
        local found = addresses()
        if #found == 0 then
            heading = 'Running on port ' .. tostring(state.port) .. '.'
        else
            heading = 'Running on:'
            for _, address in ipairs(found) do
                lines[#lines + 1] = address.ip .. ':' .. tostring(state.port) .. '  (' .. address.interface .. ')'
            end
        end
    end

    local rows = {
        { 'heading', 40 },
        { 'addresses', #lines > 0 and (#lines * 28 + 8) or 0 },
        { 'port', 70 },
        { 'allowed', 40 },
        { 'note', 36 },
        { 'list', #PERMISSIONS * 60 + 10 },
        { 'all', 70 },
        { 'log', 70 },
        { 'buttons', 70 },
    }
    local at = {}
    local frame = window:Append('DialogFrame')
    frame.H = '100%'
    frame.W = '100%'
    frame.Columns = 1
    frame.Rows = #rows
    frame.Anchors = { left = 0, right = 0, top = 1, bottom = 1 }
    for row, entry in ipairs(rows) do
        frame[1][row].SizePolicy = 'Fixed'
        frame[1][row].Size = tostring(entry[2])
        at[entry[1]] = row - 1
    end

    local function text(row, value, colourHandle, top, bottom)
        local label = frame:Append('UIObject')
        label.Text = value
        label.Anchors = { left = 0, right = 0, top = row, bottom = row }
        label.Padding = { left = 20, right = 20, top = top or 4, bottom = bottom or 4 }
        label.Font = 'Regular20'
        label.TextalignmentH = 'Left'
        label.HasHover = 'No'
        label.BackColor = themeColour('Global', 'Transparent')
        if colourHandle then label.TextColor = colourHandle end
        return label
    end
    text(at.heading, heading, running and themeColour('Global', 'SuccessText') or nil, 10, 0)
    if #lines > 0 then text(at.addresses, table.concat(lines, '\n'), nil, 0, 4) end
    text(at.note, '(Reading is always allowed. Commands need creating, updating and deleting allowed.)', themeColour('Global', 'LabelText'), 0, 8)
    text(at.allowed, 'Allowed requests', nil, 14, 0).Font = 'Medium20'

    -- Apply is only there to press once something has changed.
    local applyButton
    local portEdit = frame:Append('LineEdit')
    local logBox
    local function changed()
        if tonumber(portEdit.Content) ~= port then return true end
        if logBox and (logBox.State == 1) ~= (logging and true or false) then return true end
        for permission, box in pairs(boxes) do
            if (box.State == 1) ~= (allowedNow[permission] and true or false) then return true end
        end
        return false
    end
    -- Every tick box, to be bold while ticked.
    local ticks = {}
    local function refresh()
        for _, box in ipairs(ticks) do box.Font = box.State == 1 and 'Medium20' or 'Regular20' end
        if applyButton and running then applyButton.Enabled = changed() and 'Yes' or 'No' end
    end

    portEdit.Anchors = { left = 0, right = 0, top = at.port, bottom = at.port }
    portEdit.Margin = { left = 10, right = 10, top = 5, bottom = 5 }
    portEdit.Prompt = 'Port: '
    portEdit.Font = 'Medium20'
    portEdit.Content = tostring(port)
    portEdit.Filter = '0123456789'
    portEdit.VkPluginName = 'NumericInput'
    portEdit.MaxTextLength = 5
    portEdit.TextAutoAdjust = 'Yes'
    portEdit.PluginComponent = componentHandle
    portEdit.TextChanged = 'MAsonPort'

    local list = frame:Append('UILayoutGrid')
    list.Columns = 1
    list.Rows = #PERMISSIONS
    list.Anchors = { left = 0, right = 0, top = at.list, bottom = at.list }
    list.Margin = { left = 10, right = 10, top = 5, bottom = 5 }
    for i, permission in ipairs(PERMISSIONS) do
        list[1][i].SizePolicy = 'Fixed'
        list[1][i].Size = '60'
        local box = list:Append('CheckBox')
        box.Anchors = { left = 0, right = 0, top = i - 1, bottom = i - 1 }
        -- Under "Allowed requests", each is just its verb: Create, Read.
        box.Text = permission:sub(1, 1):upper() .. permission:sub(2)
        box.TextalignmentH = 'Left'
        box.Font = 'Regular20'
        box.State = allowedNow[permission] and 1 or 0
        -- Green while ticked, its text and tick as it was rather than yellow:
        -- a ticked box's background, text and tick are ActiveBackColor,
        -- ActiveTextColor and SelectedIconColor.
        box.ActiveBackColor = themeColour('Button', 'BackgroundPlease')
        box.ActiveTextColor = box.TextColor
        box.SelectedIconColor = box.TextColor
        ticks[#ticks + 1] = box
        if permission == 'read' then
            -- Reading is always allowed: shown ticked, and can't be changed.
            box.State = 1
            box.Enabled = 'No'
        else
            box.PluginComponent = componentHandle
            box.Clicked = 'MAsonToggle'
            boxes[permission] = box
        end
    end

    -- Allow all, kept in step with the tick boxes above it.
    local allBox = frame:Append('CheckBox')
    allBox.Anchors = { left = 0, right = 0, top = at.all, bottom = at.all }
    allBox.Margin = { left = 10, right = 10, top = 5, bottom = 5 }
    allBox.Text = 'All'
    allBox.TextalignmentH = 'Left'
    allBox.PluginComponent = componentHandle
    allBox.Clicked = 'MAsonAll'
    local function allTicked()
        for _, box in pairs(boxes) do if box.State ~= 1 then return false end end
        return true
    end
    allBox.State = allTicked() and 1 or 0
    allBox.ActiveBackColor = themeColour('Button', 'BackgroundPlease')
    allBox.ActiveTextColor = allBox.TextColor
    allBox.SelectedIconColor = allBox.TextColor
    ticks[#ticks + 1] = allBox

    -- Whether each request is written to the System Monitor.
    logBox = frame:Append('CheckBox')
    logBox.Anchors = { left = 0, right = 0, top = at.log, bottom = at.log }
    logBox.Margin = { left = 10, right = 10, top = 5, bottom = 5 }
    logBox.Text = LOG_LABEL
    logBox.TextalignmentH = 'Left'
    logBox.PluginComponent = componentHandle
    logBox.Clicked = 'MAsonLog'
    logBox.State = logging and 1 or 0
    -- A setting rather than something allowed, so not green when ticked.
    logBox.ActiveBackColor = logBox.BackColor
    logBox.ActiveTextColor = logBox.TextColor
    logBox.SelectedIconColor = logBox.TextColor
    ticks[#ticks + 1] = logBox

    -- Each button: its text, the result it gives, its icon, and whether
    -- it stands out.
    local names = running
        and { { 'Apply', 1, 'ok', true }, { 'Stop', 2, 'PlaybackStop', true }, { 'Cancel', 0, 'close', false } }
        or { { 'Start', 1, 'ok', true }, { 'Cancel', 0, 'close', false } }
    local buttons = frame:Append('UILayoutGrid')
    buttons.Columns = #names
    buttons.Rows = 1
    buttons.Anchors = { left = 0, right = 0, top = at.buttons, bottom = at.buttons }
    for i, entry in ipairs(names) do
        local button = buttons:Append('Button')
        button.Anchors = { left = i - 1, right = i - 1, top = 0, bottom = 0 }
        button.Text = entry[1]
        button.Icon = entry[3]
        -- Centred, the icon sits under the text: put it to the text's left,
        -- which moves right as fewer buttons share the row.
        button.IconAlignmentH = 'Left'
        button.IconOffsetH = math.floor(100 + (930 / #names - 310) / 2)
        button.Font = entry[4] and 'Medium20' or 'Regular20'
        button.Textshadow = 1
        button.HasHover = 'Yes'
        button.PluginComponent = componentHandle
        button.Clicked = 'MAsonButton'
        button.Name = 'MAsonButton' .. entry[2]
        if entry[2] == 1 then
            button.BackColor = themeColour('Button', 'BackgroundPlease')
            applyButton = button
        end
        if entry[2] == 2 then
            button.BackColor = themeColour('Button', 'BackgroundClear')
            button.TextColor = themeColour('Global', 'Bright')
            button.IconColor = themeColour('Global', 'Bright')
        end
    end
    refresh()

    signalTable.MAsonToggle = function(caller)
        caller.State = (caller.State == 1) and 0 or 1
        allBox.State = allTicked() and 1 or 0
        refresh()
    end
    signalTable.MAsonAll = function(caller)
        local on = caller.State ~= 1
        caller.State = on and 1 or 0
        for _, box in pairs(boxes) do box.State = on and 1 or 0 end
        refresh()
    end
    signalTable.MAsonPort = function() refresh() end
    signalTable.MAsonLog = function(caller)
        caller.State = (caller.State == 1) and 0 or 1
        refresh()
    end
    signalTable.MAsonButton = function(caller)
        if caller.Enabled == 'No' or caller.Enabled == false then return end
        chosen.result = tonumber(tostring(caller.Name):match('(%d+)$')) or 0
    end

    return window, chosen, boxes, portEdit, overlay, logBox
end

-- Shows the window and waits for a button, or for it to be closed.
local function customWindow()
    local allowedNow, port = readSettings()
    local logging = readLogging()
    local ok, window, chosen, boxes, portEdit, overlay, logBox = pcall(buildWindow, allowedNow, port, logging)
    if not ok then return nil, tostring(window) end
    while chosen.result == nil do
        coroutine.yield(0.05)
        if not overlay:FindRecursive(WINDOW) then chosen.result = 0 end
    end
    local result = chosen.result
    local states, newPort, newLogging = {}, port, logging
    if result ~= 0 then
        for permission, box in pairs(boxes) do states[permission] = box.State == 1 end
        newPort = tonumber(portEdit.Content) or port
        newLogging = logBox.State == 1
    end
    local still = overlay:FindRecursive(WINDOW)
    if still then overlay:Remove(still:Index()) end
    if result == 0 then return 'cancel' end
    for permission, value in pairs(states) do allowedNow[permission] = value end
    saveSettings(allowedNow, newPort)
    saveLogging(newLogging)
    state.allowed = allowedNow
    if result == 2 then return 'stop' end
    if state.running and newPort ~= state.port then return 'restart' end
    return 'start'
end


-- Logo ---------------------------------------------------------------------

-- logo:begin (scripts/embed_logo.py writes this from assets/logo.png)
local LOGO_PNG_HEX = table.concat({
    '89504e470d0a1a0a0000000d4948445200000080000000800806000000c33e61cb0000100049444154789cdc7d0bb4654955',
    'd8ae3ae7dccffbf4bf7b669861563be908ccc8cf26b21082ad01d10022286a4c30fe1093f809c668a22b029ae83231cb8144',
    '8c82268086a5646112143f49a041660087461406461d8766681866ba7bfaf33ef7dd7bcea9cadebb76d5a9f3bbefbed7dd4c',
    '2fabfbbe73eff9d4a9aafddfb56b570ad769b1000afe0615c55dbafe8a86c7a01070b7fbd07daf73c7bf099f85fbfcc52ed7',
    'fca55d1d7b1d9e7b4dc7bdef907b5f0e57564e5ea37e9db87a546c173d7fad39c73519a80ea087df04640fe093f8fd4474d3',
    '29b9ef3874977baf427bef809d957b61e7e58e00b47a4f4e510fddd900d493d042acbeefd70419ae1a02f401dd03fca4009b',
    '804cc3e2813994e331fc9c8eea388a9f33dbb6ef59bd576e89be3f04b35df5f32618cc1df033b058b905865ccf69ea2150df',
    '52fe7d3f50bf079690ec0e185b428fe370ca9e841a52348f5cae16325c310234005f033afd8e014ec04ef173141c7093e859',
    'cddf9f02e7a05047e4dca350d6da77b0bb0970b1719f2f07e0da1603c95c209c07df8eeabec308fc87f1780364f621395722',
    '121092108238e420c4ab1002e620c39522c2ae11a00bf0743c899f55013a62b84e05e81ed804680db72b8540d3f8b90846ed',
    'c7f397f0b80f8f97f148f7edc5cf9a7c8fcb9ec6ef35b00bf5412f789f2f86f5b2edcb6aedbe7aeb2e877b1c025ce23bd6f8',
    'bb051d8e8448163f8719f80e3108290a78083fa93d067b4d0319ae1a22ec0a0122e0c747a6f6117e50062aa4709d30b00181',
    'fc04fc4e0037b58f42a0106036f0fb0a5762d5262ca965a9745380b6dc78ff6607309bf74c02f22cc1aecbe3abaf63adb71d',
    'e0b15276b3e3fc92d27643bedb4d6d975562d7e93bd6b982dfede7d61901dce7b225a4388bdff7c1d0184408c721ce1acf19',
    'a007117683043b468018f8c4ea0f0bc513e09785e2333c6aa6fa63fa32149a808d08a03503b8d4ab38240ed8362082ff48a3',
    'a276c5c01ec90787013f5bdb50f514af8f6017e586facfa1aa7383adc6ed2335ee1d78ec61b86661eabee339ec2d7eb610d6',
    'fe3b1e11399692cc5c46a4584926c63e982077583788008808a9cd61d91057380a4bc811c6760d11e1448508bb42821d2140',
    '83f2f983b25d7b8a27c013b5679023221444f57a829f84e8070cff16aad7c000df2b40376a2608807a02038e8eb3a87d6a1b',
    '600fe498cfb9cfddb3dabed0a75cb836d44aa6d482035cdd37c067a6d8ab21d0917e6b67fa0be0fdd1aadc3032243383a365',
    '962699b188100691c1a403533e40c830348408c411ee458e70071c41ce7072d748b03002508b5f57d9efc4eef55ea1780416',
    '523a2419dcc680df8222d9cb143fd653fc4ec057c4f0f0388355fc4ebf81f4801593c013b5d607713cf6e3897dc8fff62aad',
    '56f188e215998b2202a42e597e825f4ea882c3848396e0b7047fe328d211710c052a3e83d207fcf914dc7d1a1f4c89f12ad0',
    '48b256ea91fadcef09fe34889d051df14a89970ae0ef28964197d84e3ca74a7c10bf6b83cf85df557d3268c4f32cc37c0daf',
    'ade1e90bf89a0d928ad8880b05e8f35909f76948d6b710f003b561b84e04be2164c0e3281d947632356b88084be9ac340f22',
    '222057c861a5bc0956cdfd70c65e421d01f50303914858140916428018f827b15bc4f209f823a1fa351cec01dc9a78c06fc1',
    '28491de0931c4a3cae3202d8a4f82a04eed3484d4036f0041cac1b0350438b54ad658a683f3a1d5d08d7bb9ef35fe63dd755',
    'af438645ded7735d3586b4f1bbba1e3d67e1213cfd9778bc1721f7b12c4fdf675562266add0c93b434ba2c4d9a95a3adbcf4',
    '88503eb854e630293d3740b5d99c7422c1c80b1642826d11c0d6357c2d1abe26968f949facc16d08fc19031c995cea015f40',
    '990e401d9ae9d173f0c4b35125fb3aecfc1829220c4244798112dd1b951c3c30baceb79fab5374e014f5f7c96fdb787f67bd',
    'ba93f3544014ce547f5f5f7beaf7f53de739110a823fc0af1fd026bbcbdaf573280a8a8008535398745a968371593c30290f',
    'c35ee44e2d2458481ca845810fc2f609f868a624c4f2877014d97e9ecc6090e690a7ab4cf1459a41fab832cd5e8d5ced1b59',
    'e381366584ce57275ad7eb2deca0c49a215aa7acb9948f1795aa551e0177cefbe2477a297bbbebdb70a28823ca79835f7e27',
    '37ea0d280cce0c525b6ceaa22cb351319ed9a2cc6665719a380189844b25210154e2605b24e845802ee07bb68f422c25e0cf',
    '6096a2a982409f65a8e0a590a6470b9b7c1fb2f797e1600e5b94a8e753301b8d0dcad839e537afcb79e5afabf9946ffc79d3',
    '49f91505efb03d309ff26bfdd45defb3536cf93bb5516f2ccdf48c494c311c8cf3cbd3a21c0fca8290e0101c2888139caaeb',
    '047391603b0450e2d553e8d44946c2f637e0684ac01f20e5ef41ca47aacff2443d49a9c1afe340dfe02a8e8118bf51d55fac',
    '1693cdbb96f9da9fd7ae5e563fe5ba52111b07c7ee831121169b85f9edb912ca570b70c0c6753cffb099d9ef41b6fac941ba',
    '95af67c3a298998290203f3d2ba6280e6e614e50b70efa10a0733a38a27e203bffdec8be27994f6c9f289f80bf0ef920d7d9',
    '8bf1ea6f63eb6e700fd729bfde29eb115d3a6503bf6b214d4481fe183fa7a2e7c2758feff497bc1156804f6c1f9511c08f42',
    '4d45a1d6a29394efd1f89bdd5649ea4644bb77549c23064225265aeff314dc6c4fd77350f5777e3fa1c9896ed003f55b36b3',
    '2fbe9c0f062bf934dd334c93241f24e96d6384cd06b6fe8826c3032238da1e629f170fc01590d24776fe9035fe63acf091cc',
    'bf8c6c9f285fa78357a0b9f37a1cc9e54ab1aa77a6d969b00dcaa8b16b69ae675a7cb0d17315306c74f4cfc5ba033dc7a698',
    '26e0e38914818c1a0a10020c33b0f851c301d801fe1eb8f390393716238f888ba861d1fb1aed0ded814abc4085e31003ddb6',
    'dbeb1850fcbb9f08b0a0333179fd70a05f312b46d97436c926039526b349921d1b6327d7b0f197f42938ee91a013f854d2e6',
    '8906a6b087ef8c93fbc918813f402d9f9e1ba3cc9fe9f4a5d8d09fea9691d6b1dfb9b252b79f5b48e6c362325f3bcad749c2',
    '9e079d09a523a00d2284663bddbd12d0ba06f4b7a9b274c0c223d76e0509e81a8b91edac962e990ff3657edf730d4e5a4346',
    '721827faa7ac355fd0e5d21f26f9c4ea6268743135e7603939844ea2e370c97adc82da1b2300f720007f48f13bc88027b97f',
    '5b5ac05636441219408e64620f9769fafb58e5618fb1d785cc5720ec5b809f6a764131e5678ed20d1d891b0895137081005e',
    '14a07244801c75a9b2e073606c357c31109afd093f55bb3dbe9f0bcbfceac605aca5b3766abe1e19c0593398cd2ea33e301a',
    '413e7b202f2670b93c0a07cbd82a6822408b03f872129c9f9f64ff451caa317af896d1c98343c4a69e4e46df8f2f3fdcb2ab',
    '7763e7332016a17cb5a09d5fc97c723c135b57c4da91dd1b64fb47deff4e608b232a484970fec4cb1159a6dc0c95bb61b7e8',
    '08449b3c7082ab64e77b307773ce18f8dbfa1d701271947cff6c63fa73a59a995574ae96c59a4e9eb0471ffd8b6504fc257c',
    'e8841285b0556aa3e05f4d9abf97fd19cbfedbd8bd4b1e3e72f25818df88daf42b762cf3f923b2357114c88a1953ad50a316',
    '4ae179445569edc2cefdd19f67e451f29c76f5b2b337d5ace829a2760ffcd11086cf7f2e766e05d4ca52eda3f15cf6dc67e2',
    '2c130abdc1c07d904b501d36495c3bbd2e516b4f256e3ce771fd9076b2d868b7d789a9681ca2e7a0633c41f5e9208a26965f',
    'a157b31bb55949f4689a6c1603540ab7f4c3ac10ce9093570a615319ec5202399883e6f3cfc8ac1ef9f7c9c54b5e3ef2f0e1',
    '787e17dbf900354aacb32d917d0234d6077ce7054820830a413b4fc2d1f2b9eab74316fa8dcf7bb61e5f4f489bf7c78c8106',
    '838401c98ade18d5d8a5118c5ef202e82ba3977c2d184200bcd712d720244004725682ff248df644ed4dabf6f1f9c49df740',
    'e6f62a1dfacf1c2a8c030892c8f83480ee7482faf85627709ec9a8ef52e53455459eac9643ad8b99d6b717a8bf1dd651609a',
    '6af6b94f0490dd8f2cdf4de92630e1891d0d536c6ab2afb4f0ad9d94dfd076f9af6034780ae0d01052c08423047bdc3daba1',
    '81f98d96eb966e20e7bd2e9178244b1d4098ed23205130daa5318cbee2e9d057865ff90c4494b17061a2d0a9030ae907a571',
    'ba42ab3daabf3d2aa2b0b83fa4c0d138085059114d74f0443aa799ae9eb3b64df9501f6ffcf92d6665f086e9645864e35ceb',
    '7cac9319cd8ecd70c2e8923e06276c9718080810b3ffdbf073d0316545f3f948f5346799189ad849472fc677aece95f9a25d',
    '3b76e7a0a63ce68b6c76e713f79cd695a76eb7321f1c05713dc4b28942918a0d997808d412a97affcffd6ba6e8be4214bfef',
    'dffc305cfe993b851b63bdb31c95c3929542a70b78d96daaf6e905657ed47eef1f51e47904a76872fd466291ac209bb13545',
    '708e47750f4e7f7e932d676fd5c8056cb90715b635ad9f6254fae7058b81e310f0cd936b8b0384885d8ad9a3b9fd314c949b',
    'cf9f92578584d50be7ca7c25ce1761fbeee8d965e26428032809628191423881aad89aa8ab752b21a6343728223305a718a9',
    'b463c7865837cbfe012cbffcc5303cfe14d8ae8c9ef315307dd1f360f6eef720fbc6995c747243ee4c44020e0124f825aad6',
    '45ed69b437a27ccfd61df015039cc1c14077c007cf69286482be27d6b9a7ab61a9533ed488e4856a35fb8dc964490fc7538d',
    '26ad4aa67b50702da36b38443678c95dd5277532133e89c377d8f9fd51e93b9621026405a4481bb341014bab2a2b4ee1cb06',
    'bd76be67fbf49f1428ed3c6f1601a291222dc9c7b492a52c0be3e7c08a2f3caa1762b1e24737c263e5c54b25430d711992df',
    'b7de027b7ef45530b8fd4b612765faa79f80f53bdf0cf60b679d6fa0281dc008381557ae37a3d6ce46fba04ec90c743a4b47',
    '8e2ac0faa9eec2891b4b2629215d5921075763baad2efa8dc38650b6c78b4d58cb86f9d4e42acfc72a3f70bfcea1720fb349',
    'e8e9ab8500540ff9fd51fe2713b80d11602b2b710a2083e5419e4c9e87ecfb576b2315993410297ccce6c9e3c6c0779e37f6',
    'b21112101bc6cfe80527203d7430b0ff7aa9cbd476695c8f39117eb22f7b020c9ef224d6eeafa4988be8f3bce763507ce68c',
    '50ac5cf02eee883359889aab7ada1b8aabcb3e7a11a6efb9dbf920f0c30890a3d8415f0423411973051bdeedc9b8b2127cad',
    'ea1fdb74f6c7d9668ef3c57bd151b896efdf0f399c2204b8a56c22404d04d4e5ff53f0739963f846f89a1959015a3fa9ecb3',
    'f33d052b51c498c211f85e0b67456c087b5ff7a3303ef12c50cb5710acf9452c7adf1e18a1e9782dcbf2bffa67603636217f',
    'ff8761f317fe8be3607a56e920729f42bd20e83cc640cbef401cd9d8a7d932bd4b9925140133ad4ca9203fa24ec379753ed2',
    '0342ffc0fde2881f6ffeb90b05076cfa004ed4a129eee96973ed7c0051e8b4f3ad9329357226d8e8c5cf871b3ff42e587ae1',
    'dfbb6e80bf76d79fc0daddf7c0f550348ec9f0ebbf1af6fffe6f807ed697b33fc20e32378e626e5a61d2754598fe8a95e0b0',
    'e14923f25a59a3d452a90801ce163375148ec6eb94c25ac460a5bc468eb48083bc7f8f4a18b763a816f111a5b9565fe25e1a',
    'd9f95c8b6860628291ddcc7638523c395fc6dffa0dac811347b85ecadafb3f048ffcf25be16d033d0a000010004944415491',
    '37fe37d8b84e90800b027cf5e77f0212744a59f64738675650a4951019dd2b0088671ff1ef1367e87c980e0bcd488008a0ca',
    '1c2f4c715677a29a2b2f6b8ea09391a0a2387e25a1db14bd5ba2fb1731ec56e8a1fca01189f303270cd104cb2039f625b0ef',
    '277e08ae9742acf3dc1bdf02e7eefc559cdb5e87647d131e41b67bfecdbf59b3f31fd34276f66b5ecde29344275b336c428b',
    '9505627a42dd3f20fae6ad7981343c44e01302d815a5cb42d12a3a5a177912ced69491962790966f25388d7800dc6a9ab080',
    '23514795d87881f2831acc3f1049bd472c654f9a45f6bfffdffd388052703d94192a720f7ee70fc3fabbfe1081bf81c0df00',
    '7d799dbfafbdf3dd70e6553f06f9e71f86eba220c0975ff3234e611ea49567d17b5563b15be7c8c880cd51023eb25fbcb0c4',
    'b07c683643e7deacb618974a8d27d3c5fbe53b3ecd2b7646f8b6292decd038f1031d941f3c7ede04736e50a7ed673078d2df',
    '86c7b290bccc1ffc1c9cfff5b7c3e4c31f053dcd41a3769d88b945854c461ae8f2d30fc267bfe74760f9ef3e130e7ce7b742',
    '76d391c71479b3af782ace5ca20e30c3f69257934c42e4c5c13318a69a6d1d2e2a398cf0bf8f02cd15da82174ca16e82c781',
    '5b9c562f2da17c0c3f0f43ae2ec972add2afdaa15927a5e6cee77b5f3f3b61105b575ff1cdb05d31932dc81f7a18cc6c5679',
    'c360974539edc62065539d933fbd17d6fee4a308ec82cdaa040752a3569d90cd8dbffdea3cf6c95384509633b56dbde703f0',
    'd93ffe3023c52a22c3087d08e98d47402f8de53dc108839d94304ea427216b4f6f3c8cc761fffdc8495342820fdc83e3a3d9',
    '2a50ec3423deec4dc18ed9569ac8450c98e08716c3d0dacb87f3a9baa1e31d01016213701cc6d3f2775a19516875a829f3eb',
    '53a06e304980f0142c3a7c925b1f07f3cada5df7c023ffe9cd6ceaf01c3cb95cadf7b9abb983a862835bfcb3d6ca924b9ec3',
    '77f6734a948e1f948308fc8281af4b774e0925719d34cd95279015e83e26d32b73134a1b7f781236ffef1f4b649198b9e2f9',
    'ab71871aa750b5d3c154130e497e111f7d74e407bf1bc64fff32e82bd9939f04d3bb3f2aa635d464be0f1aa98903420f6557',
    '09f0068157ae95ea222a8204fcd368d9354dc14eb59c9668df0cb444cbadbfcb8027c30f355d5fdee912902249c2ec1e0763',
    'ec59eded58fec83978e4f56f02b5b9056a3a03851c803c6e860003e2f3869a230d1abeef5adcbef5113408782d9c84bd6d0c',
    '7c17f091b047cf79deb4f1ef713eff52979096a8fa927840c010a7b089e36434f8b49cd5cd3538e02b8f38f11c00343843d4',
    '011e321f6ac6729d42d28670f6f56f869bef7c1d4eb1eded1c277dc3618e66e27fb1ccb7ce33689bba809b483a3445c52f93',
    '05b2b4eada998200471bf5a7b683d4687d3e2dd32ed107b017d1802c0174e10fbdefb9ae8080f4528b73cb065ff7bc32fdd4',
    '5f81dedc04d8d8028d6280bc5fc405126305983638be42e7a041f9d120abe08bf3133696014d5c401bfa3884d026e2301ec9',
    'f077c24e14e3e62810492c2f68432e26949ff8d94b3f5f0fc0c3ab9afd54557be3b6fbe7589bf7b394c28566f79f86f1339e',
    '0a9d85dce531d11112969ef2ebfe004f1ce8ac1b91086044455fc0a5b2ec0546e000de3a3c1d5da425d753e992816a8d5e73',
    '2a3876077bd0dbd86dda518ab3e74111f0372690200780d95466dd4c4024e7fb0668729eda6f709c91efb715bbe55936eb66',
    'ed78e84b2313298e4354946bddf3a57b58b36f1e815fba984147f93a62f9ca0581e0f3a96eb0e3685c8ca97b4cdd1c8768f1',
    'c8010c89216c4b494d7be891fe81624e66c3ec61fc3e08ba587dd6146705570bb2e7ac07fc5ee0b8bd1347d10e5c1368bf83',
    '479011e07550256dc25be02fd0077023f04a465ea54b1f94d0ab9d32df7b95b51b6c1a78232c771e069012a690f2f51652ff',
    'd614b4e800cafa19377f63855c107f6b70d91027d088eb0faece889df8a10c1e352f4b8df043421243948f6241b905225664',
    '3840c5feeb1daabe50fd69dc7e0f2ce4a99a6439239991566887f87d8586b874f3003cee8ec9857aab28e39813c02ac18cdf',
    '809c8084cb3974061d82acd962cbed7c4d74d6e7e5a1ec1ccbe410c6aecf9c14db530ffc6ce80232764658ac2d7247cd7d05',
    '65adde9ab1fc67e093864ecfc93cbb0ab35e26c86a2ffba021f374cc89acad824394cc518868e0dfc6eb2e10d5eb46baf61e',
    '12175edbf60c0022cee191c057e0db4bc8a3bc5b16eab377125cc280c34f42e7492fa049a0be42ba0a3d23b38561f99a85b6',
    '0e22edc1beed999108b7a4bf2dc3653325b60567a653754ba3fa857db3d8f801d858e6abeac0404b5c67a9e73ca355c225f4',
    'ae6d7dfc536c4e590f34aa033bbc75f26e942fc8017237d54a4a19782dbea6d84576aef16cdccaea7b1b591f0aaa19315bc5',
    'e0856bce64850482c2c8edf19d08ddf10aa66bac8fd5f3f76b1fd6d6b404624ee529d29a8aa3040e83f5d3f8d0753245b1be',
    'c9fffe23287056d0caf4783c4ee547fe9c89c547247946e38457f79c00f9611d4fa1f418f3bd9b3504a07980b62e3a627350',
    '50185a940f55840b0385d95bc95a747eea1330f9f87d3ca9618462088b352a59493ec38f9b02d5c2deb4aa022259366b1d90',
    '80e3f63de607a488b460cf0e95a334fe8548c903a32305cacb526b8272137417cf3122858fdbecddb02172a9bd8631d42792',
    'c6ad2b88c2bc4c256ea8bf2426d1470b0695dff2af4ec314bd944428069cc5c01c02c749e338a58588541665114704d5a113',
    '0816da8cb3a378e17228c078a2eee843005f286106d991a4030c42321635544dca87c80ef526990f6a0017f192da12edeb9c',
    '176770db4413a7ceb12d2e22831524825522131dbcaccb8547d1e081d7d2254e5fc92884d8385d013facec110d9e01a48502',
    '419e334e166363a21840afe72967aad173e27e75019c3a7093300c8204605d3d610ce8fe52c2bb08199ce6299c0d98a2c9ce',
    'd2e09f71c8a07d981c2180b1ecc4d2a5b36214d757111dd8060784409b43a15d34b34bb507facbb62280c0bfe9de31ec5de9',
    '2303e0e6a9419c2c1ccdc498aec52f009e0308a7f09e38e7417483cc362f9b3e82cd2233598be708191f99039522e465b2ac',
    '03a845eb2a1f8d2bb0179390832dd8a4f25cda8659369e7de3e73317b1944968b8b4cb2195431a1348de012dc86a1a83048f',
    'c4e548ee9465a5d3d00c0b7102bc8fd69f30c8b17f09f59fd6212857338f4fe9905e95a6d241006a0a6c5327c22f4358b0f4',
    '22804fbfe6133161dd8316e5435d2708ce181a64baaf2045070795741c1fee255aac1f406f2373f008c5dfd1209397cccb6c',
    '5eae252b76c449e4c2b26c2553e9ed4985441c0d9cb948242757b5701487488680c2ed2b038771697b54149a9ef20a2276d8',
    '3042c81477a282cbdbc603c6a69a44ef70744fe98e22eb79dc4a17ebe71445cdef4d94e1714a0929c859e54d4ba20b798133',
    '699d2c0f3a5007e5072490266d892b780dcdc1d59e65a01d08f02cb888538644f9e40788f4d3619bf29df48c39016138293c',
    '463017ff38ad58999ad60a2253b916c2fccc05911cf9c47b5a2d3afbf417704402b3f79ca84139f6aa2b4588285d0be533d0',
    '6829d83083431f7977abbef3c7bf1eddcf12ba8dd889ae53d72ecf41289a98034a3338f0e1df85dd968bcffe463e72ff7387',
    '0c21c6cf13118942d62dc8e4544e2a8915e4ac0b376e959511b3ff5807b1b13e5ab96029f6e632c0a3e8193c803d6ea6ca0d',
    '087012c02df2eb2b7e61245462c0bfcd46478fa11a3c7bf29aa9aad9eb2e241ccf64dab1571af4e1a0f3d51454e2b4efa920',
    '1d0da65bb7a7e5dd8c1c8400e4c36737eba0bf3e04ac66063203ee9567afb278c303df0c17e6a4ddefc1f97c2606c81dd00b',
    '191f4fd19e7d7bd395e43e3f19011f2ab6dfa47c077cf7bbee94b3dbb4ec6cb8692133500531103b1dda1ea84e0c35a20543',
    '6c0f8b38908471447965e2e207bb8a5d1ebb1536cc1eb744bc3825933c6eda07a29216cdcbc0d0133a422418776709a4f798',
    '92942c53f3232871d3f2025209c6b89242cf3ba2f1568e37010de721533ab214ad695b35aadbce6fcafc2ee00fe4db76212e',
    '731180b26d7adf5143e4b429bf85890ee8adeb3632c9945b30e243b84dcfa20d5aae15d6d811e552c06452068590eb896536',
    '021f70ead68eba29989084b46b9c01c2e7d32ac09297933999cf48925d59085b49e15cd6f3cdc879248e1f46062d71ff5ede',
    'd7b4f96e3bbffa0d0de0f317be6fb6824e20f4c56d1a3357235cb8870103c5f962bbac8118335b1cc27386f8374448a09c12',
    'd8f5eea5918b4af05da44c83d3dc69fb44426ceeb975808ef2c78c347d08607dcc22b17ab202d8470f2c3e08e82e0ccb29a4',
    '575408298562a9cfd532326a44c18e784662ada2c51fdd9cb59bf2fd8034393275a65cac89cd13e42abcbfe3c65e991f35ca',
    'f72e2ce6b011e5430c7cb95f805f2d20edd6546ffead5f699d3bf7cc1749fc80332389751ffad0bb60a192388e41140899cc',
    '3b20421cf8e0ff6addfab96f7ea50b8a23f53688d658c646fd578ecd933c2767cf4dbff3e6567d179ff3321609ace153fc3f',
    '54ec3e38b300b6a1fc3aa7f55f62a459b4ec88c7d529bf2d83ba64562fe547ba846d4cb52e52682e5da5a553e058762ffe6c',
    'b5c45c56f1523c401fbb27c58c4c470a24b1b282072a3bdcc7e93332a7b2f0354d2396dca86e90b97a64d691db4fb7c65a3e',
    'ec4ce6b73832a88587624708b088cc57b5ebd04df9a1731099050a60070da7f57e6c5f1b87401481bc701196ecf208b8e56b',
    '14bfd8792b0186824478b632ca1ac2dd17f64eedf6cbd9099108c03df5513ea212fd1a699eb0e9c77e0b761201f4c5fb57bf',
    'bb657e4dfcc255e00014453ae938af60a7321f1a945ff71f40ad537627f06753cd2197d30176a4b045491d0ce9c9bc90b45b',
    'de9312c7ae58b2e32974ad10a4938822ee8dcf0340329feb478e927683a1c47b33ba4f1732f75156d65283f2fbecfcb6cc6f',
    '73da45cbe2b3816a7732bf5f57a830d658dbcb32fb0a47ec10106d223ac4e20a1bab0d21038904bef7297cca3965b40f2445',
    '04f0ce9ca07fb0189225f1e44730b6b73b1c668617d3a49a5574b38f122710517ebf9dcf5f5a945fbfbe58d9b1157045b977',
    '559bf203a798531e78e5bf70834f4ad3cc4d8edcf2aeb7b4ee2385ad144fa091b0f42ff9957fdfbacf4b1f6e88120790ead6',
    '21587b07e79665ef05b96fc156c123c601dfc875d2bd9556fd72d82bbb4a55f90c949aebdb6fcbfc1ecaaf3c0eb068599c03',
    'f0df05ecfca6cc6f68b531e5c7f7cdc3022d491a08f8242f6d4fa08965450d784225610f5c4f5fdc0ba3ed29c493d8752f07',
    '852621bf814e686e02dcba7d0f2b71431322693f6bd8c751c28ca21b3f1dcb78bb3b991f73daa0112e58b641806a11a707a6',
    '6fd462767e53e6379f8f28d1dade5d7a88edaaa95b32cd08d0d7419e2c32ece19b3b089e9240fae5a37dbb8a772ed1b4ac70',
    '2f55a66e42c7eb44dae523a00c23d66724eb5b0719281e5cc4918c87532c9b94df68efa2e3bd0331b0231dc07760613b1fe6',
    '50be6e68adcab3af8e77cb820e56c28ca9a6609b05af73b5a58ba4d53d66a54c9986769aa87dad77133049a6b3b5218a9ee8',
    '00a4bbf86494e0e3fd6529bceab54afaec7c886864be9d0f501f571b1daf911f802697f29dcbfcde7cfb101aef01b8c5a600',
    '001000494441542951cd510459fe1370f168c464ea2ab4f083767451a9730f9b398aa182d8eeee2f3cb104cea7aed1536925',
    '94dbf0448d728aa867eb32176125fd6cffbb2162d7d5997e990fdb533e44e37b2d74001e0cd8859ddf21f3abce410d737b4b',
    'e9022369ed802e9c08f8ecb35fc2eb97fde85047129ed8d16ebe80ce977380e0db152fb5ee2837bce93fc0d52c81f3e9a658',
    '84eef15940e65b68c0e1eae900b53258d8ce57cdce29e8ccb71fb1431328a15d94047228499fc28e16a8d8b7f61fa558aef2',
    '7b6956af67205a94af024d5ef312537e4da732d06acf4e647e45441107e1a0d07c6e7b164700ad86bbb5f33b315857564475',
    '7b0fc04406bb681bc70dc8cf42cb1eb42096f7c1b3f64db37cc642e4bcaf953ac7112e3257105cc5e25f25e3a663995f1383',
    'aad7ce6fca7cf9095e558f0ba9f1b569a1dbf1f3c9eae7620870906ba19daf5616b3f3db941f5a692beddf3f07d0e864a3b0',
    'b9c62b7a5c4c208901e383382042009f611327784288524751b56ff68b057a57e2feaa2e2b697b3bbf25f355bd3e1740eb5f',
    '482870a9b7393bf703ecc2ce8fcfb764bec75cd5afbd7af390630d4bcb8a985fe3e7720c8278d2442b0fc91661db1e394ab3',
    'f37590ab592222703febc4b11b995ff543aae9e47ce4e0bfd83abbadbae8636a82ec82ba0e101a0315c5f9ebbeeda1d30dcc',
    '8f1e881fef2836f809fc127076cd928b362f1929482c70674cb506703e065494bf53c5e94a8ab271ff4303c06bfba13d8df1',
    '8496ce05357854cf012b981c09e18177737f7b76e60768291cdb537e1d836dbfcc52fde08a398d661fbc5b40ead7d7f1f229',
    '5e9964423a57d896a255787b5b7256e5333ff893ce014593403cfb68a22961af3e28c982aaddbe040317917cebeb7fa6e3b5',
    '0dd6a4a2f634d8b97c69cb7c5b1fbf40f9b17880c5caf60840ab4473088d5accceafb3b5bacc823a27884641f5caecc04aa2',
    'ce49bd46a26a23e4aa1c4aaaa73ea8b5775ee1b58be284a269618aee652bc42f5a51b2e2c9471865e4aaa698c21e77758df3',
    'f976ecd0ce6fc8fc4eb82c58761c0f50c3d088d21695f9017325c1b3af799e0caec62c629300d0da63a7d99eb9f53590b0e7',
    'fd7a36e3e5eb8a17b21212e4ce09e4f318e82a18c425741a3034fb56e46b688c4f2cf3addd9dcc6f70d6b673ab3f51c7ae23',
    '82a047dbafb3a96e2b21e6047127fb80a09aba422745d4ad8b5e7731c4ed874abbeee10494572821e04fa6a0298f0122405a',
    '564bd8a92a156212338e367699157bdcd0106bfb108d9f81ba8c9f6fe777710c88ae2f5ae623c0e3a1c6fee3634c69dd5a6b',
    '1b336bda7e4b66cd51023cb0fc73d1d4a9abd6ba7979f0c09fcf01aa8aaa43ef5d92602a9580104e1de397ab790ad46eeb39',
    '9e1ba0a961745699dea4989138b3d0d86fc0b6295fb575a62eca87687c775216761a57b2baaded575ca90bb3fd731167685a',
    '038de75aa536081d6cbb868cb187afaf3e80e6e3bdc346d140ec852c38d1142fe926333497547372e4f3b4be8f573c570920',
    'da658eb60f0ab6b7069a1cd03d19ae47627091b2433f00d4067b6732bf49f93a5cb7918237effd7d1403d01e9cb98310cb58',
    '00983785eaad0e171b68aae453615109f5c3b8507553257fd0bdca6507e5fbf6c4b3943b90f9006d45d12d0dd9beec8c0374',
    '606618ec85ecfc6e20a91a05b48b80da5753710c88da130f782c1ebaea6b214dbf18e0c1b650d56f64f5af89cefbb90a713d',
    '50adc6ced741aec8ceaf0622eabf70c01dea000b2380eaa1fc6dedfc4846d5ae877aaa77f4c503f850695e312bd5c69ca6ce',
    '71dcd106ced2539fb5912e01bd13475c79a46b343d9ff57e5a078279c827fd8cad8196ccb7b0a0cc6f3c178dc7a2a58100b7',
    '47dfbdfba85a5fd7c4dc5dc9fcaee7c003057a8bb57564aade67ebe2a906ac39f50907a93286cc41805aff0162eba58b123d',
    'd274f7a3f2505eb9cc87ca8af1cff9c7175cd6b883d514708532bf47e659cfbe9caced7eafd3b89de925406e50bc1f0d37f6',
    '9175d0559d3102248f7cf342c8ac2053b4a4bbd64f797dfc731efb0708b394fe368f54b04b99df1c87dadbb59ecb10768600',
    'b10c6e52f66e28df63bc750b246dcff4addb2ec59b5eb692f9f14007a043d8638762f7fbeab3fe53b83905dba7b58bc91764',
    'beef87b1500fc290974b3c627fe0aa4c54995290bec15100762cf321d21de80b2a9853abe601fe70b8361701c631f6b42818',
    '60513bbff69cb7d783c9669dc9c48a540fc02810d4d800e47630872bfe7cd8dca92f4d5de912598168edb6ac3287378b2a6d',
    '053469afcb2ce58103fc3ba67c1bb291761441bcaabdd1f8293752dbd9f9bd945f21e30c162cdb72802dfc644aa4f34e64be',
    '52e2a357218770d8d43196a55e684a02e7ce2241209c8849267c427b6aa9d320503665ded0bdf5156177ae6a97aeeec899b0',
    '7b9707a815ecf7ef0bfd77d44c5c87f310e7ddb9ff94d40751de84204638c1950a3b8a86f18bb2a7559c3560496dfcf9e76e',
    'e6024e6055f7ceb931a6b8b932dfe7b8f139753d8a2511e543c5ae387e4fc2bd6cde13be44b180b27b565891130d82afd7db',
    'e01c2f9019287b8040f511e05db20660b7b1ea193325d9c6956c2fcfc5d64db64a985be6189cf625e9463e7aa72dfd6e60b1',
    'c996c8b8453a018f932390b039666858840410e9065e2c2c585a8ea033407a7fd2aa01fddbd310071fb19b18136b3b80fa4d',
    '233d5bf2946f2adf3dc875cada45899329aaf7b35ff90d6e9d1fdd4f0e153c9fd1166ab9641e8d73e70044dab1d4eb932d90',
    'e70edbf0b9e7be8cddb2bc764fd2ae6582709c99145c9a194a87fad0577f0b94a9702c4a352f9e3d164dfeddfe7dc6b680a1',
    '24d5bd0b609dc1c35ffbedbc52c907a9a4941e8f57360912d3730a6ae319b6d0f3fdf4622fec12d6f67f3475051cb9410cc0',
    'd5f5143b9ed98510203c04eb944709468882444758f56cae9d1fe7e9636027ae6169b533a84fcf1a3a25f530dba4c44f3945',
    'f60a37500e9713a628e77e55910fde5513cd093852766bb8283824773f69a3a39258bcbc5b7be0b39e2083697284b9889782',
    '52d521c7c107124931af433ec32e13d382cf974cba82562e351c21558223c86b05954b05e7f323721bbc39e8339fa475ce0a',
    '3ea25db28f2990bd86255727041caa7b0e458fa04cff083b6d37b74914b11357b08506e507ccf594efd3bef0cea05ef62782',
    '149add9fc6b8249236046f88e256baacde34d0463b04d0a2cc259c27cfc5e3ab3eca078f5c6edd7d89404b6400891d5b87a3',
    'cca213efce0559de856d242e9451de3eac2b91f03262ca5aac04df3e2beb012ae417596e6de89f26881312e073a52e428a3a',
    '5aaec6c807103826372c71194abccc77482d8a622989ab6929399d3200b1e9d9351b089c03cd952545dcbcdc1d028c91fa83',
    '54a6bd2301e668fb7ec16352e5fd4b65f348510283e416aab29e128c4b9ac81a39738fd2d5c508e1586b1ce5dba27c6998df',
    'a780eb07979f90375b24eec2eb05ac5b8c659c272e24a446133361eead5cfe3ee9a7433887947ed7d0dad4b4802110051d09',
    '400464ce5e6379af644403f73e2b329d8f3e8e40f3a6149c1f5127914e639dcea38dac8b606c06d13405d6b641f9c20b9465',
    '0e400a7c2b4dd6786c7b11e00e18db33d16fca10ea16387122bda9e73f3599e57f2ba8368ca6f5f628c7b3a7de0ee9339eea',
    '10c09b39b49c1f3b307bff87c1fef5679c964d6be4297fb0b59200b4eee1736c5af2fa83508a358d5db4fd79771f670fa366',
    'e726e401f0fb0ab8c4cdc6cb1f66f7f43697a4d1e51b50b15f41deef65b6a7bdbaec76bf9557c4485c91e29b0b6774a07155',
    '84e56429ea1c1a92db6e05fdcca787710a3a0671a48fdd0bf6bebf76e28b61ee73109b16e557569976b3580ba409eae50097',
    'c1279cf55050b36eca1799ef212c79f6684dddf07bbe0d865ff3ecee171cdc0f5b6ff875f79d063701c7eebd58b015f4ddb2',
    '3180baf521e685ae3c5f6ea1a6f2a721ec0c42ca9cb45b7b5b3e56b0987d83db89c3a77487a89ef84b306b3cd279f153bf1e',
    'c40288622a2b811878f49752e321f0695b5dfdc2af81ec9bfe7ed72881fec03d30fbe93bdd3e0c9c12cf86b4b361897a6c0d',
    '39b80411b0014e00f4e50beef4039c0752029d25401ea581e2e46e973b3d7c815f4295a8193900e7dc49e6246d20d14059bc',
    '6811256f8fea77c694183ba98fd1cae712d651ee5fd22d9268474df9cdd7794da0d4037eead54008426b00bfd22944e40084',
    'e7acb7cd7cbdde9fa1fd3e7ecaa58709eda8c641fb4da66487742de2510b87a4d5c49c8f70ce8eaa3e7d0daf3e4e9cae15b6',
    'ad51151c3c5c84482e0f116e233de30eef49527b8ebe0c8731fbe7ef69f4836bbb0586f6ac007f092b21549abac158736f8b',
    '281f20b061f00a20a547512e49c33c8704a7461f0f9d4226f5b02348fbec892a6a26d453ac455f2a025595452af29a3b6525',
    '74cb447e090b21757ce0601eea9e82137742f905a6518857bc5156d59e9833464412e5400ace1d9f8c92b291d2deca73d2d1',
    '71fe2344ac94908bfd16343e65784f984b09aa09a3f31ac18cf8dfb2e635547028192e66069ec67fcb921780d887d301b03a',
    '3b982a5545dfd6d971259b7951a6e4cce95d738f25b9f94650c8012cbb03b053146f979495fbb64bdb6fca7c55b783dd73f2',
    'db78ad5d72f00477ae0948a2a2303208940e8eb2a53f4a52cebb258722e1a37108480781b10872056054da3d9da73a09f989',
    '03522a5a1201371ee91d27ae34952ceaba41f1b5fe57ce2c6bf51a819f5cf9044332e3f7c259b721d4c1a86abc35f56da613',
    'a7a2eb642c2d6d1a3b4ba676884357283dedf6ed476e5d3f084a56e7ce4180ecc94f440e3076993cb464d8903d83bcdf3f00',
    '39b4092a590751c6785fa9a77cef11949dc25c1a17103f8200cf54e3cbc547f77a76eef71b483cfbd7d1a611aa1a6c1fdd1c',
    '517efcdbb7db3bc71c712492cf78c81c20bde34b7bc7c98a69aa2b172104991f283ff628a232abec96216561833840c28ac3',
    '59ec7a572ee878e348b88d51e028de985a5a44c41c00c5c0d4e5ae3fa7ba76c98a29c93a85c377bcbcbcd6db31da2e7def4f',
    'fe105cfed9375432b1ac76c6f01e2fd3606fdee434f2fe70dd8f86ac1974f6b8db9943fb89213ffbe7278b7c51a2bb487a17',
    '9f0e8677eea63e2749d88fc0ef7c1223a78a14b05a7b2b991cf20830c24808b93ab00f96ffe9773027ec4580b58d30de6119',
    '9cb7126c533176f030c8018633bcaa2b8feee1949c83b37e0478b97810c87746db2753939615f9b24a5604f1f5e79cae5ff1',
    'bb80f1d68b4e31c184028b4f7f16e69501728143fffd97a03cf310d8f58d8a822192ad7da5eb06e9aef9fc17207fff9f40f9',
    'd18f3b4f1a4f341572f45bd3f91800013e51273bb0124e59eb76f74cdcde815ffe64183ce7ef80e6bd84617eebd4368d7610',
    '04b5ba8cf5dd00db95f2339f13b128aee69adfa14ef9412107736e8a4e10ba7b8c0a20e80b8815b46a097d00ab344a775847',
    'f23d66e00d90d90b70c1aea3e4a099407a355673d6c4940f1ee3aac6b816dbb09e7fe35dff07f6fe93ef982b0ae85af2f8f9',
    '5bcceeb8204b1d3cffb92e9dccf90b90dffd1198bee9edb2aad839a1d894f2c8e6f515caee21d439fcbe6f87146d737d60ff',
    '8e66d7ae6ac171dc7acf5d080d1bac93ca8d6eeb9cb10e97b364059047681dd681f680868c94c0f6e4580b01284f306d1431',
    '248b19498ab91d00001000494441546587559b76a4867666d3b3893575ca07cf7e4d7077f2dc9a0c30f9f0677ff9000c9ef0',
    'b7e03129a45b1c3e08c397bc00862f7a3ee41ffe53d8faf95f723b7696d1942cb3791c8a7d7b60f4eaef8594f6f27dac801e',
    '95e253f7bbdd520a5993e853d48178000512ad3901539e6587017ac256f4ba65caef9918adf9014e02ed1e3eb037819b4c32',
    'ca29102402cab23c0d219f926a283ca2950ae5f3ee9bb223d8a3bff0cb1577782c0b5279f695c761e59d6f82e479cf014be9',
    'e457c650d211f591f425cf8795b7de09e9f1275f17c02780affde7ffeac651a6c2b52c4783bac91759210c0fb41acbd35bb3',
    '1c61877a7b227ac0e09c85c18a652047a5860027c0c504903b987c72ab6add5aceba8422406784430f0699dfd03ebd1ec613',
    '387e77ee590ee5e93370f157de06d74b21056fe9d5af84ec455f0306016f579620fb472f83d12bbffdfa00bc94cb6f7c0bd8',
    'b3e779f93b27c93265351b49c54290f981f21d5c1e9c5a55f04604a404d254f0453f154cd0a570b0d786f7b44400cd078038',
    '837072021100bdce2a3503959852959fc6971e6dc50180c8242bb36bbc3760c1b63d29516bbff3fb506e4ee0c00f7fafd3b0',
    'af8332faee6fe32d61f4ca328a88af85eba5d054f2a55f7c13141ff933c8666e599a160bc66f94e538afe9f3877c7a98a434',
    'ff6d36901a9713c5f0642f606322880a2340a4c229e70b388dc6e01e7b91d83ffa02209d22224cf01d838fe14bbe3a00df3f',
    '2ca619ffe4f5f3b4ad9acbec99d2c43cdebbf9072761fde4dd70f8c77f0046c866f568048f7559fa872f85eba5182490e93d',
    '7f0697def49bbc1a3991758829a5c72d0b0e7350a66e05d429dfc103effb1810fbcfe9b6118a0052062fd98613c8eff8dce2',
    '00f6389cc20bc72c25dab1683e2c25fbcd2555a038a07949f85497dd191fc1cfb59357b740ed7a3a95dcba2e52e6dcbfbdd3',
    '65d3dcbf179671a650a3e205e2346a79fe22a74f67a91e90f638f588be648fbf09c64f7e12e8d515b822c0a01dbef589fb20',
    '3ff379f78e4e7da652c8fadbd7b82eda7c71ee5198a072caeb0d29f915029da2907855b26c3fa7c4a1e5c4ef9c7808f7fb63',
    '401cc028b3a22f502a744402a4fc34699980545a22e024902e404ae0c0da07b4bd7c73624709b281726406467fb0482dcd30',
    '0c9ccc6f780665874f2553ad6e5364e7b0f0bb8a97d8410ef9da9ac2c6bbff5ff0c0d5368b883c6df5d1844ae1694c067867',
    '8b56127b804adfa368cba7e8663df803df05835be7e449e928b3d39f854751092b1ebde08238fc92f0c616b101a68d06072b',
    '09a2fb6c754689c383c6252d5dcc216fa94b812cf8e1738528d4c62d3b0b8b58a0ea7f1c0f81176689d11f8512e7c0d365b3',
    'a6488f43f9af4901442e70b2ed728e750a05e1735c9f8141ba814378e3ad83749a58fc8327f2d56191e56fd75a3da31d8be6',
    'e3022a4f19c83e7ee449e32cde0890d26f10e5dda24a559e44ada1abde16364494e59887384164f60d247133afd7972de40e',
    'beea15307ed67158a46cbef76eb8f0b677486610d904b2749e45b03dbb9947941efb476a73067e02ca774010c0059e949ce3',
    '58e58615692d3b94f89d56434c6093e342c50910f13f82aeab7f006b6a0acbe8c3db2c678812051c388bf63876e4d46dd8d8',
    '77b01dd92b0220e8010fd97db007bd8a97edd264bf99a6c64cd4ba19c2f0f7f065cfa8cd8609902c3498a131e222a62dda5c',
    '60246f088d9cc1f0b4aeae66d6847d478eadda97b63888ac0f411ec74940f6ff4b7987504a314f7e890bbffc5650a8f18f50',
    '2ccc2b930f9e828b6ff96d489143517a9844b47065cab06fb1c3365b73c356cd8a3862d5ccdae5b0c0c456e3e4c3e1120904',
    'f1d1cfbc57700cf486cc871ab1c0ef4d8bd20c693bd259692e2613bb6f3830f0102a800767318c1ba3585df15c40df0fc792',
    '65d89b0ce1523ab9f940b62f5bcff2e970382bf1ebc07e08385eb44ea14dcc8ce7ad8df7a5d38924daac015c5267f6a1d766',
    'e76c6d56ad1d8decd96c836328081b40f23c3aba75cbd190379f34cb63b8e9d7fea38b59ec280681fe8557fd1824784c2653',
    '96c5941544495430cf2e965574ae568d59bfc66f905dc6e3f13112c9a32456c5471e598978f21c26641333dbca7c0ffc8b48',
    '565f6566c5a551ba8cd8fb28b2af410ec52368561c29e1fe0976e204bef5b581faa9f44522d863b0d7a018d0250ccc4a3231',
    '76822c0005d3b044d792d1bf81bdff5e8f81be31f11122e4f001937e105d0490ae7e2b17b1e3f670831a6e86700388ea858a',
    'ebea1aa529e102ca4d2d932bd8a43249e5ae4d3f7e1f8cc8d3d751b6eeba87d3c168047e4ac9a1a6949b3897840f36ece8d1',
    '9557d023a16e51be8a9b5d5d87fa6d8cfa36e280b643e6f750be1cff87cdf38d51895d1d6383d746a8702d19d87bd1c2de47',
    '10f0b7d5ec7f08ef6d177eeb29fc770bbaff519bb0e6c181594b321ccbacb48929109c6fc1dba62aee7cac1d7b0ae6da04c3',
    '4b374fe8932728f16c71560d1faacd7bf3942e749a9421395fbb4e1b3871dc7d19b6a0f7cf85906fd95c82d3cc2310c9a44a',
    'b6b640e3877ceb7d65eb8fde077a73cb017fcb9b62f2bea2902ddc4b66d3ba70492bb9fd923c22f1f90a8d09e77529b23dea',
    'af9620d8447cfc6e37750955938934c7096c35be415e441c12026798e2e36f191a740065e312a6d898c11441878adfd97da6',
    '09db5e048858039a83c096400ecb28fdd6cd523a2b475b7969b04738c06813a9b73530b002be1c9b26632daa37de0adeface',
    'c76be60479c2e054bf6bd7a3e7dc96f46edd9f0716218c1640eac90ca6effd20988d0958b4bb8d7ce8bbddd884fc937f8540',
    '9f311748c495ed978f698e5e2ec31ac1ca15d76c8f5cb710168fd8a81fe0db6bad84c64bbdf17336d679e6c8fc800cf0b6b4',
    '9c7d1e27e24af4f99430239021f52faf21227cc6c2a95531ff6a30f630af97d81a3885d6c041389f8c614f3240d57deb7138',
    '5f9641b69c438646c1417410be0f3bb7da64fb5d1e2a805896776bfbdbca7ca5e65a09717c82d36424a083ac10b240d01a28',
    '0609c7e195a9ccf9932c274021c033e236ec7c293807908f23501190fb647e3b3ebfef7ccf733dfdeb93f9d1f5f3d8c5e721',
    'd53f0a7a3ce33c76e55a01b92ee0f2ac84836b6597f6ef4bdfe250be999c424761c9d4b8c0d4149b3caf3ab980aff8e70b51',
    '7e741ea0d9298f76d51c4358875f033ec0bc9549aac11e41fc9b3ecb38b362022e8984cd297f88dd93b247c76ccb513e6703',
    '63addf0af0abc52bf17bd59c7ed6eef334e7db0b6da486302ed1f841f7f8d5919f0285d58f6d99ad8b9302653f7d66b6a2fe',
    '2594fdab81fa5becbf13011a18624fe1dc00e9028760a52c1f5c2a4d3a2dcb6c5418d4054c69df8b6ceeb535990f3d32ab71',
    'b410a05aeb6c5b9c5808840e739e8b5bcdd7c561237636b37174a926880019224286fac0608280dfc0e3964b069908f07d22',
    'ea30f1e561d7789fb742bc30ae7186d07ea87184fef1b135248e177876c87c6f47fe74668bf7da4dd44046488ed3cb280250',
    'f6af201290ec27dfffc92a1780ea4082960890be06589e4424390cb7eb3be0887e181e655190de9ca47aa0523d9b6497f3c1',
    '60384a5f846dfa59a020a286760c8ddf1570eb4d68d9f97eb0001a48d17caefebbf63ee57d0cce416569958e4eaaefe080c8',
    'f2cecaea2403610551cdbddd6ad7a2ed69f7a77e63cce13aeaed7ace52aca7fa89bc98fdee70369ca1d68fce8e0da4ff03c8',
    'fa2fa1e30759ff1ab17ea27e67fa491d2d04e8340303c1819b22063882953c82f30b7b517a5f2a553650ebd344a583a1da03',
    '53984df5bbd0dafaeb244b7e0d07ed867af46e53e6c1d597f92d8e5151ae8f2d64bb9a530c14ce01c50b49ab9544f4021745',
    'eced7ba9275acd5c6f1f7d69dbf9f568e1aefe5f99ccc7130fe3b9ef4e6cf929047e0ec3a4582b1e2d57cb7dc8fecf96b017',
    '39c023b71838428f5453bf6a5111d028223b4e06517018f696c5e949391e94453143313018e765ba95ab52df5be4eaa5d8c8',
    'b7a3f76a5a97f93150a55a7515657e7ca2f9bea07d4360a36c92952ed53c9b98629ab9e567b1bfdf86f7f689a77932dfd664',
    '7ea3bd5d32dfc23c994fa1fe6f4717fa4b1335fde4640ba99e28df6c1508fc022686802facff0161fdfdb21f422be6945814',
    'b8cf7144984bfa21f41066b09ea447c749920f92098a8324df4a97d065342ba669b23cb8053bff2fb1d52f7408dca0fc5ae7',
    'da94d5c73116a6fced28d16ff3dac731023f9e532ff451e8ee9eebf5f0a13a8a87ff8938fa8b6cea595590c247327f99d8fe',
    '6cb564e0af7cae648f1f397d58eb27e0bfb697f52f84004d2438891ce3041c578404c85ef459b894a4b72112cc26892e0e26',
    '5bc3cd143d670921c2b49ca66a697c4829f31cec092d10fc3aac691ccbfc7a4b2299af6087325645d5743f571dfaebad51b8',
    'bfb6e8735757e64fd063f80778fd031af45dd37cf31c3b79d0cedf4447cf92499cc23746d366b21f817ec6513e037f7bb90f',
    'f51e6e5f6ce0003c5dac3d129c4124c8604367c7080936934d34b257cba1d62354101011a688086a65865313999e199de095',
    'e75a5b3e4debe40e44f12f45617bd35595f9f3281ffa286d514e74edec7cd439be8010fb94b6ea13287e3e8e83f73e9ad39f',
    'a2dfcd22d047e4e0210f1f3a79d6a6170cb37cd2f627880064eeb581cf60db0ef80b23401309e8484ea2bd8804c7e0163cb7',
    'a6cfc128496edbd2ba98e1679028440435cee9377a5ef66a650b3ddd53f09258f4d4a1fa972994672b686f3f11e7f00fe109',
    'ec85dd8f6f58c2cf7e8a9cc7c15bc5c119c6945891244e765bd4e53915895bd681f753bc191e953bef749c94eed52edf04ed',
    '394fe7c6dd94af26a4062a8a9f56ce1380e70bebd662d31600e4cfa6090b5aac535aabc895c7e795cb0e542d1e16f50acf91',
    'cb7c0d9f5f43ebe282a5f5360a2e627b2e1460cf0f4ab86f9a98758ae11b16e43f4e0d20e021cf9c8f7c8080cfd0b54bee5d',
    'f2f0918b97ec7c32f55611f867c6b6c1f617067e349a3b4202ff1c7e4ea87be1113411678a44c2c3c80d9227ac6ad4071c22',
    '9463ed1061a627a6c0ef855eb2fbd5d6304784c036225f5376a046c6a82d4bdf2d411ba6f81da79d61c6211efee5597f5b65',
    '3f044a8e39b3b6765f7dcdcd82e9335b2b6806e110f2efcdda976b254ab137e4d55578c47353faa272cb71fb330adccced16',
    'ade44d09c8899d105ea703b34400cf72fccc90d24726007eb86502d5939bf7085a6841e15b8cedc765470840a5890427f1b3',
    '8a22e1384cd469d8d447e1264588a06f3fa0503740449812c52b4206b04b484733ad96286507017c443955f038e4df13fc8c',
    '9136b790a87cc42045238ee23c17d1d72d6b6aed6f46194e1bd7e98e1a42f4acc89a367e0fb7c9b6398a92326e35afc9126d',
    '642d309e6acb47cd4cca2df6a7d5bb7acbc224b5eb787e05a97d2dd9b4ab04744aec44ac7e6dc54dec10e0696e9f3c7ce4e4',
    '6196bf7be0cbfd3b2f0d2490e309e274f899e067a6483f48f0a89f92ab64ba8adca040a64a9fb2fad815c54861648315043c',
    '234778110170b9dd682bf72c416fd93415f0fb6f9b5341b36c83045c9baa6757db90a35ba2ed7ef362cd24752b76f4c4c5ed',
    '73162fc9e495ac5bb894b9ef44edd9790b83810d144f8027f76e45f554f5ae802fcfecaed8fab3354438858840c157f7a38e',
    '9042a152e40a840c37d1c9c54e568f000001a649444154fca03a5bccd4e132578f0a52ecc7d3171109f6e1f19220c35efc5c',
    '362badf635335dacd972b13e74dd7793ffd2de536735a903b36f992ba760eb2997e548091ae848db37eee5746d172962c95e',
    'c0dffbd3ccc5edd3fa7da2725ac2458b38a810b5a722e3a9d4289eca6bc3bb77037c79eeca4a3f2250a990c17386d3881047',
    'e128906ef490470a781c3c9c4f152d9524e4a033b494f91c2289aff8507f138010a9efda019857e65f0df5f73ddd937baf55',
    '427286b3a8924a0abfcc9ffb3c308553dcfe69700b3869050f3973a804a053a9533c95dd023e7afeea941e4488be9fe0a347',
    '887b1121ee00e21233754c6e74c841b7f25f38330d3127700becbe3c349bedaa9f370d065734b8a1f8d42ca7e5771a2dd020',
    'b64ec52fda60f64e5f62a053796dad2d570af8a89eab5f6cbbde0e8478397eced6eeabb84577b997b948bddc0157506e876b',
    '533a56e0d40a53755c0e47bfef88be5f1ba037eabcb6c576bfa3efbd8df32f87dd95b3d7a85f87af1200ee68d4f35affa555',
    'ffb5007aa3fe2f7eb18bbff73169df35288b3a65ae29b07bde797d16fb3707f85c1e0be02e52fe3f000000ffffff46d91b00',
    '000006494441540300a917350d43e8361f0000000049454e44ae426082',
})
-- logo:end

local LOGO_NAME = 'MAson'
local LOGO_FILE = 'mason.png'

local function findByName(pool, name)
    for _, child in ipairs(children(pool)) do
        if cleanName(prop(child, 'name')) == name then return child end
    end
    return nil
end

local function logoBytes()
    return (LOGO_PNG_HEX:gsub('%x%x', function(byte)
        return string.char(tonumber(byte, 16))
    end))
end

local function pathTypes()
    local list = {}
    local ok, types = pcall(function() return Enums.PathType end)
    if not ok or type(types) ~= 'table' then return list end
    for name, value in pairs(types) do
        local okPath, path = pcall(GetPath, value)
        if okPath and path then list[#list + 1] = { name = name, path = path } end
    end
    return list
end

-- Writes the PNG where grandMA3 can load it from and returns that folder.
local function writeLogoFile()
    local candidates = {}
    for _, wanted in ipairs({ 'user.*image', 'image', 'temp' }) do
        for _, entry in ipairs(pathTypes()) do
            if entry.name:lower():find(wanted) then candidates[#candidates + 1] = entry.path end
        end
    end
    for _, folder in ipairs(candidates) do
        local file = io.open(folder .. GetPathSeparator() .. LOGO_FILE, 'wb')
        if file then
            file:write(logoBytes())
            file:close()
            return folder
        end
    end
    error('no folder to write ' .. LOGO_FILE .. ' to')
end

local function imageLoaded(image)
    local size = displayProp(image, 'FileSize')
    return size ~= nil and size ~= '' and not size:match('^0%D*$')
end

local function logoImage()
    local images = ShowData().MediaPools.Images
    local image = findByName(images, LOGO_NAME)
    if image and imageLoaded(image) then return image end
    if not image then
        image = images:Acquire()
        image.Name = LOGO_NAME
    end
    local folder = writeLogoFile()
    pcall(function() image.FilePath = folder end)
    pcall(function() image.FileName = LOGO_FILE end)
    if not imageLoaded(image) then
        pcall(Cmd, string.format('Import Image "Images".%d /File "%s" /Path "%s" /NoConfirm',
            poolNo(image), LOGO_FILE, folder))
    end
    assert(imageLoaded(image), 'grandMA3 did not load ' .. LOGO_FILE .. ' from ' .. folder)
    return image
end

-- Puts the logo on the plugin's pool item: an Image and an Appearance named
-- MAson, made the first time the plugin starts in a show.
local function installLogo()
    local plugin = componentHandle and componentHandle:Parent()
    if not plugin then return end
    local appearances = ShowData().Appearances
    local appearance = findByName(appearances, LOGO_NAME)
    if not appearance then
        local image = logoImage()
        appearance = appearances:Acquire()
        appearance.Name = LOGO_NAME
        appearance.Appearance = image
    end
    if prop(plugin, 'appearance') ~= appearance then plugin.Appearance = appearance end
end


-- Running ------------------------------------------------------------------

local function logError(message)
    ErrPrintf(pluginName .. ': ' .. message)
    ErrPrintf(pluginName .. ': if this keeps happening, see ' .. SUPPORT)
end

local function serve(port)
    local okSocket, socket = pcall(require, 'socket')
    if not okSocket then
        logError('LuaSocket is not available (' .. tostring(socket) .. ')')
        return
    end
    local server, bindError = socket.bind('*', port)
    if not server then
        logError('could not listen on port ' .. port .. ' (' .. tostring(bindError) .. ')')
        return
    end
    server:settimeout(0)

    local okLogo, logoError = pcall(installLogo)
    if not okLogo then logError('could not set the logo (' .. tostring(logoError) .. ')') end

    state.running = true
    state.stop = false
    state.port = port
    state.server = server
    state.beat = 0
    state.recent = nil
    Printf(pluginName .. ' ' .. PLUGIN_VERSION .. ': listening on port ' .. port)

    while not state.stop do
        state.beat = (state.beat or 0) + 1
        local client = server:accept()
        if client then
            local ok, err = pcall(handle, client)
            if not ok then logError(tostring(err)) end
            client:close()
        else
            coroutine.yield(IDLE_SECONDS)
        end
    end

    server:close()
    state.running = false
    state.stop = false
    state.port = nil
    state.server = nil
    Printf(pluginName .. ': stopped')
end

-- A server that says it is running but doesn't go round its loop has gone
-- with the plugin that ran it (its pool item deleted or imported again
-- while it ran): its socket is closed, so the port is free for this one.
local function clearStale()
    if not state.running then return end
    local beat = state.beat
    for _ = 1, 5 do
        coroutine.yield(0.1)
        if state.beat ~= beat or not state.running then return end
    end
    if state.server then pcall(function() state.server:close() end) end
    state.running = false
    state.stop = false
    state.server = nil
    state.port = nil
end

local function Main(_, args)
    clearStale()
    local allowedNow, port = readSettings()
    state.allowed = allowedNow
    state.logRequests = readLogging()
    local wanted = trim(args or '')
    if wanted == 'stop' then
        if state.running then state.stop = true end
        return
    end
    if wanted == 'start' then
        if state.running then return end
        return serve(port)
    end
    if tonumber(wanted) then
        stopAndWait()
        saveSettings(allowedNow, tonumber(wanted))
        return serve(tonumber(wanted))
    end
    local action, failure = customWindow()
    if action == nil then
        if failure then logError('could not show its window (' .. failure .. '), so it shows the plain one') end
        action = settingsWindow()
    elseif action == 'cancel' then
        action = nil
    end
    if action == 'stop' then
        state.stop = true
    elseif action == 'restart' then
        stopAndWait()
        local _, newPort = readSettings()
        return serve(newPort)
    elseif action == 'start' and not state.running then
        local _, newPort = readSettings()
        return serve(newPort)
    end
end

-- For the tests, which run this file outside grandMA3.
if MAsonTest then
    MAsonTest.answer = answer
    MAsonTest.logRequest = logRequest
    MAsonTest.decode = decode
    MAsonTest.encode = encode
    MAsonTest.state = state
    MAsonTest.modePixels = modePixels
end

return Main
