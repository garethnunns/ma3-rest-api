local pluginName = select(1, ...)
local signalTable = select(3, ...) or {}
local componentHandle = select(4, ...)

-- MA3 REST API: serves the show over plain HTTP for other programs to read
-- and, once allowed, change.
--
-- grandMA3 has no network API that can read a show's data (OSC takes
-- commands in, the web remote is a picture of the screen), so this plugin
-- answers HTTP requests from inside MA. Reading is always allowed;
-- creating, updating, deleting and playback are each off until allowed.
--
-- Tap the plugin's pool item for its settings: start or stop it, its port,
-- and what it allows. `Plugin "MA3 REST API" "start"` and `"stop"` do the
-- same without the window. What it allows and its port are kept in the
-- show's global variables, so it starts the same way next time.
--
-- Every route is under /api/v1. See README.md for each.

local PLUGIN_VERSION = "0.3.0"
local API_VERSION = 1
local DEFAULT_PORT = 8089
local SUPPORT = "https://github.com/garethnunns/ma3-rest-api"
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
MA3RestAPIState = MA3RestAPIState or { running = false, stop = false, port = nil }
local state = MA3RestAPIState

local VAR_PREFIX = 'MA3RestAPI_'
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
    return MA3RestAPITest ~= nil and type(value) == 'table' and value.GetClass ~= nil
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
        error({ status = 403, message = 'This MA3 REST API does not allow ' .. permission ..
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
        name = 'MA3 REST API',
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
local DOCS_URL = 'https://garethnunns.github.io/ma3-rest-api/'
local function welcome()
    return {
        name = 'MA3 REST API',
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
        title = 'MA3 REST API v' .. PLUGIN_VERSION,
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
local WINDOW = 'MA3RestAPIWindow'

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
    title.Text = 'MA3 REST API v' .. PLUGIN_VERSION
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
    portEdit.TextChanged = 'MA3RestAPIPort'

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
            box.Clicked = 'MA3RestAPIToggle'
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
    allBox.Clicked = 'MA3RestAPIAll'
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
    logBox.Clicked = 'MA3RestAPILog'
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
        button.Clicked = 'MA3RestAPIButton'
        button.Name = 'MA3RestAPIButton' .. entry[2]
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

    signalTable.MA3RestAPIToggle = function(caller)
        caller.State = (caller.State == 1) and 0 or 1
        allBox.State = allTicked() and 1 or 0
        refresh()
    end
    signalTable.MA3RestAPIAll = function(caller)
        local on = caller.State ~= 1
        caller.State = on and 1 or 0
        for _, box in pairs(boxes) do box.State = on and 1 or 0 end
        refresh()
    end
    signalTable.MA3RestAPIPort = function() refresh() end
    signalTable.MA3RestAPILog = function(caller)
        caller.State = (caller.State == 1) and 0 or 1
        refresh()
    end
    signalTable.MA3RestAPIButton = function(caller)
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
    '89504e470d0a1a0a0000000d4948445200000080000000800806000000c33e61cb0000100049444154789cec7d6bb0655979',
    'd0b7d6defb3c6edfdbb7a71f33d3d040333509305d4e282698202134a59522525892082935549912099a4a7824a251c2cc50',
    '316584026752a2129312c1a2148b68a562f8a334653029b171041b489c82ced04c33d33dd38ffb38e7ecb3f75af9be6f3df6',
    '5afb75ceb9732fcf5eddfbeee77a7eef6f7d6b9d14be4d930610f05d940477e9db2f49f8162402eea283be7bd09cbf1b8ea5',
    'fbfccd4e075e695bc71ec467f7b77cfb71fbedebe199a57307d4afb3fb47c57ad9e707cd390e64a05a80eeef09c80ec0e7f0',
    'fa6cf0d179fbdd7dd09e2eec437bcfc06ae902ac9ece78a0c53d394f3d344f3d50cf4103b1baae0f0419f60d01ba80ee007e',
    'ce029b804cc3e28039b4e7bbf1b81894711a8f4b0bdbf7b2ce37a782ebcb90efa99f2761d03be09760b9740a865cce45ea21',
    '50df52be7f14a8df034d487606c69ad0e33e38afcf418414f533a7fd4286678c0035c04740a7fb10e004ec148fd360809b04',
    '79255fdf0b57a110b7db674f4319b5ef587b13e07aed3b978ec2c12605492f109e02d78eeabb1308fc27f07c0764fab27d56',
    '22121092108218e420c4ab10027a90e19922c29e11a00df0743e87c786053a62b84c2dd01db009d012ee11028126f1b80e4a',
    'dc86cf6fe0f9089e6fe299bedbc463cb5e87e970ed7e0bf4527d904b7ee79262bd6c71da88be8b5b77d37f6310e0067fb1c5',
    'd71aa43f1322693c4e30f00d6210521470198f54df0d9baa860cfb86087b428000f8e199a97d8407ca4081142e1306362090',
    '5f80d70470151d02814280d9c1eb752e448b5d5813876ca1bb1668876af5efb600b3fecdc423cf1aec393da7ba1c4bb97080',
    'c742e8dd96e76b42ea1d7bad77a53e2412bd4dd758e63a5eebaf6f330298e3a626a4b882d74760a8142284e1105794e30cd0',
    '81087b4182951120043eb1fa1396e209f0872cc56778964cf577cb9b504802362280940ce0526ee09018606b8f08eeb08d0a',
    'da15027b640f1c063ca60ba87a86ef47b08774477c3b14313798d63e1f8971e7c0630ffd3b0d33738dcfb0b7784c11d6ee1a',
    'cf881c6b49a66e2252ac2713a51f4b903b6c2b4400448454cfe19022ae701ad690238cf51622c2d90a11f684042b21408df2',
    'f940d92e1dc513e089da339823221444f572824742f4038aef2dd54b60806f5aa02b915b04403d810147e73c689f5800ec81',
    '3dcf7bbe33df6c345f742917a60d51ca84587280abef06986786bd1a029de95e1ad3df02de9db5982b46862457385a6a6d92',
    '298d08a11019543a50e5570819868a108138c205e40867e076e40ce7f68c044b2300b5f8c1ca7e27762f372dc523b090d221',
    'c9e02e06fc148a6493297e2c67784dc017c4f0f09cc3065ed33d901eb0ae1278a194f2188ec76df8e008f2bf4d21c5069e51',
    'bc2273114480d425cd39b87242151c261cb404af12bcc751a433e2180a54cc83d207dcf314cc771233a6c478054824596dcb',
    'b1e599fb09de2ac4ce82cef8a6c45705f0358a659025b6139f891233e2b55498cfdf57e5d941239ea719e65bf86e0b1f5fc3',
    '6a76482a6223ae15209fca4af8b284647b8a801f881dc56522f01521039e47e9a0d49399da4244584bf3523d8688805c610e',
    'ebe549d8508fc2257d037504d40f140422615924580a0142e09fc36e11cb27e08f2cd56fe1600fe0b98903fc1446496a009f',
    'cca1c4f30623804e8a5722705f4c6a02b28117e060dde981ea5b24a29609a2fde071f0c2bf6fcbe72efaf2b5956b906199fa',
    '3ade8bda90d6eeabf7413e0d97f1f19fe0f90242ee916c9e7e5a8b444dc4b61a2669a96459aa342b47d379e910a17c6cad9c',
    'c3a474dc00d56675ce8804652b580a091622808e357c69357c492c1f293fd982bb10f839031c995cea005f40990e401ccfe5',
    'e847f0c1cb51257b35767e8c14e10721a03c4f89a646614f0e186dcf9bf9628af69c22aecfdeeb5afdade5ca56ce5301d172',
    'a6b8beaef6c4df75e5739c0805c127f1f20fa4ca3ea3f5f6551405854784992a543a2bcbc1b82cbe32294fc02672a706122c',
    '250ec4b2c007cbf609f868a624c4f287701ad9fe3cc96190ce619e6e30c5176906e9b3ca347b3b72b5bfca1a0f3429c377be',
    '7ad0781fb7b08512234334a6ace5285f34dbb32ce57752f6a2f70b3851c011ed738517bf3357e26114069706a92e76655196',
    'd9a818e7ba28b3bc2c2e1227209170a32424804a1c2c44824e046803be63fb28c452027e0e798aa60a023dcf50c14b214d4f',
    '173a7933b2f79f404a19362851f653301b8d35ca589df2ebefdb9ff7527e582fb4738e95db03fd941ff553b6d5a767882c9f',
    '904a7cb054b34b2a51c570309edf9c15e57850168404c7e168419ce07cac13f422c1220410d6ab27d0a9938c2cdbdf81d329',
    '017f80947f18291fa93e9b27e245420c7e1b05cf1da6e01088618d22ae582c279b0f4ae657405e359fcbfe0c285f2cc1016b',
    'eff1f9132ad77f1bd9ea1707e974be9d0d8b22570521c1fc625ecc501c9c624e105b075d08d03a1d1c503f909d7f21b0ef49',
    'e613db27ca27e06fc37c3097d96bf1ed7fc4d6dd6132c7941f774a3b44b79dd29edf359026a040770ef389209f7feff01d02',
    '4a0ddbd328573b510e414382fa748d3d57f77df545efdbf241d5aefe7e429d13dd2107e23fe84cbff6e67c30589fcfd2c3c3',
    '3449e68324bd6b8cb0d94198de2ec9f080008eba83d8fbe201b80052fac8ce1fb2c67f372b7c24f36f22db27ca97e9e08d68',
    'ee3c847ceb5038c8a2a353022af6e9ab89d8b56dae635a7cd241be0a183a38bb7ca1eea06d86e83d8858c1ec42ba7a3b8373',
    'dc3f37bc22e0b53a7eaf837c109a8ac17774172aacd04d0498d099983c341cc837e6c5289be5936c321069924f92ecee319a',
    'c05b08d71bf23cdce790a015f8941a0850c314f6f05db276feb6d5f69103a4eb28f37399be0e5fbfdbcb368048d6b551524c',
    'c18b31beed7d4cf9750aee46be889282f6880eca87b0bd5a77721a68a3fc7a7ba1491cd0cba174a584d538a96b8f4ce4bb21',
    '851f93e55a9acca7a92c86892c66f22a9ae1c8bb51619f2ce4028d07bac21856fcd049968c59eedf951630cd8690650398a3',
    '34d027ca34fd7d6ccc0980164a0a1b1b561450689cafd6a4e07d5b3ed8a3cc5f59dbff96c87c5143c6de7c57f44cfd383280',
    '2b6a90e737511f188d609e7f655e4ce066791a8e95a155206aba40a7083867a99f64ff75d6010a494e1ee20064ea9549f616',
    '74b49df84e93f93ae418617b20a67ca8d7bba0becef64208c465657e589f8e81af1b9ce10412fc5b50fd4b67a80f6c944329',
    '8b5c262fd890a7e1247e4a5ce06c83d05d8a10c0759d347f27fb3396fd77b17b973c7ce4e4d130be134d95371eb8cc0fdf8b',
    'e5647e9dc21b325fc4c0ab3894d81f990f62ef323f6c4feddcdd1e4113cb6f941bd99d52ad2772344b768b012a8553f9042b',
    '843972f24a21ac8b81360ec0c11c349f7fc9ceea85d44f1ebe2c839f613b1f20a6fc1a253529bf0be33b28a295d2fa657e4c',
    'f92dedf12f16c97c588ad334fbd342f9613f755b3bdb384d53e647941f712a9c6752e26744394b45314f1c1790f714a8bf91',
    '2e509504b5d42502c8eee7f97c9ad24decc40e517f0ac9119c01f9a93e8a6aa57cdfc998825b29bf962fa6fc3a6554f9224a',
    'ab5362074555f9ea94d8a2cdaf4af9b57cbebd3ae604aee16d1cb593f26bf5a1707f835a1faccd900b88f15cca722c937c03',
    '6197232c6fc82e31e0112064ffe7c1c87ea27e9acfa729dd19cbfe3241fa7f2dd6b9f19d22f36109ca171569c1ca325f77e4',
    '035841e687e52d94f951fb83713a8cd3a03f29ca1c2d813c11cc056652de3b270ede2906ea1cc0b37fa3fcbdc0067398f97c',
    '69a6545fd3465142dcb2f35796f9617b3a3854b33d31e543c4c1c46bc44626276a538a712e852a4532db40d17d5274898186',
    '083807ecf9e38f288ccbb07f339f8f48460136f70a47522d941453f0628c6f7b1f53fef7ae9ddf4ff9cdfe2390ee450a1d49',
    '5d20ad2a41624096853011d2edd6400301ce8209d536f17c8a63f60c121c962299bf0c2b1b849d03d12df39b5af9c1cb7c21',
    '16cb7c6895f902ba647e546f6bbe10c88bf241433769e3508b28bfc151cceb8102f91271b890a224245813421502eea3b0f8',
    'f6d0f8080162f97f2f23c0ae0de3ca29b44bca17ddb2f33bf201ac20f3c3fa9690f9c17dac4807e55aa4165abf180d3564ff',
    '28064a2306607e4c5cace9012e310250de07a192ffe645c108e00238477894a05fbcaf321f628a89291fa04de6c71c05e07b',
    'c1ce0f9f038806e5fbf69a8c2f1a69b409500488b55210025c2972711a4e87eb94fc5a44cf01eeb7e70b96033c6dc3b88509',
    'd69439c5f449f17cd7a85b767e13e9424ad48bf2ad60e78baef16b6927fe7d61ae13391b1a3d80104094737c3143dd8ef480',
    '78e5652402ce41c51e48011436749ba2774b74ff621b9f0ba25be603dcb2f3f9b303b0f34d31dded0dc6fdb9f302697888c0',
    '2704d0eb8214415a457786617cc5c3b88100948c02789f380a66358d5fc09188d35889fc7693f9b004e58b8ab4606599af3b',
    'f201ac20f3c3f2f668e7430be547f579b8c83455a709f8a04682144182e5e59c1c4279b41897521aded0cb475d6310f0b462',
    '6784c6c58c7c01529c68a5fc55647e402860850b441c83ce322c962f424a5bc9cea7bf7201a5f9f6c880f2432480e5653e17',
    '23abfa05b422477f7bec73295afa5fa37ced70a1c659457202e1ff650a34176a2eaea12570129e0566715a9cd2fa035aa5fb',
    '04ccc50dbb5cab74ab7668d649885aec9b6cc6ae818e30348eb295508909d1fede97173c87801dabb6f7b65e37f8a28dddda',
    'f686f9eaed85a05c0b54df1edd91cff543b4d517b42360df10f6333ccb16e4ae7d578fbb68ed0f2dd8420c98e041363badbd',
    '7c623e137700742300998077e1710c8fb17d46dda26b5a198196e5f188f2456db0fa28df51a2a3f890f22dd06448f9dc498b',
    '5cd28eb55df013064c02403ca84278ca7394ef398a143165bb8e7b16e090cc02c73424a67ce1e8b142b6aa1fa2aa9f0e1900',
    '5f74d50710eb0a613b6b325fba0c3212236d7e0d29f406015e21f0caad525c474590804fa6e053680ade5731ac2607a0444b',
    'b49f0db444cbacbfcba80b0211a095c217503e03df52beed9c4c1246027a5e677fd4396931dae452a6b5a58a0645d7c4090f',
    'be1b6c870c349dc5f54a8f6c3107ab28476b05a18cd64a579c87eb77fd5196cd061c4c1a6d89cedcc324b140331c4786fc5b',
    '07e3022191d4c6cdd5ef804dfd97aeffd2b4172056703d2791c767a8f86576812cadba36a620c0e91aac531d20a74bb43e9f',
    '966997e803d84434204b20117697835564be1d24ae818042038440a14562a85430b633906c598c14dae5d7a61ea5783010ab',
    '4da7f17062c0cb075f8fb0e54a03048b085a8a0a29a0421a6d2f3d12d2e0d18da2baa95ef4abe1b5a2fa126581e7643c58b6',
    '8ff524a65fbc142c3175f177027cbb740be587f53be4000b744e8c04a6bf5c361381b2e3e3c40854b86591a7d47a442280eb',
    '475fc08db27dff04460077e1acc38bc14b5a723db308a2a05aa3b734e5bb4120f6880324d2d40c109df9de0c9a208e5097f9',
    'aa34c0284a830465018cd0248f68a9093e031988053a232034964de53240f01ab03e608e232b6414022ab96507dd0215cad2',
    'f485ce546fa1b87eb4a71911c1ca6a4369582e013f358e739151ff12ae4f09d31e230eda743cf785bf000010004944415413',
    '87c4557358c0284bd9caee505014b6ffbc6c10cf663c2a0d50c59c0c7851e44641f69c7680df048edb3b7b1aedc02d0bed8f',
    '73d58c000f42b569137e027f8c3e803b815732f22a5d3a70dc375693f986e21800749da22021c0e020011d780f784fcf7810',
    'c9e00427fbf0aad4dc5906c81c3b5d62de79c180a44171fccf286e96f271e00999b82e5b8fc86cbd961380454a97dca5d676',
    '4cb96eacafb0834d00c0439792918200e1759744fa7a01eb51b63e45f511325aae07a1ced342f93aa07c6a8fd216c1a9ef05',
    '8e0f11011e7a3e27576f953bd495028e8c6f36866017092227a0cd36aea233e838640071d73523c0fdc153b72f0fedce7188',
    '1cc23c0fc0ccf3706c72f568fb4ec6da0117162062300035c0f370089bef7d17c8e37613174b994e0b7723449d9dfdd1e760',
    'f2a18f222b327216e639e32d0d08a31c518a63fbc459b09ee4d49db081e573b90e0000102a60d5100467870998ca472fc2ee',
    'fb7f13748ef5cd11c038f8ccad44618044d95243ed7a90c1f04d7f1d86af3e0b96ef579cc65544b470f276684b3a9f837aea',
    '9a876bd50e3b168894bbbff4ab089ccb9e4302714821a065051189a6c33989704dfadb21b8a966341070693613a76a75b72a',
    '816d09813900bd80f23554dabe65bd8e1ac510b3e3012304fefbde0da3b32f5baadeecc567a0fcc69330fbaf9f02319d1a9c',
    '2360508d840489d1bc99f5a60618f0ec3b207bc99f836792b27b5f04e2b64dd87ecf0710f9720ac166404962ff2c8b057300',
    'cd489741f6833f00c95dcf83bd24e21ac9a1053b9920b1a8cb4fa297c7700716434a55ba8b838b60ed605072269abd57bdc5',
    '469ec0f66dd846c6000ad5ee40eb7467465ca7682546fe8b2465a0c010d92252bf5e1bc3f86ffec4d2c07769f3dd6f07f9fd',
    'cfc7fca8db2002492c8b061f5243f9ccee19e95223f70703d88f347cd55f80f5077e11606d0d9d6a4383c4082c4148965add',
    '85ea233123051c6422b1c27d9386b8b4b7422050221c7cf0d059b43bca71303ba799f9802ab5c604d28619b4dd91d98bc714',
    '83150efb295f562cd7b16392853458c8f2e1d018d2fbee85cdb7bd09564e58deb17ffdeba0c763e6200460038494918c11d1',
    'ea1280cf9594b05f69f8ca1f86430fbe039160ccc807c4c512037496f5bc2c5636c5cb3e27e2708a388ea8f93364208ec1e3',
    'c2906f28ae1f15c1c33de52e1ca9b16f01ed70d247f915fb371a7862643e510d51cf89a370ece1f7ec79a004b2c863fff603',
    'e8dc1821355a7132308aa4b09a37c964b22ef68b03b8347cf94b61ed5d6f650ea6b93f03a360220252c80c73a1834600089d',
    '52b2a27ce5ed17af8301afe45b2e752280db7ecd6dc484650f9ada3e44b287ed62a6fcd4523eb2cbd18829f7f8477e8365dd',
    '3349e9f34ec1e17ff07358de883901cbfbcc721a36318d58205373bfd3e8477f080ebdeb17b86e837c03536f72f0d44fc99b',
    '867c17cb7c7eefa573d596a9368ea02ddded0768418097f98d176b5baf0d1b94ef9c3d96fd4b768608668b242b35b27ea2fe',
    'a31f780092a347603fd2f8c75f05a3bff2635c368916420236f558f4182753ab2ab30f69f80a4282b7729f94e500de81e3cd',
    'b38349640a92375029671968bf0d5545f9ee3ed809cbea964fd3943034b7caf556c03900b3c8af2bb989949a2710023140b2',
    '5766c61403cbfa0ffd9dbf01c31fbcb7af64d8fdc2976072e18ffdfd9157bf0a92239b9ddf6fbce3cd507cf531281eb9c03a',
    '9146ff00b7475acba307fe6a67176e7cf253c6ce56d6cb46a613e64d36d661f32fffc55e8a1ebee2cf03fce39f879d7ff230',
    'a8bc306560fe9b0fff36c8e73ddb2884a9550e53230a4967480eafc3d19ffec9f636ed4ee0e97fff09e3dfc0beb0fd4f9606',
    'f920f05ea2f5517ce95148f1396d2b496621a5ca97a5237854b66457bae23f5aca0c145e0cd4ed7c093a70fa18364c0ad280',
    '2934fbe197c0c6df7a436fd939dab6dff8b5878cb383270a046cfdb7ff01cffbe0af1ba7515b7bb0aedbde7f3f5cfd6b6f06',
    'fdd47570be71d6036c3bba929a4ce1e6efff77e48f331e5c1a6c76c42446719d7df951b8fd1d3fbb00097e08e097de023bef',
    'fd57a0c9444460155ffd1a145ffb3a87cf825550f96c4d5f79fbf1cef234027afab9cf83c0b2f40c9d3d0870f23b70fbd00f',
    '9122a2258408d62104960b5473064de00fec55bf11b840099c045bb5d6444e45f9eecc1e31616432b1e59327e0e8fb7ea577',
    '2009185f7fc7fd20b67721ddda85646b07245eeb279f826fdcffde5eb64a0ae6d1df7abf1960ab0318ff3f7acbcbb2331f53',
    '0bd69be2912037a0fa926d5b371ed33f3c0f573ff0a1852c7df8975e0129fa0a8c22a6983a93690e191ec9ce0412a46a3eef',
    '4c41625d9280d9d9266c36023e99cc20c57ce98e3df09acb43c448c8f7411cc201dfcd95f801099c4e98f27543b4bb4af5ca',
    'c3a5ed25af754285686e3e8b9d2444858951000928273efa1bbd94480acde304fc9bdb38f808882d3c6fefe0f5360366f6f9',
    '2fc253bff5b1de362568591cfed57732c2391f3c892a6967e3da2bd6902045091cec040193e14067db38d88404782df1987c',
    'e6b370f5a17fb358aeafaf31c2f120ce0b06528a9c6580404b77671678580f02b71701680c91ea09d0943f9b1a044d293f1d',
    '24e2b0cdc469044d8c91c852b1d0af1443003f05be446a40889c058fb67cd890f9229ecf17cefe470530b9e7fb406ef6599f',
    '2885def72fa144b6c9838e9d1485f573d35e8f733301b2f55f3e09c3ef7b3eacbfb2db713478e98b5921e3a96311c41df424',
    '816c95069cebc541e7c915d26190bd12f720b6c94880cf8fbffdcd9de539139091aa545e9c109b4ec86eb7ee7045d64fd18d',
    '001ca26b819c22b2403ee76b51181d43b8492802be9b0370ca67c0a3c309a165d3d2ae60aec2d51900df208399da35ce98d4',
    '6ae2dde9060276f7d37f840040ea20f72e0182641e1820ca7260100c07f1a97ffe2118defd7cc89e7d676779ec8e55860294',
    '75d5767f8cdfe17b5918b94a942b4b13f724ec603332635fa6fffbf3903ff675183cef547b59765690b92103c84c2051700b',
    '69ebcc196912c74d6af524a2eea434325ece4b6e17236651fa764b27f32b4080a37c1dcec9ac6005ade4328b28df2a056ebe',
    '9b074358ff780f02144f5f876b1ffe38ca3cc3de8802f97a563045264499b9957b449d4811a427f4b1636567e478b248d8e9',
    'd99e44337ed2ceb611f069964fe0a04b62b37373247c3fef1563def2f00d3108c44840b104a59b4a560b157313e7501a442a',
    '4ddc8370f73aa07cfa388e86817ad4f32a1ca015525d3fb4e064bec3b8d0030521f0b31ed93f9fdb419e1baab7da2dcdf2f1',
    '1c7c61b55d02466ebe4be87d170250d5c46ea5058680c52280c652998165a58aaecbc220029e0d25ce1939fa10cfb8654525',
    '7b41782045411dd66eef4bdadaf5a41b7159148164e673ad1328f0353464be9d450dee974d4b7380380824d409e238007604',
    'f528613c775718b64b804d0ac3e618180c00cdd448c09081e9d3e76aaddab558fef3f73a8ca9b3b36b744354abed99b68a56',
    'ba9f998a58e636a39f35f8f6415ffb2bb66d5cfbca725a47f1aa66e7db96d7283f7ebf5c5ac90a087ccdb62ed759b37ac0cd',
    '13f5fbc52d8bb3ec91237f20c06e8e7533f294d960691c36a28f827cc48dbd5f3408027c606af8bd894aa6413154bd9092b4',
    '059e73c6403c3b1707a0eabee6040dab9ed4c77b21e55b0e0d07a103b84ed4293fd20978d49629d2fc608ab0836d5a1247ce',
    'b043d7f64da845ee0ca8dae107b1bb27ec2c72dcc2c52a262e3c4d56339a4b4cf10a0db5c04cd3bf705cb4adb7bfa02a5f55',
    '0e2c47f9baeabf439265d3026855410a6127ea62209a9786c5f8279d6f91da2e8dee60c29913e626d245d90a6945fa0299ee',
    '2fecd5028ddb01573ae0a741a0aa8d2af2e1658b92a37c1fcc18527ea8302fe8412be587fd5a24f3b587fd2a3ac0f211412d',
    '329ffb6cd7178b15ec5061a383cd546eca721f3217686963fb6856cfea1362815959c95833286211e50a694dd684e72e5807',
    '21583bf72dd9ede4cdbcf3042477f4cc90045ab9130320e2d8bf702d626f0f442c2ec2f176c8510f01b71735ebec40fc0034',
    'b93487b6183477b66d807041657b127e928466f148c1e37ca400525f9d19e7226f9c87afaf4469a7a2ede2913e1d84a58c75',
    '1df35c03c71426a65dd68dcdd3d8cfba835dd9a2c7a2210d5fbb9940b76289f416bb1ea022ec45141973d248a1d32d76be10',
    '9ed2e3405de117d52c9b5672042d5a9faf6009764daf5313200ad63ea6c910fef115d20d08d349247000e98081d16756da86',
    '39f5c12f38e96d4066e315ac079066deb463ff44f9a7ee84230f3dc8c1abbd4919db9d0f675a7a0e295b7483fe66f11902ca',
    'b7175dfb0c44941fc041af3035bd0a020ce2f8f39a4c12a19ed2d35b7a471338ce5b47e280e6b9ddca1ffa6363edc4c8ccf9',
    '13b018b07d65bab488dddafa39bc9baed3a2ca969949accd87dfb310f8253ab4669f7d841d46de550b508931df2eeba15c00',
    '93a6cc771c7501e5eb3a270e393085f3cd7beb5d1e01a418eac0bef59828ebb2a71fd5f91b0ae400e3b695045cbb0883df3b',
    'cddc2a637a4c411f8b42bc1cd42ddb5d34d88480da46120f15038d944079e2186cbeffdd4b01ffc937fd22bbb125cf011833',
    '555b85d0ace431ed1235d9dd95da88c7e7d3f1946f5de657d99ad84f6a7ca412df83c717abdbe510e0189742bf7cb55ec978',
    '11517e65af6a484f9dec2c2ac5413ef9ef1e82fd4a2e2a4707ca5fdf6027c78fc21dbff93ed86b2aaf5d8727feee3f04b163',
    'a678855bb98362c048fe70f9582516973064238ee1fa61d62c82b72e5a65bea8590f340ebe4242811b9d55aeee0708650d00',
    'c48b4560b1b03b80e4e93f30c10e2295d76ec0e5bff7cb00386dcdf304741426a884ddb6aa5b215edc2acf0216daf975991f',
    'e7830e79d3eee05f88002eb63cb2f3031da06e82059f7dd3925f8e2622737a5f9303bebcb963e6e869b2aab01349ce12a014',
    '6aed2096b402382334ec7ca8eeeb767e1d1e553ec309598839e03dbbbbd6d5fc000d85a349f97e4ee09b9904788d896b2e97',
    '62b84b2792f98fbfe59d90ec4e11f8331fa4614480aa3c95ce44d6756b6991666a3ad169e7d7fc0ba0e3721de53736b75822',
    '2d1601c1347c44f9be7701e583c3dce5cd90fd4db621c94ab3dcbd89643e513e857625760a9ba6ac05ad512cdd8a61a8800f',
    '35ca5f8125451e3e5d71d6066708eeabe7950eb048e10cd38a7e801a865628ded405be55691feb27cabf8c942f2876703a37',
    'd49f9b696c59d8092dcbfe2b0aac26a67445aa0b71a057e66bdd2bf3235d434034db69d24667bd7b8e080af85024b39818a6',
    'b3ce32d8e49a4cddcd627665eb906be3ae02c1918c6d55bf08c0efd56c6637a2682bcb2402fe377eee1f71b04acac1297348',
    '5d0c431902dfaecf779e4011b069a869e73da9cbb7cf33c3d0b4f3db3c8310bc5f36f523c073c0fb111ab2c9a67036ccb1bf',
    'e2eab5ce22cba7afc1d77ef9d778c52dc5be71ac5ca9aa20471ac0c42e2ce5f50519afc279de07ff696bc7b453c220704e25',
    'fd11498fbffb9f99baf1d0b67ef2e69173883c921c2944216314a849d141331b944232bfac513e54c037e3c3ad0a64b6bb87',
    'de147a0043bf8af703f4c87c972f24ca65d3d21cc001b78df22bae14cbacd68483457254931385e2e0f38277ff5f7fa84600',
    '00100049444154108e6a1901cc2a5f5a8dab9608a70a29c7fb603a3ba239e48ca28229dc4c5b590e85d912065c281722406a',
    '43c5526a1bb17d0e5a09d9bef04bb443052d1c1fb58a0ee0cea1cc777e008056ca0f3972e40758322d6f0540dcba683f0008',
    '60e4159f9eb228541a356a5a9c410b1f68905d2814053ed20a23f6d5939385f6ea5922c620a6949eef0801a616016871086f',
    '0061fdf9ca04a2808de3f3819ac4194a0bf450e607913ac2193fd622f1135415f47adbe556fd6a2b46a4336dedd671e0396d',
    '53e67be0834312ba5a6e81ec6a1c20c2c4c00fe006dff961fbfa4a00a0d52fac51cffc0a9d6a572e5a49951a0d1bc85d4ceb',
    '0cfbfdd9860dfb1fcc5ec8303824dc06a30a5f7f007816ed2e3cacb4f7da7a776b329feab7a1e13c200ef820fc3d3f13bd1d',
    'b09fd96015bbda98cbf59b41841ca129f31b3ac19269e57880ba361a6bad8142d293a45bf3e697411911e09c18cc9205f06f',
    '91931e50d27bdd2ddf28674a0346338a4b74de845e9b2864f6e85178b8b29b4229cb25007c30a78862084534e12302aa0707',
    '3429aa3d8212b77c7c011793e67b6117b79a0da6689631b1f5c56e663fc8a2e99759a85807a98600f704d7e43e221ff208dc',
    '7442e8e470957b6d1560296d97357f1c68ef4573ebdd082800866dd2024b025096054a5e778ac453c3046ad6cff18636749b',
    'eb67196ff6fed13e10547b4af7e58a0af81e59cd85a93e71945bed57e0c3cc1621a60d7ea1696949f9dc3e8010ec1a065099',
    '84e67f479c001809b020308ad24a6660648706e7586b5d5c4cb5d2c5c8595d3a6f9ac57017305ada05a34bc50442c0891624',
    'bbc4cac5ec8bb2f0ab84a50806b9b6074f247b7d087a45f1e0368b4cecf2f834f56b1665da3fd46e3b1d17a4c2321f2168b6',
    '863362005c28bb569569e8f247f0088840f29e7a9df5ae860091cc87c83e8db4dd251431972a9541fb074298add22a8c5fae',
    '611e0716e488de328b0f15281b22ee454e4dc60a11ece96bd936c7140a0f44b36f90dd216560c2cb74af7752f8bd8db48b67',
    'e43d964a632125daac10226ae0c52289e50802fccea55621b73badce94903d7470c2bfeb4580b10c0a69c8fc059eaf9ec4d9',
    '75586cc566c152205b0300153016259f7d59e9a7a16eaf6bb788a36a1888868fdebe77323b4beccae88c814e94cf48401c80',
    '80ef773259b03b0afa3bb4dd6b4009cb4558374ad857c1c0658b040c47b09b07bbbd8d2144520d392c99167200f2d9654268',
    '0d35590895cc8f065d2f56418467d31d0a8ca8dca0c29e7bcb0bce25d6bf708718515364453cc7113daff5179c9d2d0cdb67',
    '60650310cf3f05e2f4738cdc4fcd8ea1c4ce6923290e7a39dced8ea5ef683b3c568e795128ad25b48ab15590d5fffcacdd43',
    'b930d6892e4d8feb7b045103f7e207388b455ee8f93054b462a001b8952c3e69d55b8ef1fa55f674239c8ae59c810623c202',
    '0ec0c0d355f98be3af145811cf036014ad0ab95dbfdaec6dbf088597a299c82502f2f86d6f82f4a53f007b4902dddceb3ffb',
    'd3bddf4c7ffe57405df8ff2676d22d6025cb25d0519823403c95bc283504d325209521699480b26fd6f46d070aa19d155b26',
    '2051408050ced71d509a97bd5cf112e5d9e85cde2564b1d3bde2fe604cc846bd8138f1cf83fe9adf1db00890d87d0af77106',
    'b22db13f8490cdaea330be05270620683fb73bf2026d6ca7fa6892b50e4c67ab37609b338c84705dcf5b2922a07cb39bb75e',
    '48814ed6d9d6c6268c2dd69467285b2f9adfe73acdfec27eef9faee465bd76be36a8fb351a1c2ee867c8099849a1bc51bcd9',
    'f5f26c772f49d9c52bfe770a2074fe40a49be11f9e8d1bf52a8226ad1212a6eb94ef81c6146503237987edeecd10b43563dc',
    '7abf06e5eb403c9042a4ca7e80d2a745e9bd78149be7d7d4b73780ebd776b325ad43e05683d94ef971ffddea60b3cae96011',
    '8091cd424b87ed11d034cd7186c5e55b13492f12f422c05888d00ac8ab3a2aed99e9d7994ebcccba7ff286bfb35b9eb9c520',
    'ce14f3ea3854b29c7d063d08c59849ef690571617616d78bfc06a46c95daeec72f2a1da487c355632c7cbdf68ba58c94679c',
    '1ac4676aafc6cddc33fa0afead0f98b695331e47ad8d10e00cc42f77abda09cab356cab7f7acd8f18e16766b93ae44f9ecae',
    '19f1ba79a7105a45d1868a3b2f6157a26f79ff9dc2acefe7ddb5167000a365dbed5cec6ae43699df399f6f6cc60049d54a8a',
    'd75e128b41cbb90ca3d41078817c3b4d92d601b438759a8137c16d38eb2bc923ca77b29b2ab332951b49fbec5c7e0266fff7',
    '8bde5c72f445d43cffc297790650da5535c2edd5270237aba348bbef0ef9eaa7ffebff80583f643b6b3185ea7cfa0697c71c',
    '80266c5056d2aeda39d6a3c3fd821861151417fec4ecc7a3dcd273ed275a8ce7cf7d1ccfe75783ebea16267e20d5bcb710ef',
    '59489b61523e69db68e4b18753d2b1559c2ee6a0ae99d06d0f571f6f00668ee2e9eb1c7f289d2bdb36d39a4f517b75200276',
    'c07884bb766cf22bb0cd719fbc048374079e4eefc4737eba1ca6f97890cccb6121f4c358faab23dfb3db27903461bbb4aab0',
    '3b8317b469331da9f9a50edee0a830dbae6404008ab4218acd8b787e9d1a629d2ca45d2bda8c99caa3726983665b17353cb5',
    'c891958653103b232db9246d39a17c096bcfac31d3b630b421057e9fa298a0608f947f84a130bb6e695df30002b4ce7d0863',
    '02f20651a96b5f0625b68dce8adac9f55b678e10d10f4a2970386cf51ded28577b13d96f9641d7b69d891d37debe46554129',
    '9e5842b808f1c954ea5f80623adb990cf24389985dcd93e2f8c99b73d8da2ae1fc5dd88c8fb39c741cc04b915330d457ac19',
    'b8865a24a112091474426c3902a8b476cbb6959107c4b693395170ce8d94e8ccf00050665f9ec44efef815350e1343d96ff9',
    'ada152c19da686964471c10f40707976be3e5186094beb31e31dbd0bda32ce0e3eca7cb2a12547fb98bd81782f1fa8601b03',
    '3f6e17041c405b5f0b4f1917a48815461964ea2c19f0a94cec2a27cb09ecef12ca3adbf6a542659e5a93565a40271c9462db',
    'cd114bc68a721b54e9467bf516c18c207c887f60a084e3c9b055243444c045fc77c8ee0b40ecc33830b1383d9845bfbb170c',
    '8e77e690d64ea154da0047952976b800e7634fb4693c758257d4581dc064d791d74fd82961593885901027a9968e69b39094',
    '2672ccbcbd9bc821c244caa7081fde3bc8b49376eda2dfbe35b380da46f604f5aa36ca8fb023782ec1af0aa6fe30319058c3',
    'a96b04529a4a3387c7bf3002b6bd60d97465f242a04f8673225e31b59c8090db218328c30da343ff49d55eade516819f5cf9',
    '0443d2c836e18af941a86315aca9965404759f0fdea34355afed2a9d27333dc4a61442cee2952e5527dcec19856fb16b42cf',
    'f1488c8c756c13acbcb1325f04322e188ba075c2fabc05cbf784295bdbb588a2da35cbc930ef57c0bb39b9830d27482cb2da',
    '05e0865368bb079033393d905b64bea8864beb364e65810406c9f8f70fe7560fe08f9ce710a2d5d395c2694a97ba860d9613',
    '08dbcfa4d4551fadbb5d871ec0804325424f1529813bc401901cf1fa0ad253db4e07e10f47c25d8c02a7f1c3545f07cb0150',
    '0ccc80a363ae0a590f5414811e42dbbe484602ded9037dd6209bbf2ceab64c13413e11003d440af67d17e6b7718ceb55dbdf',
    'efabfd5092e3246ecad4d9c7dab1eb8ab2fd46502e05d7ad321fe239826ae326a7dc91ff81f20976d06961ee0d54a99da58d',
    '10d28c2415e70c661921a060cb291c622bce077e465784ba42c85182f62be400c35cd04685be7727d2015ee7dd08f07a2f81',
    '52fd04180be0103a1172fef1585693ae1a354604eccc369e0747b399c2b16c3e6caab453a7864308c76b74a04384c087b05c',
    'd761b014218270ef92812a40571f52a6d28a01e210da20830e8008001085ade9aaa64532bf8bf339ece07ef39273974d9ae8',
    '627a5d5648e83ae58822a27c7f51cd9124203ccbafda13033d6ca755caaece900069b4c609ea00f29a665998a299bf41059d',
    'd186e43b1c4177408665ddd4db54ad305b15623157a03e98355d80938bed53819d6c593f7f1dfc2e5e35203132f8592dd091',
    '29e458bd89cdb30352aae6fa7ce71ae6ef951117b61dbede6097ed563bbfd1cf0ad944f8be56ae0f2753c664037b1641100a',
    'eb20850d34e5f97d23dba555225dbe48b405564a6f7bccfd952112ed1809781bb6cdc3ac5d096c2000ed137c998bc366a0ec',
    'd062aa693e008d912b0dca874a66062406d10f1d07c0684cadfac10eca6d509af0b8ef91cacb4615e5d3b57c4e47f0615e81',
    'ccacf201c432bf87f2837682e89815f5f5051e52a72be8601c7c3fc02373d54e55fd8269a39fb5f642cb9c805257d81184c7',
    'ba9ca0f6db3e11442942807340bf1e3ed02761c01994300a048980b22c2f825de6deea3307886551f01c6a32aa4de687ef7b',
    '30bb2a57d7ebd3ee715c5f4b3e68507ed8ce1eca87653843adde5a7da0ab725adb536b7f3d5ff37dd56f9b1f5d20e5c5693e',
    'a7f06b9421560f185cd53058d70ce420450870164c4c809b12de10db9a440009f85466644d3c56c97c0088ac0280c65e365d',
    '9d099e3729a94ef9354a0c29d88fa186c6ac9e7bde922fae7e09ca0fdb53e3344d4a6cafb79df3d5dba3a11e7105d17837eb',
    '6bb6071e9b91638266024909c4a960b8ee38004197c2c11e00971a2280e603c8194466a0c60288fa9548d540240a2bff6aa3',
    '130166c618dc42d90041be4594dfc15134c4b2bbad5e0181760d3d940f1130fa295b0730ebe77ca2a33e1facd1526e17c78c',
    'fbdfd29e5a7bf1ef578749aa4669a676c809444a2039818678d4268228495bae1536c61740ce2032051901761193c40c1161',
    '0b61a41fa95312d431debe861a7056a5fc064709291f9a141adec7e5c6ed0d29b26ab0b9d01a5a3995aeb737e0805d941f60',
    '77b39fb5fa420a86463f6bededc8e7de23b41e0162ffb35ceb0972000a04496fe8e857c18d4da53d02842fee83f3fa34ffaa',
    '3c5a02f2a65e4b32b5cb62805c27f0a53ecc875ae79796f9c17d9d5d46941fd5e7313e6a8f1b947ecaaf531a34ca854056b7',
    'be6fe97f53e643c021ab72a1858341ad1f50e760d1f884323f6e0fde3d82548f123c53ebd9353c6f6bb600d804dcd0c604ac',
    '5243049ce3bfa4040eb4fe8ad43751111c2539fa16123550f20fd1aecd5d17baf6afab0f4e6d94db29428432bf83f2434afb',
    '0e93f94d20dbefea94dfc589da647ebd5c0d79a2e4e7608e36653a545ba4009205c00ae09f3614404a0d0438cbad186b5204',
    '6952683d99289cd0514accd1c9974d95169fef93bdae510b657e072501b4507e2fc574cbfc7db1f33b29b1d69e45325f87e5',
    'd639665bb91ded09df07e3c99343123e8f53a35398678a2c808dc948790590e57fac00526a8800fa437a400197f511189257',
    '51af4d32e60013b14dfea4df8b291fc09182862e204193f2eb94068b65beaee573e5745a09105364d49e36ca0fdad9e4546e',
    '78fa64be6ec917941b22c13ec9fcb03e14d4bf379bf39266857a80ba9eeca0f2375570397202b58b0051bd603d002760d1fd',
    '906975315537509e8c70121db5cb322fe4ef606dd32e0cbe65e757e5b4b6a7d6fe7abe55657ee54c82eb85569fc0b9921206',
    'e312b25c1d198e11844f19f97fbe92ff01ac3b6302f5ddb0894ec90195a6480ce8498aa2a02c87506ee37cc7476fd9f971bd',
    '5de2093aa50365000008bc49444154eadf0594bf373bbf39aeb6ddff4917f39d112140867e6662ff5beb0a06a8cf6d3ea9da',
    'd83fa53604b062e03c9c822bf493885a3d36408522532acd4a9da8023d0c1fc6cf660dca06ff6009ca6f52144414d441e1f0',
    'bd6de7fbf76eeec3dccfd06bfce1a142075086d43f430418cc149b7f578e8411b211fba71421402c06e87a8073008790136c',
    'abb5342f47531430c80564513e8e5f7f44d707a5d6c93ecae7c6dfb2f39bed5d41e607e3fa1114ce8f0351ff108f9c40b6a6',
    'e0d01622c29f76b27f80feb0707d1ead015206b154157281414a738dc907b1f2ad5b763ec037d3ce0f291fccf83e85d335ff',
    '82e3d286eb056aef2553bf53fe3ab47f973a750000e7145a53111798a9629782d3d4e49a2ce06d4b517ef0dc60f82d3bbf8b',
    '6344ed6919bf9a18526896bf73aaa6d72704783a725d51ff1acafecaf9d360ff941a08506311cc054817380eeb65f9d85aa9',
    'd2595966a342a12ea04afd299cc27ca095f23b2809a085f27b29e6969ddf22f36d7bf47b325d7c4aef8a428d901c67379159',
    '23f5af231290ec27ea3f57ed052016e900b5c458b3855ce0027b063790134ccaf2d2b81ce7ba180ec6f3413a9dcf72f5116c',
    'db5bb1553b1145d4290d16cb7c5dcbe7cab965e7d7ead31cebf9d67931ff084cb3f9789ccd0fe99d02c6874b02116c20f593',
    'e6ef65ff03add44fa91501424c398bd767e076d4249f645150500d595ede9c15e576362c0e67798e3ae8ef223ff8296cdc13',
    'b7ecfcb8fdf57ccf54e6e33d8df11ba42a7e77980f731826c55681949f6f20f0af94ccfa9f3c61597f25fbc5b222a096acec',
    '38e745c109d82c8b8b93723c288b2247b0232728911388525e28e6e275d8e88f092d6615e58b5b76be6e696f9bccefa07c7b',
    'a650ff8f29295e9788d91727d3620e635a52342d36ca234897a8a66dce2cebff8a65fdddb21f7c2b7a52858b7c16b47208e0',
    '86bc0c9b4906db497a7a9c24f34132198834994fd3357419e5c52c4d0e0d4e61e7ff3eb6fa3586eb87b2b46e05684f69910c',
    'd5312586a368de6b68ea0a613e5d515ebd1ed9575f95afb7dc5a3b22d9bc877ccd5ffe70f7827e94f53fa373f7036ceaa1b6',
    '4f0a1fc97c66fb4cf908fcf5af9770e3f6d2b07e5af953b17ed18304bd0850478273c831cec27d829000d98bbc023792f42e',
    '44827c92c8e258321deea6b298278408b372968ab5f17121d48f604f5e8ef95f8d258d23761ab5c4512c9890ee8a6f474d15',
    'b57b73124131edf96231d05e6e44e1eeddb2f9eaef83fe84f74be69b48109fc4f77f20417e6636dfbdca4e1eb4f377d1d1b3',
    'a612a3f08d51de4f6e43a05f3294efe5fe59b50cf0a3f6f525ed39004f174b870497100932d891d9dd8404bbc96e314836ca',
    'a194a359221011668808623d4f84ca648e538af8e647b52e5f2c65720651fcfb418a937593a84951fb44f9d04569cb72a23a',
    '67d81f8e6137c4fa0642ec4b528bffa7b5fa020edea7694e9f2676c8b76fdcbb6376f26ccdae2966f9a4ed93c24732bf097c',
    '06db22e02f8d007524a0f37914079b880477c3297cb625afc22849ee9a4a59e4780c12818820c673ba4f406d4aa10b393b5c',
    '4828532954894c381328cfd685d22f9422398e0fb017fa36ac610d8fdb9032b0377a030767185262459222c1c14b70102974',
    '9e77e7d3b4ad26d0ca34619e1b1d27a56fe907ca70ac5330bfaa386ea77c31c13b5ad641ebd97801193e2fb459935d0ab3d0',
    '96d6ace173da8f8a5681687e6e561f42f0d3c9d28d1bb9ccb730ff96d0fa9aa6f53602ae637bae15a09f1a94f0e559a2b629',
    '866f58d04c5eaa783e9fa67469568f2776d0b54bee5df2f0919387ec7c32f548dbbf34d635b6bf34f083d15c09095c3e3cce',
    '8a0bf0a43c03b92091f0047283e4051b12f5018308e5581a44c8e54415785dc8357d9b980ee78810d846e46b420fc448299c',
    '5ea46b4dd086195e0f610839a8aa7d3aeb6eabdd808b36c6c9b58ebe8b7f006eb90d949b2b6806fea4ddb62b79f3759482f5',
    'f9435e5d85677c36a30b31d7f40c720adc9ceb295e8f520272a22784d7e940ad11c0b3b9a2593d9ed87180270f9fa37a72f3',
    'de8e169a57f89663fb615a090128d591e01c1e1b2812ee8389b808bbf2349c148408f29ea302750344841951bc206400bd86',
    '74944bb18604c3001fd1823a3c0ff97e82c71869738a44e57eef88a21147fed78f00c2cba95651fb47b5b6ce6aefe98b0821',
    '3a7e1eb0fe7317c3059b2d847bf1d477e518c99cdf216b81f14c6a3e4b6652dac4eed3ca1d9c5d9fa47a1b9faf23b56f25bb',
    '269883e2f988d5d3ac1e4dec10e0c9bd4b1ebeb19be2dd3bf0edf7aba71a12d8f359e274784cf0c805e907099ee5bd7391cc',
    '36901b14c854e928ab43af0b460a559a7210f08c1cbe2202e0a146fd86eb42f8e3e68db4ab2ae0777fd653403d2db1e3467d',
    '3f9e1d7b364bb4cd3d2fd64c525eb1c38b36121bbacdd1bb08708ae1bb91996ba2769acfa7295d47f1631bdb57513d15bd27',
    'e0db3c7b4b3ace1b21c27944049c4d8447514748a110297205428693f4707e4c5c297271a29c8ba72d52dc868faf23121cc1',
    'f30d8b0c9b78dc54eb8df6d577bad8d2e5727d68fbceffbe657313c78d2406e616b427da82ade315efb242e97062bea13d40',
    '3679bbb6ebb47f81a6df55b98d62f6286c8b42b789ca29809362f8285db6c19c3c9f8f29a2784a0ff8baf7027c9bef99a56e',
    '44a0542183e30c1711214ec36920dde8b2430a78163c319f893bf08a90839ed052e6ab8824aee0e33d6d2044ea7a7714fa52',
    'ff5b5f7e57ee245b6ed0fde60c57502535abaeaab57a8f035338c5ed5f04b3809356f090338792073aa598e229ed15f041fe',
    'fd491d88105c9fe5b343880b88106780b8442eeeb61f1ae4a04ff92f5c9af9981338057b4f97f37c4ffd3c39183ca3c1f569',
    '68817dd1dea7c1020d62eb94dca20d66ef7411029dd203515b9e29e08372f63fe966b92d08f17a3cae44df55dca23d5d602e',
    '12a733f00cd23d7030a965054e9498aac37422b80fe3f60f06e8b5320f36e9f63abaeaad3d7f3dec2d5d39a07e9dd827009c',
    'a995f380bb68947f1040af95ffcd4f7af97abf25ed3b80b4ac53e64081dd51e7b767d2df3dc0e7f4ad00ee32e9cf000000ff',
    'ff2798414500000006494441540300d89576473f878a400000000049454e44ae426082',
})
-- logo:end

local LOGO_NAME = 'MA3 REST API'
local LOGO_FILE = 'ma3-rest-api.png'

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
-- MA3 REST API, made the first time the plugin starts in a show.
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
if MA3RestAPITest then
    MA3RestAPITest.answer = answer
    MA3RestAPITest.logRequest = logRequest
    MA3RestAPITest.decode = decode
    MA3RestAPITest.encode = encode
    MA3RestAPITest.state = state
    MA3RestAPITest.modePixels = modePixels
end

return Main
