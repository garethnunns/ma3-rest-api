local pluginName = select(1, ...)
local componentHandle = select(4, ...)

-- MA3 REST API: serves the show over plain HTTP for other programs to read
-- and, once allowed, change.
--
-- grandMA3 has no network API that can read a show's data (OSC takes
-- commands in, the web remote is a picture of the screen), so this plugin
-- answers HTTP requests from inside MA. Reading is allowed unless turned
-- off; creating, updating and deleting are each off until allowed.
--
-- Tap the plugin's pool item for its settings: start or stop it, its port,
-- and what it allows. `Plugin "MA3 REST API" "start"` and `"stop"` do the
-- same without the window. What it allows and its port are kept in the
-- show's global variables, so it starts the same way next time.
--
-- Every route is under /api/v1. See README.md for each.

local PLUGIN_VERSION = "0.1.0"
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
-- object it lists.
local MAX_DEPTH = 10
local DEFAULT_LIMIT = 2000

-- Shared across calls of the plugin (each call is a fresh run of Main), so
-- a second call can change what the running server allows, or stop it.
MA3RestAPIState = MA3RestAPIState or { running = false, stop = false, port = nil }
local state = MA3RestAPIState

local VAR_PREFIX = 'MA3RestAPI_'
local PERMISSIONS = { 'create', 'read', 'update', 'delete' }
local DEFAULT_ALLOWED = { read = true, create = false, update = false, delete = false }


-- JSON ---------------------------------------------------------------------

local ARRAY = {}
-- Marks a table as a JSON array (an empty Lua table is otherwise ambiguous).
local function array(t)
    return setmetatable(t or {}, ARRAY)
end

local ESCAPES = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

local function encodeString(s)
    s = s:gsub('[%c"\\]', function(c)
        return ESCAPES[c] or string.format('\\u%04x', c:byte())
    end)
    return '"' .. s .. '"'
end

local function encode(value)
    local kind = type(value)
    if kind == 'nil' then
        return 'null'
    elseif kind == 'boolean' then
        return value and 'true' or 'false'
    elseif kind == 'number' then
        -- NaN and infinity aren't JSON.
        if value ~= value or value == math.huge or value == -math.huge then return 'null' end
        if math.type and math.type(value) == 'integer' then return string.format('%d', value) end
        return string.format('%.14g', value)
    elseif kind == 'string' then
        return encodeString(value)
    elseif kind == 'table' then
        local parts = {}
        if getmetatable(value) == ARRAY then
            for i = 1, #value do parts[i] = encode(value[i]) end
            return '[' .. table.concat(parts, ',') .. ']'
        end
        local keys = {}
        for key in pairs(value) do keys[#keys + 1] = tostring(key) end
        table.sort(keys)
        for _, key in ipairs(keys) do
            parts[#parts + 1] = encodeString(key) .. ':' .. encode(value[key])
        end
        return '{' .. table.concat(parts, ',') .. '}'
    end
    return encodeString(tostring(value))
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

-- One object, and its children to the depth asked for.
local function describe(object, depth, options)
    local described = {
        class = className(object),
        name = cleanName(prop(object, 'name')),
        no = poolNo(object),
        addr = addr(object),
        path = nativeAddr(object),
        childCount = childCount(object),
    }
    if options.props then described.properties = properties(object, options.only) end
    if depth > 0 then
        local list = array()
        for index, child in ipairs(children(object)) do
            if index > options.limit then
                described.truncated = true
                break
            end
            list[#list + 1] = describe(child, depth - 1, options)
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
    -- The colour channels, by the geometry they are on.
    local byGeometry, order = {}, {}
    local footprint, bits = 0, 8
    for _, channel in ipairs(children(prop(mode, 'DMXChannels'))) do
        local coarse = tonumber(displayProp(channel, 'COARSE'))
        local fine = tonumber(displayProp(channel, 'FINE'))
        for _, key in ipairs({ 'COARSE', 'FINE', 'ULTRA', 'UBER' }) do
            local offset = tonumber(displayProp(channel, key))
            if offset and offset > footprint then footprint = offset end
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
                if target and byGeometry[target] then
                    local offset = 1
                    for _, brk in ipairs(children(child)) do
                        local patch = tonumber(displayProp(brk, 'DMXPATCH'))
                        if patch then offset = patch; break end
                    end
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


-- Changing the show ---------------------------------------------------------

local function allowed(permission)
    return state.allowed and state.allowed[permission]
end

local function require_permission(permission)
    if not allowed(permission) then
        error({ status = 403, message = 'This MA3 REST API does not allow ' .. permission ..
            '. Allow it in the plugin\'s settings on the console.' }, 0)
    end
end

local function setProperties(object, values)
    local changed = {}
    for name, value in pairs(values or {}) do
        local ok, failure = pcall(function() object:Set(name, tostring(value)) end)
        if not ok then
            error({ status = 400, message = 'Could not set ' .. name .. ': ' .. tostring(failure) }, 0)
        end
        changed[#changed + 1] = name
    end
    return changed
end


-- Routes -------------------------------------------------------------------

local function info()
    return {
        name = 'MA3 REST API',
        version = PLUGIN_VERSION,
        api = API_VERSION,
        grandMA3 = Version(),
        show = prop(prop(Root(), 'manetsocket'), 'showfile'),
        allowed = {
            read = allowed('read') and true or false,
            create = allowed('create') and true or false,
            update = allowed('update') and true or false,
            delete = allowed('delete') and true or false,
        },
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
    })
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
    { 'GET', '^/api/v1/info$', nil, function() return info() end },
    { 'GET', '^/api/v1/object$', 'read', function(query) return readObject(query) end },
    { 'GET', '^/api/v1/patch$', 'read', function(query) return patchFixtures(query) end },
    { 'GET', '^/api/v1/fixturetypes$', 'read', function() return fixtureTypes() end },
    { 'GET', '^/api/v1/fixturetypes/(%d+)/modes/(%d+)/pixels$', 'read',
        function(query, _, no, modeNo) return readPixels(query, no, modeNo) end },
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

local function urlDecode(s)
    s = s:gsub('+', ' ')
    return (s:gsub('%%(%x%x)', function(hex) return string.char(tonumber(hex, 16)) end))
end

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
                return 500, { error = tostring(result) }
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
    local status, result = answer(method, target, body)
    respond(client, status, result)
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

local LABELS = { read = 'Allow reading', create = 'Allow creating', update = 'Allow updating', delete = 'Allow deleting' }

-- The plugin's window: whether it is running, its port and what it allows.
-- Answers what to do: 'start', 'stop' or nil to leave it as it is.
local function settingsWindow()
    local allowedNow, port = readSettings()
    local states = {}
    for _, permission in ipairs(PERMISSIONS) do
        states[#states + 1] = { name = LABELS[permission], state = allowedNow[permission] }
    end
    local running = state.running
    local commands = running
        and { { value = 1, name = 'Apply' }, { value = 2, name = 'Stop' }, { value = 0, name = 'Cancel' } }
        or { { value = 1, name = 'Start' }, { value = 0, name = 'Cancel' } }
    local result = MessageBox({
        title = 'MA3 REST API ' .. PLUGIN_VERSION,
        message = (running and ('Running on port ' .. tostring(state.port) .. '.') or 'Stopped.') ..
            '\nReading is allowed unless turned off; creating, updating and deleting each have to be allowed.' ..
            '\nCommands need all three.',
        commands = commands,
        states = states,
        inputs = { { name = 'Port', value = tostring(port), whiteFilter = '0123456789', vkPlugin = 'NumericInput' } },
        autoCloseOnInput = false,
    })
    if not result or result.result == 0 then return nil end
    for _, permission in ipairs(PERMISSIONS) do
        local value = result.states and result.states[LABELS[permission]]
        if value ~= nil then allowedNow[permission] = value and true or false end
    end
    local newPort = tonumber(result.inputs and result.inputs.Port) or port
    saveSettings(allowedNow, newPort)
    state.allowed = allowedNow
    if result.result == 2 then return 'stop' end
    if running and newPort ~= state.port then return 'restart' end
    return 'start'
end


-- Logo ---------------------------------------------------------------------

-- logo:begin (scripts/embed_logo.py writes this from logo.png)
local LOGO_PNG_HEX = table.concat({
    '89504e470d0a1a0a0000000d4948445200000080000000800806000000c33e61cb0000100049444154789cec7d6b8c65c959',
    'd85775ceb98f9eeee9d979ec7acc188f370b861d69b15822c5022513450247c851001987044b41818404012622e401b6d716',
    '41185b01e3606294443136b2b023930801fe433c56ec80928c636cc60f62d9e3f5d8e3dd9ed999e9eee97befb9e754f17d5f',
    '3d4ed579dd737ba7fd9c6a9d3ecf7a7eefafbeaa9bc25768d20002be8692e02e7de525095f8644c05d75d077af35e7af8563',
    '709fbfd4e9c82b6debd86bf1d96b5abe7db7fdf665f0ecd2a523ead7c57b47c57ae8f3a3e61c4732502d40f7f7046407e04b',
    '787d31f8e8b2fdee71684f57ee417b2fc07ae90aac9f2e78a0c53db94c3d344f3d502f4103b1baae8f0419ee19027401dd01',
    'fc920536019986c501736ccf8fe0713528e33c1ed756b6efc59d6fce05d7d7213f543fcfc2a877c0afc1b0740ec65cce55ea',
    '2150df52beff1450bf479a90ec024c35a1c7e370595f820829ea674ef70a199e3502d4001f019dee438013b0533cce83016e',
    '12e4957cfd18dc80423c689f3d0365d4be53ed4d80dbb5ef5c3a09479b1424bd40b809ae1dd5776710f84fe1f921c8f475fb',
    'ac44242024210431c84188572104f420c3b345844323401be0e97c098f2d0b74c470995aa03b6013a0253c2a04024de2711b',
    '9478009fdfc1f3093cefe299bedbc663cf5e87e978ed7e0ff4a03ec881dfb9a4582f5b9db6a2efe2d6edfa6f0c02dce12ff6',
    'f85a83f46742248dc71906be410c428a02aee391ea47605bd590e19e21c2a11020007e78666a9fe08132502085cb84810d08',
    'e417e235015c458740a01060eee2f52617a2c5016c8863b6d0030bb463b5fa0f5a8059ff66e69167030e9d9e575d4ea55c39',
    'c05321f441cbf30d21f55d7bad0fa43e2612bd4fd758e6265eebcfef33029863571352ece0f509182b85086138c48e729c01',
    '3a10e13048b0360284c027567fc6523c01fe98a5f80ccf92a9fe11b90b852460230248c9002ee5160e8901b6f688e00edba8',
    'a05d21b027f6c061c063be82aa17f87e0287480fc5b76311738379edf38998760e3cf6d0bfd3b030d7f80c7b8bc71c61edae',
    'f18cc8b191646a179162339929fd6482dc615f21022022a47a09c7147185f3b0811c61aaf710112e5688702824580b016a94',
    'cf07ca76e9289e004fd49ec11211a120aa97333c12a21f507c6fa95e02037cdb025d89dc2200ea090c383ae741fbc40a608f',
    'ec79d9f39df966abf9a24bb9306d885226c4c001aebe1b619e05f66a0c74a67b694c7f0b7877d662a91819925ce168a98d59',
    'a6342284426450e948959f2664182b4204e2085790235c800791335c3a34120c46006af16b2bfb9dd8bddcb6148fc0424a87',
    '24838719f07328926da6f8a95ce035015f10c3c3730e5b784df7407ac0a64ae05ba494a7703c1ec0072790ff6d0b29b6f08c',
    'e215998b2002a42e69cec19513aae030e1a0257895e03d8e229d11c750a0621e943ee09ea760be93983125c62b4022c96a5b',
    '8e2dcfdccff05621761674c63725be2a80af512c832cb19df84c949811afa5c27cfebe2acf0e1af13ccd30dfc3777bf8f816',
    '567397a42236e25601f26656c2272424fb7304fc48dc555c26025f1132e079928e4a3d5ba83d44848d342fd5938808c81596',
    'b0599e852df529b8a6efa08e80fa818240240c458241081002ff12768b583e017f62a97e0f077b04df9838c0cf6192a406f0',
    'c9124a3c6f3102e8a4f81b08dc17919a806ce0853858cff140f52d1251cb04d17ef03878e1dfb7e573177df9daca35c830a4',
    'be8ef7a236a4b5fbea7d904fc3757cfc1778be8290fb70b64cdfaf45a266625f8d93b454b22c559a9593f9b27488503eb951',
    '2e61563a6e806ab3ba644482b2150c42829508a0630d5f5a0d5f12cb47ca4ff6e061047ece004726973ac01750a62310a773',
    '39f92e7cf09da892bd043b3f458af08310509ea74453a3b027078cb6e7cd7c31457b4e11d767ef75adfed672652be7a98068',
    '39535c5f577be2efbaf2394e8482e0bd78f901a9b20f6abd7f034541e11161a10a952eca72342d8b4fcfca33b08ddca98104',
    '83c481180a7cb06c9f808f664a422c7f0ce791ed2f931c46e91296e916537c9166903eb74cb39f41aef67759e3812665f8ce',
    '570f1aefe316b650626488c694358cf245b33d4329bf93b257bd5fc189028e689f2bbcf8bda512bf8ec2e0da28d5c5812cca',
    '329b14d35c17659697c555e2042412ee9484045089839548d089006dc0776c1f85584ac0cf214fd15441a0e7192a7829a4e9',
    'f94227ff18d9fbf723a58c1b9428fb29988dc61a65ac4ff9f5f7edcf7b293fac17da39c7daed817eca8ffa29dbead30b4496',
    'f74825de52aac53595a8623c9a2e771745391d950521c16938591027b81ceb04bd48b00a0184f5ea0974ea2413cbf6efc2f9',
    '94803f42ca3f8e948f549f2d13f1ad428cfe330a9e874cc12110c31a455cb118269b8f4ae657405e379fcbfe2c285f0ce080',
    'b5f7f8fc2995eb7f846cf563a374bedccfc64591ab82906079352f16280ece312788ad832e04689d0e0ea81fc8cebf12d8f7',
    '24f389ed13e513f0f761395acaeca5f8f65dd8ba874ce698f2e34e6987e8b653daf3bb06d20414e8ce613e11e4f3ef1dbe43',
    '40a9617b1ae56a27ca216848509faeb1e7eabeafbee87d5b3ea8dad5df4fa873a287e448fcaecef44b7797a3d1e672911e1f',
    'a749b21c25e9c35384cd5d84e983920c0f08e0a83b88bd2f1e800b20a58fecfc316bfc8fb0c247327f17d93e51be4c47af40',
    '73e74dc8b78e85832c3a3a25a0629fbe9a885ddbe63aa6c5271de4ab80a183b3cb17ea0eda6688de838815cc2ea4abb73338',
    'c7fd73c32b025eabe3f73ac807a1a9187c4777a1c20add4480099d89c99bc623f98abc98648b7c96cd46224df259923d3245',
    '13780fe17a475e86c71d12b4029f5203016a98c21ebe6bd6cedfb7da3e72807413657e2ed3efc3d7aff6b20d2092756d9414',
    '53f06a8c6f7b1f537e9d82bb912fa2a4a03da283f2216cafd69d9c06da28bfde5e681207f472285d2961354eeada2313f96a',
    '48e1bb65b99126cb792a8b71228b85bc816638f26e54d8672bb940e381ae3086153f7492255396fb0fa705ccb33164d90896',
    '280df499324dff081b7306a08592c2c6861505141ae7ab352978df960f0e29f3d7d6f6bf2c325fd490b137df8e5ea8bf8d0c',
    '60478df27c17f581c90496f9a797c50c76cbf370aa0cad0251d3053a45c0254bfd24fb6fb30e504872f210072053af4cb21f',
    '4747db99af3699af438e11b60762ca877abd2beaeb6c2f84401c2af3c3fa740c7cdde00c6790e07f1cd5bf7481fac0563996',
    'b2c865f2c22d791ecee2a7c4052e3608dda508015cd749f377b23f63d9ff30bb77c9c3474e1e0dd3e7a0a9f28a2397f9e17b',
    '314ce6d729bc21f3450cbc8a43897b23f3411c5ee687eda99dbbdb236862f915722b7b8e549b899c2c928362844ae15c3ec5',
    '0a618e9cbc5208eb62a08d03703007cde75fb3b37a21f593872fcbe047d8ce078829bf46494dcaefc2f80e8a68a5b47e991f',
    '537e4b7bfc8b55321f06719a667f5a283feca76e6b671ba769cafc88f2234e85f34c4afc882817a9289689e302f2d102f537',
    'd205aa92a096ba4400d9fd3c9f4f53ba899dd821ea4f21398133202fefa3a856caf79d8c29b895f26bf962caaf5346952fa2',
    'b43a2576505495af4e892ddafcba945fcbe7dbab634ee01adec6513b29bf561f0af71f549ba38d057201315d4a594e65926f',
    '21ec7284e51dd925063c0284ecff3218d94fd44ff3f934a5bb60d95f2648ff2fc53ab7be5a643e0ca07c519116ac2df37547',
    '3e8035647e58de4a991fb53f18a7e3380dfa03a2ccd112c813c15c6021e5634be2e09d62a0ce013cfb37cadf0b6d308799cf',
    '97664af57bdb284a88fb76feda323f6c4f07876ab627a67c883898f85eb195c999da96629a4ba14a912cb650749f155d62a0',
    '21022e017bfef8230ae332ecdfcce723925180cd63c291540b25c514bc1ae3dbdec794fff56be7f7537eb3ff08a4c7904227',
    '521748ab4a90189065214c8474bb35d040808b6042b54d3c9fe2983d8304c7a548962fc6ca4661e74074cbfca6567ef4325f',
    '88d5321f5a65be802e991fd5db9a2f04f2aa7cd0d04dda38d42aca6f7014f37aa4407ebb385e485112126c08a10a018f5358',
    '7c7b687c8400b1fc7f8c11e0c08671e514da25e5b7deb7f33bf201ac21f3c3fa06c8fce03e56a483722d520bad5f84861ab2',
    '7f1403a51103b03c25aed6f40097180128ef6ba192ffe645c108e00238277894a05f744f653ec41413533e409bcc8f390ac0',
    'd7839d1f3e07100dcaf7ed3519bf75a2d126401120364a4108b053e4e23c9c0fd729f9b5889e03bcc69eaf580ef08c0de316',
    '265853e614d327c50b5ca3eedbf94da40b2951afcab7869d2fbac6afa59df8ff5b729dc8c5d8e8018400a25ce28b05ea76a4',
    '07c42b2f231170092af6400aa0b0a1db14bd5ba2fb17dbf88d20ba653ec07d3b9f3f3b023bdf14d3ddde60dcbf7159200d8f',
    '11f884007a53902248abe82e308c773c8c1b0840c928808f8b936056d3f8051c89388f95c8af34990f03285f54a4056bcb7c',
    'dd910f600d991f9677483b1f5a283faacfc345a6a93a4fc0073511a408122cafe7e410caa3c5b894d2f0865e7eca3506014f',
    '2b7626685c2cc81720c59956ca5f47e607840256b840c431e82cc362f922a4b44176be101510e50a4af3ed9115e5eb43daf9',
    '5c8cb4f7c23c6c418efef6d8e752b4f4bf46f9dae1428db38ae40cc2ff1314682ed452dc424be02c3c17cce2b4383538c023',
    'fc7029ee04cbb5f8c0592751a3fc21181fbde79905618022a401b63040623a60e7b33083e8ce78085e53244c7e68607c35d8',
    '5204dfdb41a48f12578fe46788cd5579d2952b6c7be87d52ab0fa27ec44034f974bd9dd2229fafcfb50f8f34f1cfa3f78988',
    '9f07e350b5473474933a67050ae4420c9869b33c8ed65e3eb55c0868499e039009f8301ea7f098da67347c744d2b23d0b23c',
    '0d0dd93d50e68303ba6852be1d6419523eb3456903494db14257146d8bb7f7369f0c904ed841842647f183e73aee5980b694',
    '6f03531d6d48c319486d8efae9eaf5fd08398ff014cce323daea8398f2dd03d961e74b97414662a4cdaf2185de22678d42e0',
    '957ba5b88d8a20056a922978134dc1c72b86158b00976889f637002dd132ebef32ea8240047018264443db6d3e77c8613199',
    'ae6ce7a4a530e106b72623a5656f269732ad2d5534285a41ccde65559eb494ec9122a8278cc2f5f7e090d594cf1f6b579f65',
    'fb4a47fdaacad596420d07e01e2649f45e861c4307e3022191d4c64d55ede1b7d47f091e4975d8bedaf861bda717a8f86576',
    '812cadba36a620c0f91aac531d20a74bb43e9f966997e803d84634204b00b9d3d8c9a4c1329f802c1c7b76ec3c31ecd2b3b9',
    'c45305238576f90d2084523c1888d5a6d30479d349d35809964d26a6fcc4b175c3661dc78928cd365cdb4b3fc834e854ad32',
    'f53010f01ddfcb8ac20ca583a16cf29926d2d7af1383885ebc855ccfd50715f1b87b871cae3de0da436b3c94e1388608941d',
    '1f17420f156e59e429b59e9008e0fad11770a76cdf3f8111c05d38ebf06af092965c2fec9829a8d6e80da6fc40c61340449a',
    '9a01a233df3ba025a0eb14a94ab3bcb2280d12940530421776c8dcda4b27b3a91c2e1feb4c5303047e1e721ad96caf362ba9',
    '08c8fcac34f531c5d199ea67d22b2d50c27e62b9a9ed0771808cea4f980350538d18aaeb2e55f9f6490000100049444154f1',
    '3805cde16f19d9c02121f5bfb0fde7658378b6edf31aa08a381b654984d82ac89ed30ef0dbc0717b17cfa31db867a1fd6eae',
    '9a11e0b5506dda849fc027d107f01ce0958cbc4a970e1cf7adf564be65c3891d8034338385830474e03d2943f48c804683a9',
    'c0c93e0280e6ce021d4bec748979978561b5f88c1d258e1d0a037ce0f251fa8d10105887424038710356164732d88fa1a57c',
    'aa0b118f818e7512d2713fb81d0c157290d8fe5bca272013d03364b858a7a033b523318aa1537c41884ecad701e553eb14dd',
    '3312525bb0fdd41e3cf472c91cc9e70e75a58023e39bad31d84582c80968b38d1be80c3a0d190489879a11e035c153b72f0f',
    'edce718c1cc23c0fc074763c36b93a283f94b14edb27e0d3e08c46a01038623c86ed37fc02c8d3273d151b455e58c0dac758',
    'd8e24f3f04b3df7a07b222036858e686f596862d13437448a5b1fcadd7ff1b489efb5035e801fb6f24db0d8f0d749317b0ff',
    'ea37807ae60e4842b83c07590876840b252b0a4d2cd211a011e8e31ffb21187fcf455f2f44c866ee93b30fb63643e74b5037',
    '6f055811b4c7ea23073ffb8b089ceb9e4312a27a991f72641259028ee724c235e96fc76057910520e1da6221ced5ea6e5502',
    '5bc74ae22ca05e41f91a2a6d9f289f28c3017f8cd9f1800902ff8daf86c9c5170faa377bd10528bff8342cfef07d20e673a3',
    '48122548cba63d10080110107febbb7042740ccf269d78d77f805b3ff413a09fb96deacb25aa130824a442e9616a740d9d1a',
    '6e937dc7b741f2579e0f8749c43592632b7632416251d79f462f8fe10edc2ea5a012cbf4910110b66c640416cddeabde6223',
    '3f40fb366c13360703ef873f77daf98991ff22316c19c6c816913af5c614a6ffe0fb0703dfa5ed57ff0cc86f7e01e69f3012',
    '112761599b1999cfc02744183f3bc0bb24368fc103effc0dd0274f809e4c98632904921c117b4f0d625bd1c6228cea17028e',
    '32915821dd863130a9385ba540f285ed001e3a8b7647390d66e734331f50a5d69840da3083b63b327bf19862b0c2713fe53b',
    'd3cbca3da20c928538680c986353481f7f0cb65ff9a3b076c2f24ebdf5f5a0a753a4ee09cb5b8148450840e285110d9f95a3',
    '04ee556224f89d37833a36418f2a72aee99859bd649d851020f5329e748d8a351c4da23a95756045fe0c198863f0b8602881',
    'e2fa51113cde53ae841569ea5b403b9cf4517ec5fed92462e0a3cc27d68f2c599c3909a77efd759112b64e12c8224ffd975f',
    '85120101c80918a908b952d2be891b18450cee211ce4f12d38f5aeb75a4e3066f1c57564a95500937867a3234c51f81bc88a',
    'f295a5460008e63606b3c24e0470dbafb98d98b0ec5153db8748f6b072961a766c283f638a25ca3dfdf637b3ac7b36297dfe',
    '3938feaf7e822992f589d188eb61f64f65d3f91e03421cdf8493bffd26d0274e18314648e04c3f32312d016aafbd1d4df2a6',
    '21dfc5329fdf7be95cf57f6e5dc17bbadb0fd082002ff61b2fd6b65e1b3728df39452cfb97d6f9421449ec522395d2809dfc',
    'd52720397902ee459abee46fc2e4ef7c8f01c4d8b065023ef91598351f012008091e78dbbf336280109b10c17aff389112a6',
    '8e1601c81424a557296719e8c015e228dfdd073b6159ddf2199a1286e656b9de0ab8046016f9752521a1773edfc60dcbcc68',
    'c56059ffb11ffbfb30fe8ec7fa4a86838f7e1c66573ee9ef4f20909313db9ddf6ffdcc8f4179f573507cf41320cbc4709e2c',
    'f1feffae74eb3d7f686c6b65bc6bde7e46a4dd7ee97783dc9876e695dbc7e1c4effe26dc7ef98f737f258d3895659d47bbbf',
    'f61f7132e57906199d529a1a5148fa42429ce4877fa0b56c753083677ee73decf401343d8ddf01a99d9c40782fd14c2c3efe',
    '2948f1b9644fa8755e81a57cad219ea05a858c3bfea34166a097720d3b5f820e9c3ec61347ec78c4d49ffdb56f87ad7ff883',
    'bd65e768db7ef197de649c1dc6910f7b7ffc3fe1f96f79bdb1efdbda83759d78e3abe0e6dffb67a076f70d5b4c1296c97d22',
    '60f78ffe07fa131620d0d6d734d884048433d8eebd3ffe009cfbb5d7ad40822d3611efbcfc9f1aa7110d3c01058b2a3efd59',
    '509ffb3c946c8d18aec43a8a357de583a73bcba5b6cc3ff411100bf4712cd0c445800399ba840ce88748b1bd092182750881',
    'e502d59c4113f8237bd56f04ae500267c156ad35915351be3bb3474c58870ccafeb367e02402a94fe953b3397cfe9fbf06c4',
    'fe01a47b0790ecdd0589d7fae99bf0c5d7bc0122be564ba4603ef0d65f319cc63982a49b32ebc883039ccc721077b13eaa73',
    'ffaea917af61e7267cfea75fc5d4d89748313cf6aa571a0a77221191800094cc73c8e60b48eece20c172f87c770e12fb494e',
    'a5ce44ae7e047c325b408af9d2bbf6c0eb0ccb4ca8dd8810609196e1e0e64a7ce702a713a67cd310ed8152bd4ad14a2b2068',
    '63ac7068f0f3593231f290a8dfd8e32338f38e371b274d5779c886bf40c0470a4e1008720fcf089084ce08a0c5473e0637ff',
    'd33b7bdb94a065719c80418a609254bef7aece1255a13329a381be6b0184c0cff0a06bf1f40df8c24ffec24a2480e9c47802',
    'ed2e6212d935b1e994a8151180cacf0ee61678881008dc5e04a031c4fc0468ce8f6d4c116952ca4f07e625ae25797e42b3f8',
    'd12a16fa956208e0a7c007a4c697e73a3e6cc87c11cfe7bbe00d32c79247bf8965665fda79e36f42f999cf592a7114835489',
    '144340a1fbbdfffe5ed87fff9ff4963346df8293b74af6779c586b8287c4419634d83cc8e85da4ba894a1168f0cc2df8c24f',
    'ade004d4776982e5f80f81913012140c680278ba30f5707d04c0a21b013844d70299f33132d135b6119196d93f59005487d5',
    '019c07306001d184d0d0341c55a04ef9e067d9b4758bf2e48e7390f4a43b08d883f7ff2952230e100240ce2d9bc47b319be1',
    'f5c21c787ff3d77e0b969fff6267595c7f9a061ca0a3fb24af0b33bb27496ebb81450aa3814ea82d0b4371b0bb07bba43076',
    '0e84990bf0bb9a29337348406204a0193b3a535d24b74b73f425a26ece57903829b91ce62c3c1166810f60295f40e8990d4d',
    '4017d73034ad850011e55ba5c0cd7787e1577d0850a07ffdd6dbdecd1448834d7299af1706184c31b9957b0b7abf643da14b',
    '1f301333c2867d09e8140144adda00094a031852b4cc2023b0f2d253305120b97dbb93f0ce2fb083cec92202976fafddb18a',
    '2c39ce81a7c0b5013851b9bb2731e367ff20027e48f9e6ee1e7080939dddae644d239a36047ed623fb978625b23cb69aae01',
    '466ea8a4b0da2e012337df112575218089b58b63f87a93323bf5b3534519538ecea2248aa5ba0b8b24ddfab30e7df054bda5',
    '48e1ce1ae2a00e6bb7f725adab60142eba24cec26fac134857653464be45c2e07e681acc01ea0191954e10c70198a0c66e9f',
    '3ccb4c1a64d29c89dd59b62cac5dcd1d5f1a962903d3a777b245dae09355cccfcdbb7b8f5a65cf73fdda2858a2542bd968a8',
    '7d5733b8c1ec1c536c60aff794187a568d6b5f79ce62285ed5ec7cd3823ae5c7ef87a5b5ac80c0d76ceb12d634340a919b27',
    'ea9f19d35ea69970afd20e961d468e75b372559bef98b5f65090ae9493fe64dbe8a36c5d3b6db4adb4bef5a183127244537c',
    '3c3b1787a1f598a7e1556d7cc3f15e49f9b63dab07a24ac3e301f8bf6e50be8ba7e73ef3a00e193ec38645a0503210821534',
    '548ab27d134aad6c9b1ea8fd7aa7959055a896acc4970f535b45490185f6add5130ea6ab8012e4abca8140dbefa17c0d0011',
    'f20dd7025640ab0a52083b511703a2261357e19f74be456aab1d7c13ce9c3060a48bb215d2ea59fd257a76def79dd6517c3d',
    'c72cd8bac1c5122666ceddc4f8759725ac1deedde250a37c88c7653557eea27cf77a88ccd7e019e11a626038076891f95a3b',
    '820fee0750a2b0d1c13cab866623c97dc87c48b371eba6d20474d2f50ae5cec958dddf011f356cea48bdd460ca2767d2c84e',
    '2c518817bab13bebd355b4b08f4c37c2cf5f79e07b0a85fe1ed4c44538de0e39ea21e0ae5fb175b69e15301001687269096d',
    '3168ee6cdb0061dc7c7b127e9284a6870547dd82897605b0019e666e9fa7946d946d5f72a1e76205ef11a9992f605735e917',
    '890da8e4b0ae8c27afe8dd897ffb2f217bfeb9be1e586d5ddbf97830d1c21047fd5684bd8a226b1c2394f9bab2ba9ad1c441',
    '2ca6cb6f034587a6c11c000060d5fa7c0503d835bd4e4d802858fb58b3e9a5b97c160f44a51c403ab2132bfdcdac1c622b70',
    '9fa89e62084aab551736b09210c1ce5e52b06afa4d2f80554958cf9c0fde0468acd58b29764579e1789a0bf706baf6198828',
    '3f80835e43075807014671fc794d2689504fe9e92dbda31932676713fba5796eb7f287fe11951292d8397f66cfa287be1b8a',
    '52c767c451ac42a993656516dae9dbe3bff2f3ab818feddc43471638df4469176e78e2684ecd5ae3a2373565be43a61594af',
    'eb9c38e4c014ceb7ecad7738024831aec6b85280a23570a6d9bdc5f03714c801c05b4f91c74dbb397a80caa163a36d350761',
    '8c7acbb49a22ac4a7a62caf1710b5689a1d8c5e3bff873903e72bebf0004f6cebffe2528affc0564a5f3efeb68395b48a1a6',
    '693127e8ec420bf1f87c3a9ef2adcbfc2a5b53d920353e72423f8ac7c7aadb6108708a4ba15fbedaac305c44945fd9ab1ad2',
    '73673b8b4acf9c82b3bffd26b85789e4b7a8d4dfde6f1fa2e9e3c32602fe2fbc1e96087c9aa0a1c00d2706d8476fddb41a44',
    'c4ae9d585c352f6f32541c03c0b17305be7bd021f345cd7a20cdd457482870a7b3cae19e40fe1f470485da77ccf6bef489c7',
    '680dd9b75642203ffdea5f81e59f7f92a77779aea0b02b88680da10bcfd2dd0af1ea51f12c60a59d5f97f9713ee89037ed0e',
    'fe9508e062cb436d36d4012aad35b44be14b9c1c273a828a09f8af7903e4087c9e46b61356c2ced681a77c8828586b88fd03',
    '2b538b9d0fd57dddceafc3a3ca07ecdfe0b06007bc6fe8ae75adb90068281c4dcaf773025fc274a4c07fe28db0fce8273876',
    '20b1f3fb3cd56b953f9eb051d52c5d9d2376c9e6661a6ee7838ecb8dac0f71afe3019e133431a47cafe804940f0e738f8815',
    '77a49802ef5122e0bf0a65fe9f7d9c8345385c8bd609e6667692fd1696fd439d026b9ec1a1041179f874c5591b9c21b88fea',
    '15c314ce30ade907a861685ddb8523a2c401c9ede0712f123979767efe9751e1fba4a17a1b97c71145b4325995e6c7df432d',
    'dd5360b5ad8c8640315d312cbd325feb5e995fdfed2cda888ad35667bd6b2180976d9530f28d77328bc765bee82c831aa767',
    '7377b39a39da3a3aa375c3e5d22b929acfbb3ff5f3f70a6efef2bf87c5473ece914224f7293c8b621788edebd201df7edfb2',
    '3edfb369a869e73da9cbb7af559db8eaf6bfae11e32a4f6c9cfa11e079e0fd080dd96493097e88d95f71e3566791e533b7e0',
    '73684b030e2ee436d2b554559023c9f3c42e2ccd6c8835fa019eff965f6eed18fb101c32ae18e5cffdeceb18905c2f1eda9a',
    '715ad98d17c8a4b37108998b4c5adae014fb8d640fb0037e97c74f0732dbddf7360d420f60e85709394c97cc77f942a21c9a',
    '06730007dc36caafb8522cb35a130550224bd514074871f014a34f4e15e7196404488dbb183d866a403815c030cc27f92d90',
    'fb70dc3d0297e621142dbe204e44f17bca6c4a91da306f4686bcacc2c82060af6e4e44eb06e587e3a3d6d101dc4b7d354700',
    '001000494441543994f9ce0f00d04af921478efc0003d39af10010c97cc6055b990edfaf0098a050698ac025514180a0dd38',
    'ac27903c6acacecef1f628a4680d8831f08a604f9296a58bd9c220810d01733e7d1f8bc79c4031cbe7583dbab71caa027e53',
    'f67a034898a9e6c83a59819c2e9ec12d36b513e1fee776c173da967aa1e91c324b4356a7f538408489811fc0b129704a425f',
    '419a1741081b894b48c05bbfa8ca9e4e28cc9bb78121b72dad33ecf767533ed5507c9a89e3fd1626fe9e229239d48c175b18',
    '31c0412a36fa88e3ef95d998ca53be15ca0d991f04b378e083f0f7fc4cf477405864e1c3c62d70b97e3388902334657e4327',
    '1898d68e07a86ba3b1d61a28243d49ba356f7e1994a142e7c4e0b57178a2df22273da05c1a36dd358a95785ad187dc067de6',
    '26f69eb666912e344dbbb033612371c1202b8067f70d3bdf01d6523d38a0b9cd1f39eec0441eade462b2da6c92dbc021ee34',
    'e194d838091d59197e9045d32fb352b10e520d011e0daec97d443ee409b8e98450e6b9cabdb60a3048db051b4891b87879b7',
    'deadb03296c691e6e60941b2ccdadbfd850eedac09f8b421db767d809bd53353c486906540699ea185329f3d8f017b76a65f',
    'e22837b1412dc1d675aba8d206bfd0d4346d42e1f7298460d73080ca241456ecb558035c15498072f598ac650686941fc883',
    '9ad6baba1861439c79314569b740b301168ce18e2a4bbb60540d984a1950af76ab8279858df601a7267a5798805001816fbf',
    '665f43b50ec26c8601e0f60a1276a188df9e2e33fb1608bba58c4cfb87da6da7c30b625d9c0442d06c0d67f729b4fb161ae4',
    '88293df61c06e2509260eb1ebff5102092f910b1c348db5d018c90a22b952130ad4425d3f500d91e66ef6fbe11149136af9c',
    '2917d4d7e070818c0d28dfef119cdafd082d10cd8615768794915925ac7b97ae0bb3b905ed3be05610f11e4b76abba441b4e',
    '4558c98b4512cb1184e110a252c8edd4f44209d9332267fcbb5e0498caa09086cc5fe1f9ea499c5d87c50676bca540b606a0',
    '62bf2bd3100ee09d55da5a4ad65e0f267456cde7fbee39999d25766574c640e70d2b52cb0108f836cc0c56ed8e82fe0e6d37',
    '8054c27211d68d12565419b8ecab00c311eca6976e6f63089154430e03d34a0e40beb34c08ad0320357ccfe1e8ebd52a4835',
    '61d1a1c088ca0d2aecb9370500ecad176220c7fd88b57bdf9e363bdfed8594989fd5a2cd29c50bce8138ff3c23f7dd5a45da',
    'ac12ef39e8e578b73b96bea3edf0583926af23ef06621563ab20abfff57fac6e52584f64094e6c41e871047d383fc0452cf2',
    '0af40f9eada5063400b792c527ad7acbd1aa326c85d5643cfb75269536c8c6405ded47b547ff7786b3b80c8147adc5d71ec9',
    '7c083855b896c0462e1190a7affc5148ffeab7c161924037f7e63ff9e1de6fe63ff92a5057febf314d951d27dad5d413a569',
    '5f3521372c3504d335209521699480b26fd1f46d07b2d26e5c30242843408050ced71d509a97bd5cf190ce68cf3e577e595a',
    '05afee3c09ebf5d2a87d568f653f5804b0fb1442b2d63adbb513fb4308d9dc5a062102310041fbb9dd9117686b3fd52793ac',
    '75703a5bbd05fb9c612284eb7ade4a1101e57b5b7a45046404ac90d29c42e8f5416df7f0edb7025c4ca15eb104dbc71d06f5',
    'b4f9351a1c2ee867c80998492582f7091ca8aa1e3aa934a9f61eb62dadcfc1546681e0d9b849af2268d23a2161ba4ef91e68',
    'cc7e955f2ca17b3643d0d68c71ebfd1a94af03f1400a912a579b81855955ccb2b3bb62636a2a337964e6f135d4236fdc60b6',
    '537edc7fe3be158d4da88f2231b2b94dc9c2f608689ae6e8e272f93644d28b04bd083015221c9dbcaa437b5dc00ca6aa4caa',
    'b27ff286bfb35b9eb9c52006d875eddb9647dca4e8db5e05d8a347ca92eadb8685daebb69e775bb10f91f935ed3f9e7d1ba4',
    '7adc9bd4203e537b356ee69ed157f06f7dc0bcad9ce9346a6d840017207e7950d54e505eb452bebd67c58ef7d7efdf0e85f3',
    'f9881a0846cf29845651b46cdd7909bb12139f9bddcb73e8c43e42329a73e0f97c5dd5abbb657ee77c3ebf0f905ea9b514af',
    'c32416835af9d9c1f0d7c520b05a4c92d601b43a759a81bbe0369cf595e411e53b8aa1cadc2f6b9466adbfbafe142cfeec63',
    'd52f7658038ca899e2eb0858d2b26361bd73de1e97d56fe2707976bb95f9fffe7fbc7fafe9ac233f1c905bbb66eb37aa9f50',
    'ff83ff97b764d3ce14725e3d8a3fe08d294abb259d153310bbb7eb1cce539a1f5c8ba5b47f36791453cdbb88171fbe029236',
    'c3a47cd2b6d1c8630fa7a463ab385d2c41ddbae39a5b29bfde59a5cccee585f560bafd0d1ce5ebb8bd3a100177c17884bb76',
    '6c723f216a8fc7e53518a577e199f43978cecf97e3349f8e9265392e84fe752cfd2591efd9ed13489ab05d655bd89dc10bda',
    '599b77d7364bad79768dfcef48ad19d9b6b4011251795e54c010d5ec1aefc44976343a574a2a8fcab53fc6c05a30c5159059',
    'a7dcb4ad36bf7248bf2180ed2889b749f39db4f3fba99d804a79fea1a8760a010866fb7444510dcfa0302620d9ff6c0272fb',
    '322879b36a6cdfd8ec28ae82bd84c31f9452e070d8d6e5c590f626b2df2c83ae73d3dec48e1b6f67630359bc0ee571c0cf09',
    'bc3795faa7a0982feece46f9b1442c6ee44971faecee12f6f64ab8fc3036e3ddac58390ee0a5c83918eb1d6b066ea01649a8',
    '4402059d107b8e002aadddb26d65152a1e68a2e09c1b29d199a1dc4fc1d94d94123bf9c321d5c14e1c2294fd96df9a851782',
    '3b4d0d2d89e2a45d354c6db23a0297ed38132dfbe6df1390cedae7c14a4acd8e96c46d380150e92e811ddd2df32b0e60268c',
    '0cf2981f93288c32c8d45932e053bf6d8de504c2fda01544e5857cc5f9330c6095df198ca29252bbaf11c725d8f805f70357',
    'bad15ebd473023081fe31f1828e174326e15090d117015ff8ed97d01887d18072616a7470be1b68b156dce20abb5d320d300',
    '295aef9762870b709eb6446b1f5cc1dba05a1dc05320040363a78469174ec3060971e2bd80cc2613ca2c28256e404bbec858',
    '95861338a582d9a6639f65358801c574507e08ac6036d0fe741bb8fe707e126bc8791048692acd1c1e6f340176f30bb06cba',
    '327921d027c339111757e13841a2b447866afb1a0db1a7b26aafd6728fc04fae7c82216964dbb0637e10ea54056baa251541',
    'dd9783f7c460370e94ce93851e63530a2117f14a97aa13ce9346e15b66a205b5729cb0608bc0b14db0f2c6ca7c11c8b8602c',
    '82d609ebf316ac5724ec0bd7762da251d77c990081566ea84ed6388ab094e5833c1c07031d00b945e68b6ab8b46ee3541648',
    'dc7f6d7eb26e69f500fec8790e215a3d5d299c6091b9860db6bdc29ac449a9ab4934eb6ed701e70a759444e8b92225f02e71',
    '80842843ef94006d7b41873f1c090f330a9cc70f537d1b2c074031b0008e96b92164e8130f380118249068a82a65262a1065',
    '8cb344c71cc36d9926827c22007a8814d2996e4e8e525044595160e8b367a4b2eda31d6eeb3173c222293824051d28523d32',
    '1f022b410453adda297734754df904ab265a987b03556a6769dba519492ace19b40f020ab6ed7188ad381ff8195d11ea0a21',
    '4709daaf90038c73415bb87ab67f261de175de8d002ff31228d54f81b1008ea1132107daa18b3727bd61d41811b033db781e',
    '1cd6a8ec966996bdaad26fa7ca391daf0914ae08f81096eb3a0c962244b0755bc9c8214047144abf34e66334a01a64e181a8',
    'c09b76ad94df2df3bb389fc30eee37f9367c36690249e97559dbbe4680278a88f2fd85f66235f12dd6417b6ac81fb4d32a65',
    '37164880345ad3047500790bb182945634f3b7a8a00bda907c8723e821c8b0ac5dbd4fd50a132085c5ec8414e12ad75123c0',
    '2f93f25bb1d97df28ce9a22b052cf4eed590c1cf6a416c0a19965f856941507e5d9710fe6cea6571a22dd0ec78f6daf98d7e',
    '56c826c2f7c18f4d42d03e564cb5e9afdf7ace29acecdc222559dbf97db70dac51225d3ed70f80aa7f10c8fcd6f698fb9d31',
    '12ed1409781ff6cdc3ac5d096c2000fd7af875b0aa13ca0e2de69ae603d018d969503e40437bf63a81081419ef836f2a900d',
    'ca6f509aa7d50aa9bc6c0cca75670dd55c8476c059c3ceefa3fca09d203a66455d7da0232b035ada1b02d5f4cfddaba01f36',
    '9fe8f64b54e2099c98db6147101e9b72a6216d9f08a21421c025a05f0f1fe9b330b2a2d428102402cab2bc0a76997babcf1c',
    '209645c1f3868c7515b651beeec5ecaa5c5daf4fbbc7717d2df9a041f9613b7b281f8670865abdb5fa2acea3dbdb536b7f3d',
    '5ff37dd56f9b1fe7a6caabf37c49e1d72843ac1e30baa161b4a919c8418a10e0229898003725bc25f635890012f0a9ccc89a',
    '78b292f90021267a0a6ca198466782e74d4aaa537e8d12430af663a861f07c7e740f6bc8fc1ae5d7ea03a8b5a7566f3be7ab',
    'b747433de20aa2f16ed6d76c0f3cb920c704cd0492128853c170db7100822e85833d012e354400cd07903388fd6c580051bf',
    '12a91a894461e59f697422c0cc18835b281b20c8b78af23b388a865876b7d56b8a87d5b37a1001a39fb27500b37ece273aea',
    'f3c11a2de57671ccb8ff2deda9b517ff7f669ca46a9266ea2e398148092427d0188fda44102569cbb5c2c6f802c81944a620',
    '23c0016292582022ec218cf487eb9404758cb7afa1069c7529bfc15142ca87268586f771b9717b438aac1a6c2eb486564ea5',
    'ebed0d386017e507d8ddec67adbe9082a1d1cf5a7b3bf2b9f708ad0f03b1ff45aef50c39000582a47774f4abe0c6a6d21e01',
    'c2178fc3657d9e7f551e2d01b9ab37924c1db018e065911fefc37ca8757eb0cc0feeebec32a2fca83e8ff1517bdca0f4537e',
    '9dd2a0512e04b2baf57d4bff9b321f020e59950b2d1c0c6afd803a078bc62794f9717bf0eec348f528c133b599ddc2f3be66',
    '0b804dc02d6d4cc02a3544c025fe4f4ae048eb4f4bbd8b8ae024c9d1b790a891927f82766deebad0b57f5d7d706aa3dc4e11',
    '2294f91d941f52da5799cc6f02d97e57a7fc2e4ed426f3ebe56ac813253f044bb429d3b1da2305902c0056003fdb50002935',
    '10e022b762aa4911a449a1cd64a670424729b144275f36575a7ca44ff6ba46ad94f91d9404d042f9bd14d32df3ef899ddf49',
    '89b5f6ac92f93a2cb7ce31dbcaed684ff83e184f9e1c92f011c8ca392c334516c0d66ca2bc02c8f23f560029354400fd233d',
    'a080ebfa048cc9aba8376619738099d8277fd21fc4940fe04841431790a049f9754a83d5325fd7f2b9723aad048829326a4f',
    '1be507ed6c722a373c7d325fb7e40bca0d91e01ec9fcb03e14d47fb058da65cdf952dd4eeea2f23757703d7202b58b0051bd',
    '603d002760d1fd906975355577509e4cd26589da659917f2f7b0b6791706dfb7f3ab725adb536b7f3ddfba32bf7226c1ed42',
    'abf7e05c4909a3690959ae4e8ca708c29b46fe5faee47f00ebce9840fd086ca3537244a52912037a96a22828cb3194fb38df',
    'f18efb767e5c6f977882fa7701e51fcece6f8eab6df77fd5c5f2ee841020433f33b1ffbd4d0523d4e7b69f566dec9f521b02',
    '58317019cec10e3a5f91133c39428522532acd4a9da8023d0c6fc3cf160dca06ff6000e537290a220aeaa070f8fab6f3fd7b',
    'e7fe36f70bf41abf6dacd0019421f52f1001460bc5e6dfce8930a43a62ff94220488c5005d8f700ee01872827db591e6e564',
    '8e02069262c7110000082d49444154b9802cca2fe0d76fd7f541a975b28ff2b9f1f7edfc667bd790f9c1b8be1d85f31780a8',
    '7f8c474e20db50706c0f11e1b39dec1fa03f2c5c5f466b8094412c55855c6094d25c63f216ac7cefbe9d0ff0a5b4f343ca07',
    '33be3771bae637382e6dbc59a0f65e32f53be5af43fb77a9530700704ea10d157181852a0e28384dcd6ec9025e3988f283e7',
    '06c3efdbf95d1c236a4fcbf8d5c49042b3fce7e66a7e7b4680a723d715f56fa0ecaf9c3f0df64fa981003516c15c807481d3',
    'b059964f6e942a5d9465362914ea02aad4efc329cc275a29bf8392005a28bf9762eedbf92d32dfb647bf2ed3c5fbf48128d4',
    '04c971b18bcc1aa97f139180643f51ffa56a2f00b14a07a825c69a3de40257d833b8859c605696d7a6e534d7c578345d8ed2',
    'f97291abb763db7e1a5b7537a2883aa5c16a99af6bf95c39f7edfc5a7d9a633d7f7a592cdf0ef36c399d66cb63fa6e01d3e3',
    '258108b690fa49f3f7b2ff8956eaa7d48a0021a65cc4eb0bf0206a924fb32828a8862c2f771745b99f8d8be3599ea30efafb',
    'c80f5e8e8d7beabe9d1fb7bf9eefd9ca7cbca731fe41a98adf1fe7e31cc649b15720e5e75b08fc9d9259ffd3672cebaf64bf',
    '182a026ac9ca8e4b5e149c81edb2b83a2ba7a3b22872043b728212398128e5956229be0f1bfd4ea1c5a2a27c71dfced72ded',
    '6d93f91d946fcf14eaff4e25c5f72562f1b1d9bc58c2949614cd8badf204d225aa69db0bcbfa3f6d597fb7ec07df8a9e54e1',
    '229f05ad1c02b823afc37692c17e929e9f26c97294cc46224d96f374035d4679b1489363a373d8f97f81adfe5ec3f543595a',
    'b702b4a7b44886ea9812c35134ef35347585309fae28af5e8fecabafcad75b6ead1d916c3e44be7aa067752fe84759ff1b3a',
    '777f954d3dd4f649e12399cf6c9f291f81bff9f912ee3c581ad64f2b7f2ad62f7a90a01701ea48700939c645785c1012207b',
    '913b7027491f4624c867892c4e25f3f1412a8b654288b02817a9d8989e16427d17f6e43b31ff4bb0a469c44ea396388a05b3',
    'e4b9e2db515345edde9c44504c7bbe580cb4971b51b87b37345ffd7dd09ff07e60be9904f15e7cff0109f2838be5c10d76f2',
    'a09d7f808e9e0d9518856f8af27ef60002fd9aa17c2ff72faa21c08fdad797b4e7003c5d2c1d125c4324c8e0aecc1e212438',
    '480e8a51b2558ea59c2c128188b04044109b79225426739c52c4377f5debf24552261710c5bf19a4385b37899a14758f281f',
    'ba286d2827aa73867bc331ec86585f44887d5c6af1e75aab8fe2e0bd9fe6f46962877cfbc6bd3b6527cfdee29662964fda3e',
    '297c24f39bc067b0ad02fe6004a823019d2fa338d846247804cee1b33d79032649f2f05cca22c76394084404315dd27d026a',
    '5b0a5dc8c5f14242994aa14a64c2994079b62994fe162992d3f8007ba11fc01a36f0780029037ba3b77070c6212556242912',
    '1cbc04079142e779773e4ddb6a02ad4c13e6b9d171e857a5686111455ba7607e5571da4ef9628677b4ac83d6b3f102327c5e',
    '68b326bb1466a12dad59c3e7488fbc0a44f373617eff34f8e964e9c68d5ce67b987f4f687d4bd37a1b01b7b13db70ad03747',
    '257c6291a87d8ae11b173493972a9ecfa7295d9ad5e3891d74ed927b973c7ce4e4213b9f4c3dd2f6af4d758ded0f067e309a',
    '6b2181cb87c74571059e9617201724129e426e90bc704ba23e6010a19c4a8308b99ca902af0bb9a11f10f3f1121102db887c',
    '4de891982885d38b74ad09dab0c0eb318c210755b54f67dd6db51b70d1c638b9d6d177d112f7811b283757d08cfc49bb6d57',
    'f2e6eb2805ebf3c7bcba0acff86c411762a9e919e414b8b9d473bc9ea404e444cf08afd391da2080674b45b37a3cb1e3004f',
    '1e3e47f5e4e67d102d34aff00d63fb615a0b0128d591e0121e5b28121e8799b80a07f23c9c158408f2d19302750344840551',
    'bc206400bd8174944bb18104c3009fd0823a3c8ff97e86c71469738e44e57eef88a21127fed78f00c2cbb95651fb27b5b62e',
    '6aefe98b0821c6d09aea3f77315eb1d942b8174f7d578e09ad56c584ac05a60ba9f92c99496913bb4f2b7770767d96ea7d7c',
    'be89d4be971c98600e8ae723564fb37a34b1438027f72e79f8a66e8af7f0c0b7dfaf9f6a4860cf1789d3e131c32317a41f24',
    '78968f2d45b2d8426e502053a5a3ac0ebd2918295469ca41c03372f88a0880c71af51bae0be18f9b37d281aa80dffd594f01',
    'f53460c78dfa7e3c77edd92cd136f7bc58334979c50e2fda486ce83647ef22c02986ef4e66ae89da693e9fa6741dc54f6d6c',
    '5f45f554f4a1806ff31c2ee9386f84089711117036113e853a420a8548912b10329ca587cb5362a7c8c59972299eb148f100',
    '3ebe8d487002cf772c326ce3b1ab361bedabef74b1a7cb617d68fbceffbe657313c7ad2406e61eb427da82ade315efb242e9',
    '7862bea13d40b679bbb6dbb427bea6df55798062f6286c8b42b789ca29809362f8285db7c19c3c9f8f29a2784a4ff8ba0f03',
    '7c9befd9a56e44a0542183e30c571121cec37920dde8ba430a782e3cb55c8887f08a90839ed052e61b8824aee0d33d6d2044',
    'ea7a7712fa52ff5b5f7e57ee241b36e87e73861d5449cdaaab6aadde1780299ce2f6af8259c0492b78c89943c9039d524cf1',
    '940e0bf820ffbd491d88105c5fe4b343882b88101780b8442e1eb11f1ae4a04ff93f5c5bf89813e8fe31f7d5e97a9e1faa9f',
    '6747a36735b83e8d2db0afdafb3458a0416c9d925bb4c1ec9d2e42a0537a226acbb3057c50cebd4fba596e0b42bc0c8f9de8',
    'bb8a5bb4a72bcc45e274019e457a148e26b5acc08912537598ce04f761dcfed100bd56e6d126dd5e4757bdb5e72f83c3a59d',
    '23ead7997b04800bb5729e70178df28f02e8b5f2bff4490faff7cbd2be2348439d32470aec8e3abf3293feda013ea72f0770',
    '87a4bf040000ffff21ed4e160000000649444154030009954cdb7d7f55aa0000000049454e44ae426082',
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
    Printf(pluginName .. ' ' .. PLUGIN_VERSION .. ': listening on port ' .. port)

    while not state.stop do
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
    Printf(pluginName .. ': stopped')
end

local function stopAndWait()
    if not state.running then return end
    state.stop = true
    for _ = 1, 100 do
        if not state.running then return end
        coroutine.yield(IDLE_SECONDS)
    end
end

local function Main(_, args)
    local allowedNow, port = readSettings()
    state.allowed = allowedNow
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
    local action = settingsWindow()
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
    MA3RestAPITest.decode = decode
    MA3RestAPITest.encode = encode
    MA3RestAPITest.state = state
    MA3RestAPITest.modePixels = modePixels
end

return Main
