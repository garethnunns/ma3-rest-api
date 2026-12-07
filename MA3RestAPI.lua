local pluginName = select(1, ...)
local componentHandle = select(4, ...)

-- MA3 REST API: serves the show over plain HTTP for other programs to read
-- and, once allowed, change.
--
-- grandMA3 has no network API that can read a show's data (OSC takes
-- commands in, the web remote is a picture of the screen), so this plugin
-- answers HTTP requests from inside MA. Reading is allowed unless turned
-- off; creating, changing and deleting are each off until allowed.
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
local PERMISSIONS = { 'read', 'create', 'update', 'delete' }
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

local LABELS = { read = 'Allow reading', create = 'Allow creating', update = 'Allow changing', delete = 'Allow deleting' }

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
            '\nReading is allowed unless turned off; creating, changing and deleting each have to be allowed.' ..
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
    '89504e470d0a1a0a0000000d4948445200000080000000800806000000c33e61cb000000097048597300002e2300002e2301',
    '78a53f760000200049444154789ced9d07789dc599b6bdfbe7dffd934d3624a12660e32a4b56b59a8d3bd834d30c98de7bef',
    '24b4c4e04e31362eb2655996d5a5a3deab2df70209492090b2010c0603c98696041c12fe7bafe79bef3b6774a4737464cbc6',
    '6c74aeebb904d98de3a3e79e77de79e79d990103bef40fffd2adf85fa601a1f44ff389c0dc59fceb3f85880492affc2784d9',
    'ddfd4266f27f1cf9c268165ffb4ac9d7c3f7d1f78d048eaf1610dd981e6c74b0a137f17ffdca348a99c5bf49337ba1d3efe4',
    'df0fa56686f9bb0c0825f7fb755277c08402e2f084218ce933bb31db35d86fda73469366f1ff26e5043466115f0fa7e4597c',
    'a357ca3cb81ae3e3eb9d14f4f7b5bf9be47def01922f089060280e5f187a30dd1dd9b6d9b6b99e31f14ff31f52cc2cbee929',
    'ea49be15ac61b3f8cf1ef5dc97afa8357ccb91f5778f59ce373dc5e799efeb87c782e4f446178a602042c1f0e540608dfa10',
    'c67ba66b647b667b26473d183074c842be2d25cce288418b3962e002be337e01df19338beffab5c828753edf0ba5e4591ce9',
    'e89943a3d4657c2f9462b2f8ae5f8b8c0666f01d69500e47242ce68821997c5bf203e34222383c2804843f428403e1d04683',
    'a0516f191fd38de9de68f6cc96c99ec18e71cf7064e23c8e8a7f9aa3a5f4791c73f23c8e99348b63273d15d084b91ce7e8d9',
    '9e95fc2cc7253dc9f7f74bcbba577226c74524f77f3f7539c7c6b8d23fa767714cfa128e89cfe06829f1398e4acee4c891b9',
    '06180f0e1b0a01d10506934f7cad532279e8a241d0a8b746bc6dbc46ba46b94cd7c896e132db33da31d835f5a427f9fe98b9',
    'fc206d21c7a7cce10429792103a5a4390cf234f66906252ce0c46eb5f810696537b2ff6fee3f472f6790ad984c06c62c61e0',
    'a8159c20c5ade6f88495fc20698d012b35c700e28091cd5182424024e470c4b07c03832283720b3f087644e8120d0e95f96e',
    'a8ef64fc937c4b23dd365da35a667b4627cf32e6cabcb4390c4e59c090e4390c4d9acf3029fd49864ba9f319e1e81946a43c',
    '495428253fc3c860c5f6564b7bafb80ca242297e3523e2971925ae64b894b49c615272264353321892b69ac1512b0d3082c4',
    '03435008081b0645061b840102c19b1a0efe941014f267f1b56477d43ba13e936f68c427bbc66b2e1efb34477ba66b548f9d',
    'c3a09459c6e8f4d9c6dcb4a789499ec7b4f4795c913c8f7b53e7313f652e19a9f3c84b9b4f65ea7c5a53e7b3c3d58b290b79',
    '454a5dc86bc90bd893fca4a5a73a6bb4a7a783b4c828497ad6d2624b4bd893e86969909675af8465bc96b08c57a4c4e5bc18',
    'bf9c1d52c20a5ae3575099b082bcb81564c4ad627ec24aee8d5dc115b12b9996984d8c6011201e18d16b18346a2d2724ac33',
    '308ccde3e811991c39b03000827ee70316f1f56ea341df4682aee66b1e52462ff335c72bd4071baf919ee49a3e663ec3c6cc',
    '262e6d0e57a6cc6551ea6c5ad3e7f27ada5c3e4f9b0b69f32ccd87544f0b2c2d0c28457ad2d253969e86644fcf046991d168',
    'e9594b8b2d2d81244fcf0569a951a2b4ccd2724b2b20c15686a59546f1d22aa3b8957c1eb78ad7e333698d5bc9a2516bb832',
    '2e93b8a42c86a5641b18141904c2100f840cbea3a94139c2004583c6a0dca0ef20086dbe97e069d42ba153a8778c9fc5f11a',
    'ed27cd61e8d80524a5cde6e1d4d96c4e9bc367e973204d9a6be99fd8fc7829d3d26a885b0db1997c169bc9e6d82c1e8e5f43',
    '9222830dc2b06c8e52e2a86810e33389e24180a04b25ef6b0a359ef90af94af034cf6b8e57a857e2367e1643d2173039ed09',
    '0ad29ee05399eea9df7c7a34dfaf2ca3d8d57c1a9745c1a82c260fcf66484c2e0395272847507ea095837f4a68eccbe9c05e',
    'eab9099f6dfea4591ca190afe59a467dfa2c4e1c3f8ff8b427c84a9fcde7e9b303c6f79bcf7e99ef688dd1a8357c1e934d56',
    '5216f151399ca868a0d583a6840417820182c0cb096c001c08f677f47be6bb099fc27e8267fe531cab046fc21c06a7ce6546',
    'da13ec768cef379fbe343f56caf66b77c23a668c58cd60258a312e048a049a0e9c9ca03b087a1705bacefb5aea7973bec2be',
    '33f21772bc13f29fe0b6b427d8d76f3e07db7c62d73afa5bdc5aeed69410976f2281a60327275062d8e12e11bb4c05fb39fa',
    '65bee61865fb4af834e72bec6be4a73cceed694ff045bff91c2af31d8d5acb1731d9dc3e228fc19a0e94132831d4ea20b996',
    '6f387582fd8b0241a3df0dfd9af7b5d48b9fc5d14af834e7bb61bf7fe4671c5af3637360540ec4ac655fec3a66282750cd60',
    '988fa3b44474f2016f2ae8e85514081afd9966f43b3b570bf9b6e67d2df59c6cdf247cfd737ec69763be5febd89d5444bc56',
    '07c9f91ca77c60888f6fab62b81f51c005c01dfd2af33aa3ff4933fabdd0efccfbb359d31ff6f9b2cd7714934396970f682a',
    '50c55051c029197bb90091021034f7078f7e1579b4ceef5fea715898ef0090cbe7a3f2991c5dc020270a1472a412c2d051a0',
    'a7f06f8f7e77ee57895759bf2a7ce9b329e85fea7158983f2ad70180e875140c5bc7504501ed1d741b05c24f0356f8b78a3e',
    '69b3f84f2dfb34fa9d6d599577fb2b7c1c4ee63b00e4f2697c2e495e14d0b2d0bf22b0eb02610170c3bf76fabc75bf2a7eaa',
    'f32bf3d7dc3fe6091ee9aff07158991f93e7d7c329850cd18a20d1c751aa10aa2e3029a269a0bbf0ef267f6ae050c54fbb7a',
    'e973d8dc5fdee570345fda9c94c7305508d38b422483dd03d079fe57d957e17f9815fe95fc8d9d476cda6cb3c1d3bfb1c3e1',
    '657e3e44e7f359fc1a62bb4c03de1e41e83ca0ebfcafec5f9d3d5ef857e74eda5caeea379fc36fe4e70734328fab541d740a',
    '43d91ce5af093486cd03acf93fb3f3fcdf29fb9fcbb3fd239fc3d6fc68a98045c9ee6a203e8fa39d3cc0d74d1ed00900abfa',
    '17d3cdfcaf1e3ea78d6b36adfdcd1c1ccee64bad89850c5765b04b1ea086916e13c11009a0367eb4e5abe59f7af8dc36aefe',
    '4e9e5587adf98c2ce4b5f85c46280f48f5716c8c8fef4655f79408f690003addbb4f13d3dfc3c7e13cf23d003e4ff4111355',
    'cc894e225819940876d865e1ee56002a0065f28d216ef9d74b00d5bddbdfc3c7616d7e74a1d1c822a68df09944d02b0b3b05',
    'a1c660001c087a5e01a86f5f2b80be6ce04c7b06523d2d0ad2b34629d2e2de3770262f331a2d2db7b4c2520624d95a19d0fe',
    '167912d6b8ca368a97d65acab1b40ee26ce55aca83584ff946919aefa8982b87bb05216d11f7b012e80c80b701a4b62f9de2',
    '710e72cc6168f27cee3b50f3d39e364a5f04699e9e85318b2d2d314a5d0ca94b024a71d59df9c94b034a596e94bc1c52332c',
    'adecac145bab60b4a74ca3c45590a89f99e1cd4f708d4fcc76b5d62849cab1b4ce28391792f360b4abc45c48ccb3940f09ae',
    'e22cc5160414d6fc222702dc3bacd8ac04048056025d36863a0110b4ffaf25a0cef009005500755a478736f6d77cbff1cf18',
    'f3c73c0b6317c3b8e78c26785a6a347e299cb414c6b84a5f0aa9cf19a5c8f0e7ba9a9fb20cd25640fa0af373cc4a386995ab',
    '4c4bab61acadac80d2b3206d35a4ae86e4d590e42a717557f31de3b302c68fce86941c485d0729eb202d2fa031f9960a20dd',
    '56a1a5224829745504a38b20a910928a20a110e25c00461586359fa842e60f752b823a4b30a8caed17ec7e29185403c83100',
    '04978053e6b0727fcd778c7f064e92e94b60c21298bc0ca62c875356184d5b693475259cec6ad20a98b002c62f8731cb207d',
    '19a4c86c7bc4eb3fd3ff6d058ccd809356c284d530290b2667c1c9d946a7ac855372e0e4204d7135290726ae85716b61ec5a',
    '18930da959909c0549325a206459c6afb18c5f0be9b93056ca83098546130b6152b1a512985802933d95c2444b135c8df7c1',
    'b852185b0ae9a5905602a38b21b108e28b20b6d085a01bf31d008ac8700028e684c1ee523034004135000780e50100d4fde3',
    '9cd39b47defe9a3f769131df317ea931fcb4957066269cb51acecd363a475a0b6767c3f435707a164ccd849357c1a495304e',
    '235c237d79c078fdb3cc1f27e3338de9a764c3e93970462e9c956f744e019c6dabd0e8ac0238ab10ce2c8053f3616a3e4cc9',
    '8589eb606c0ea40984359024c3d774365fc6a7e618e32714c0a44238b9184e2d85d37c7046194c2f775511a44a4b5570a6ab',
    '33aae0b42a38b5124eae8049e530be0cc6944272092416bb1014c1a8a2aee68f2c86a86272a3550bf031b013006a16ed520b',
    '08530452e7af1f80f954edaff9e397c0c4e7e094e5c678993e231b2e5a0797e6c165f97065a1d1e5857069015c9c0f17e6c2',
    '7939303d1ba6ae86c9ab60fc4a182b1064bc65fea4d5c6f833d6c139f9707e11cc2c864b4ae1f232b8ac0cae287755617459',
    '395c56019796c345657061199c5b02d38be0d44298a2d1bc0ec6e4408a46fb9aaee69f94e71a5f0467f8e0ec7238bf0a66d6',
    'c025b570591d5c561fa4064b8d70a9ab4b1ae1a20698d900e7d7c3b97570660d9c5209132be0a432482d85c4120b8020f3a5',
    'e8622a3b01501fb429140a804e45a0459d8b40a90b68db5ff335eaa7ad30235ec65f920b5716c0f52570b30f6e2d87db2a02',
    'baa51c6e2c836b4be07219990f67e7c069d93065354c5c05e3324cc8b7cd9f9e0be7171ad3af2c83eb2be1a61ab8a5166eab',
    '83dbeb83d400b7d5c3cdf570631d5c5b035754c14515709e0fa617c35485f33c18bb0e52d71ae383cd9f5a6c46b98cbfac16',
    'ae6e84eb9be0a616b8a5156e6d33babd1d6e5fdf59b7ad875b5dddb21e6e6a871bdae19a56b8a2052e6c8073eae1d46a1782',
    '7248f620288698e2cee63b11a088b691c5a61834c82b06f501005b23cdf6edb0ef99af517fc15ab8221f6e2881865761fb1b',
    'b0f34dd8f5263cff5640facfa46dbb61cdf3704d295c5a04e7e5c2e99acb0541a6913df2657ee9cbb0f10dd8f6266cd79fb5',
    '0776bd6df47c37dae56ac7dbb07d0f74ec86bb9a0d08332be0ac5298e64270522ea4af33f2c2be46becc9fbd0d5adf800d6f',
    'c2a6b760cbdbb0ed1dd8ee6ae75e78efafddebb58f60fb5ea36d7b61eb3bb0f91de8781bdadf829637e19266985603e32b20',
    'ad0c124b61940780ad12e7e7d62e0054f704407019d805401733e87c7eea029e8f74a9e7257c0afb9ef93373cca8bfb9141a',
    '5f25e2cf17ff1f9edb0a37285c171b08cecc81a96be0646bbe3f371f2e2d85d73fe0803f7b3e8607350aebe0e24a38c707a7',
    '29892b80f102210fc6e79bd1afb9febc4a28f93507f57373079c510b93ab604cb90120ae04624a82cc37dae500501e0280ce',
    'dbc25d01700e802ce2bb4e1fc0d30c722e6258c0cf7b63be123ecdf90afb9ef9b7fa2073bb31b5379f3fff0d66b5b91094c0',
    '8c7c3823c7182f69cebfb804aead80dd1ff6cd2ffced4fe0471be0fa7ab8b41ace29331068c4cb782fe1d3e89f590d65bfe5',
    'a07e6edf04e734c0293530b60246fb20aed4022060be92c017a3f289120003f3396ebf00b0f7010440ea025e8ec4fcb1cf06',
    'cc3f639509fb9ef90bdae1b3bfefdf2fe0ed8fe08106b841495b8909f732de4bf834e7df52036f7dd477bff4b73e3610dcd0',
    '602038af1c4e2f3573beccd7e83fb7c2247b150719803b37c3798d30b516c655c2e83203c0a89220f3f5d3c74b513ea2b41f',
    '30d06a0ce93d00cf7602e0379198af75fe946526db57c2a7395f61ffe17a78ffcf07f64bf8f93b70779d49ee2e2f859956a6',
    'afd17f477ddf02a0cf3b9fc0c31d708332f51a384f4b38450325895a35541e3a00ce7501186b011053dad9fc28fd7b29bf0e',
    '0b404718003aed04da002ce4b550b57dafbc3bd64bfa32e0dc356689776309dc5b0dafbcd737bf889a57e14e17028dfacb7d',
    'e6a7b2fd7b1acdfcddd79f77fe0c0f75c0750d708920a80cacefcfab32001cec29e0d64d30bd0126d75800f8020078e63b2a',
    'e1353f0015413b82fb0b40ca42dee8c97c27f4bb499fd6f8d716c15d95d0d687bf1ce50f99cf1b086eaa3620dc586d96750f',
    '34c3db0701006f3a7860035ce342a0259f46bf7461cdc14f026fe880d3ea614235a4564062198c72234027f3251faff73900',
    'c94fb23bd4aede1837f4abbcab795fa15ff3fe6de590b30b7acaf95a7e0bab76c0aa9d462fbd1bfeffff2f7f83791be1ee7a',
    'b3be97ee6e84875a4dc8eeeef3f917b0f6e790f93358fe023cb70b16ef8425bb60e90bf0ebffeed984373f86fb369875be0a',
    '3d1afde756c179d5704d13dcbf111ed9028f6f8705bb60d14f61e9cf61f54b50f49bd07fee5b7f86b5afc2aa9761c92fe0a9',
    '1761ce0bf0d82e78703bdcb119ce6a849335ff57414a0524b800449776319f113eded82f00ba34830880c57e00deeccefc34',
    '6ff46bc997016767b9a1bf34b2a46fc79bf0781b3cd6028fb6989f73d7f73c97bffb093cda6ec2bea4d1af7f0f05c0dffe01',
    '0bb7c2e39be0e10d707f1bdcd30af7b69a25dfa31be1e53ff40cc19e4fe09ef5a6c2777e75a0b47b56a50161661d5cd90837',
    'b49a22cf039be1273b60d1cf42ff99fff511cc7d011ed901f76c314bbeabdae1e25638af094eaf0f98ef8d7e2ffc47fb3a9b',
    'ef02b0db01a0ea000070ce02ba003877ef0980a00b99523d00acd1afacff9a2278a006de0b6186f779e30378ac19eeaf87bb',
    '6be1ae1af3f3c14658b8113ed917febfff8b77cda8ff610b3cd4063fd9101a807dff802736c18fd6c39dcd70738359e24937',
    '37c25dad26d97be58f3d4350f53bb8aa112ea831e69f5a06d3cae154e50502a1c69474af6e3615be07b7c082e743ff79bffd',
    '101edd69ccbf71035cde06339acc9c7f6a1d4caa0e983fbadc8cfe50e63b0094b17b503923fb1680a7782bf8362e07002dfb',
    '9e0bccfd97e4c14d3ef8c53be17f891f7d0673da8de13757c2b565708d0faeaf805babe0de7a58b50bfef145f83fa7feb766',
    'e43fb61e9ee880bd6100786403dcdd0237aa06afd15a6174590d5cabd270333cb2115eed613aa8fb3d5cdd64e6fe332b608a',
    '2fb0a337a50ca60a04fdf90da6a47b6707ccde15facffbcd07f0e036b8a5c398af517f5a9d49f8647c7a8509fb1af9b6f97e',
    '002cf3a3ca60b88f376d00d41514ba2dacb7005857b1a97b678c15feb5a37745013cd210fe17f8f72f60c57663be8a3b5794',
    'c0458530b3102ed29ade0737098206a8eb21b9fae35f8df1d29c4de101d0e8bfb5092eaf860bca4d9977ba2a7965305310d6',
    'c35d6df0e826f8f59f42ff6fd6bf06d7371b004eaf30dbbae38b614c318c2d81f1aa1554c0d9356693e7960df0d8f6d07fde',
    'ab1fc0dd5be0daf57041339cee8e7a65fb29e581516f87fd50e68f907cbc7560003cc77fea1267dde36b01b027f81e3e8d7e',
    '85ff894be134257f6be1ea22f87153e82fab84b0fc2578b0c18c7c993f230fce5a674abc67b91b3a82e0d61af8510bbcb837',
    '3c0073361af3e76d86bd216a0dfbfe6ee67d157554de9dae1a7f119c52642a7ce7949b75fe4d4d26dbcffb55e8ffcdc6d7e1',
    '861633df0b008d7c99ef3573a497c004958fb59fa0e2553b3c12068057fe6412bd2bdacd5a5ff3bd67be67bc97f1f768be51',
    '68001a7b0140521000c197307a004c56d52f132e5c07d795c2ac96d05ff6777f34c99ee67b85fc0bf23bd7f6a7ae35bb7a2a',
    'f25c5709f734c0ec0da193c9fffed4182fcddf121e00257cd7d699d12fd3276b0fbf0026aba6afea62255cdd0077b543ce4b',
    'a1bf43d3eb70636b00003571a4a97ba7c074f0a89b470d1d532bcdb6aea6811f6d0b03c007669daff0af797f52d052cfcbf6',
    '43cdf99dcc2f3f0800e832e5d14ff176f00d9c0e00cf19004e57cd3f176e2885d9ada1bfec2ff7c28f9acc3cafcd9db3738d',
    'f96ae6f03a7904c1b905a6c073471d3cdc1a3a2114000bb718f3176c0d0fc0ddad66836746b919fd13f2cda68eb7aba7bdfc',
    '2bb4ac6c85ec7000bc6101506942be46becc4f2830ad5ceae65143c779f57095561a5b43ff79bffa13dcbcd164fda7bb6bfd',
    '9e967a21cd3700ecf10038a188effb01a83d0000929fe69de0eb57d3161b002629026419006ef4c1ecb6d05ff6177b4dd6af',
    'b95ff3bd46bfba78d4bba73ebe71ea00ca365d3c2af1aac2a72c3f2c005b8df90b2300e02a170085fe090566676f9cba80dc',
    '8d1d2def6e8d10808b1be0340f00f5ed1518a9872fdd05e09cba0801d81400609c0b80427fafcd377a7bff01c88c100075f4',
    'aa8b571120c30070b1d6ff65e101f8f95eb857cd17e57081dab0d69a512ff3d3d4d3a7b6ae35a69debe252b8a1daacf1fb0a',
    '007f04283600783d7cdadc39db05e0b6b60800688399f52e003e0b80c200005304407d2f01680800106bcff7919bcf888a83',
    '03c0dee08b97d5baadae5d3f00f90680b9ed610078c72cf104c0f916004e045865019007334be0baaa9e01786a9b0bc0b69e',
    '0150a67f41a599f327b9cd9b93d402566a2a7baaf2dda91ce0e5f000dce0015065e67b0780c200006902a0d202605b0400b4',
    '05004816006511247c5dcd677839eff43900a39fe1dde05bb7d5afef07604d8400ec85fbeae1ba0ab8507d74ebe064e50059',
    '306eb5f9a9ee5d356bfa23404b04006ceb1980fbd46ea5326e9559fe9dec6eeb4e551fa0a6a41ab8b119eeeb80756156010d',
    '02a0152e50ab56a50b4071000075efa6f92c00da220060730080930440a505402fcc7701d8db0580c6be0020e8ca753f002b',
    '3b03a0024fb81ce08146b851bb6825663fffd41cd3b6edb46fabf74fcda045a691f3963af8619824f04f0240b5f76de66748',
    '00fe010f6e809b9b4ce147fbf8d3cb4c23a7d3d4516346ff1dedf0d066d3c215ea53ffbac9ec95e16bbd3fce67dab6657ebc',
    '0028b600688800800f02009c26006a2c00ca7a69be54c9bb7d0fc02203807ddfbe03c0320b8002b8a93c3c00bf54f9b6056e',
    'd32f5cbff86293f14fcf33615f235fe66bf45f570d7735c223ed3d03b030020054e5bba335b0a37761155c586db67365be1a',
    '37b5a1a37ebe709fdad7e0aa1638b7d6247acaf80580cc8fb501a8b200d8de3300170980460b80720b80c8cdef5b00e29f66',
    'b00bc07bc18f2de8a48e1f00b5797b00ac0ffd655f7e0f66b5c3fdfa85ab045b61f6f495f15f546a8c57ebf675ee16af46ff',
    '131b4d5b585800b6c393dbe1ddbf8406e0f12da6c8a3659eba76af6e846bdc0ededb5cf337eda1c74ff5ef4d856f7a8d49f4',
    '94f029ecc7da00945900b4470840bb0540950540efcc3f6800bc1ffcd2861f805570a607404578005e791fe66f841fb7c303',
    '4d665fffd65ab3dcd37cefb471d799912ff367759875fe5f0e1000ed062ed801b3b6c00f3bcc8ede9deda6e8a339ff479b23',
    '33ff837df0a3ad70819680d530a10c92756aa7d802a0a4330057f616805a0b80f25e9bcff02adeeb7b009eb500586c0e6a0a',
    '8093965b0014f60cc06ffe08cf2a69db048faf8747dbcc3a5f99bea31663bc367834f265fee21de101783242009e7dc140f0',
    'c436786c0b3cba191edb0a3fd9d673d8d7e7c37da6a67f59339ced86ff937c90541238b2a5031b7e00aae1ecde02d0640150',
    '0123cb7b6dbe7ebeef07a0ba2f00586a01b0d80260298cf500581b00406ddc87eaa30ea1a776b800ec080dc0817e3edc07b3',
    '76c0d5ad81d1af235b9aebbdd1af933a7e00ca61b207c0fa0801586f01500da33c007a63fe4105c03a9faf53ba291e009906',
    '804b8a5c00c264bc5f45003edc078fef84ebdae0a246735c6b72058cf199f37af6593d07805248f500688c10802d16007530',
    'da03a0a297e64bd5d614d08700bc675fce90ec01b0220880ca2f0700997f3000f8701fccde6976f42e6932a15f67f5744ecf',
    '3bace999ef00a0e5a007408d05c08e080168b600a80c022032f319566d25810704c0327719b89491498b79d7be9cc1016059',
    '1000c55f2e004fedec5b003ed8074f7463feb872f7906690f93aaa35ca03a062ff0038d503a0260880c8cd6758950b405367',
    '00061c3000d6cd1cded97c3f003906801bff9744800fadb06f9b3fbedcccfb4ee257dcf594ae0380cf02a0294200b68601a0',
    '37e65b11e098be0620f85a163f00ab0d00170b80aa2f01809db0b00f01f8601ffc78bb49f834e7db233f9cf90e00251600b5',
    '01001ee801809b420150d94bf36b9c9f7b07d5f63100898bd96b5fc8e40720c300a0b37a6ae210008bb684feb27ffddc1cde',
    '78f323738eef75e903782d48facf777f645ab1d5891bea3ca10a3c0240cbbb27c34c01faefbff509ecfe18def8085effc89c',
    'cafdaf0f8d7efb81d1affedbacf375345bd9be8a3d919aaf337add01708500d81901001b8200a83200f4cafc1a185ac33b07',
    '0380773addc4e55ec8240074445b9b3a1e00733a427fd957ff004f6f83b99be0b10da69bf7fe16b8a719ee6e363fd5baf5d0',
    '7af8c94698b71516ed0c5f09d4c8ef0900d5019e7e01e6ee84c7b6c10f37c3bd2a0d6f805bec33f9cd66d4eb728633aa4db6',
    'ef5dccd093f97e00ca02009c250036ec0700b50680a8cade99ef0050cddb7d0fc092ce0024b900e842266de7460ac02b7f30',
    'e63fb2de987dab5ab36bcde50c5757c3b5b570a33a7475d0420d9a2e0461018820022852c87c1ddcb8b7036e6d87eb647893',
    '29eb7ab77228dccb78b573699defbf95a3b867f31d004a830068de0f00ea0d003102a0aa77e6bb11a0ef01485ac2dbc10f29',
    'eb2a36357108001dd3d6c64e4f00bcf49e19f932ffc65af7460ef506f8e07cf79a16ddd071558de9d7bf4ffdfe9bc200f099',
    '05c0aef00068e4cb7c3573c8f80beacc86ce99d5665f5fa6abb6aff2ae2a7c0af9f652af27f3d5b42900d4cb97560993ebe0',
    '9c965e02d002e31a20a916626b60a4074184e60fab7500d8d30980dabe88004bd913fc8a76f20a0b0045806273562f1c00bf',
    '7ccf947a752d8bcc97f1ba93e7b442732f8f7eaa5d5b8d9b57d59a5e7d1dd1fea42700761a00f6860140f57e1dd490f9e72b',
    'c45799eddc496566b46b5b573b7ba925dd5fc814ca7c9dd1f7cc571b5752398ca9862975705e0b5cb5117e18e65cc0af3e84',
    '5bb6c1a51be1cc3618df08c97510ef0230b21aa25cf564be34a48eb73c00063671dc8101b0d20220e809753f006b2c00aa60',
    '7647f8d33cf736c375353053b76815c1c9f930513773e5c2e47c38c585e0d22ab8a911ee6fef01805d305f79c0cef000dcbf',
    'c93472e8d48e46fd9472d3cc91ee36744849eec68e5ddb0f65be637c49a07357e63be15f85a21a98a669a50daedd040f3d1f',
    '1e80db76c0e59be0ac7698dc0c69f56e14d0542010aa61640d8c7015cafca17d0980deaab70078cb36df0fc04a0b00b7852b',
    '1c002fbe0b776a2b56172e949a512fe375259b6ee3d2654c93f2e1b4a2c0618d7bdb4203a08ea04801b867235cd362e6fa53',
    'dd5ebeb4924033877313a7bba3e7d5f6435dc5e618ef9a2fd3258d7cc77c77f44f5742a98b9fb6c0232f84fe9dbcf221dcb9',
    '13aeda023336c0b45618df04699a0aea20a1ce80105d0b5102a0d6a83bf387d61d2c009ee32ddb7c07800c0b80dcc801b8bd',
    'd184ff73edf9c8f30000126349444154d5399b0fe3741f9f6edfd29d7c6b617cae69db56f3a69a38ef6e838ff7f500c04ea3',
    '50007cf60fb8738369e438afae732347826bbe2e5f1cd5c3258cb6f9de88d7c91d257d0afbe3d523a0e945d34c9b09ffb76f',
    '83592f86fe9dfcfa23b8ef79b8713b5ca2ab60d6c3b43698d80c631b21a51112eb21ae0e46d54154ad054190f9aedeec7300',
    '1296f2a66d7ee2f2ce009c6603b031f497fdd9de0000679798bbf834eabd7bf8f453b771a96d5b47b6d4c67d575f01d011e8',
    'e4f11a39928a22bb7e35d4c857f76e9a1bf295f49dda0067e97ab776b8a2c354f8eedf05737f11fa77f2db8fe1e19fc15dbb',
    'e0fa6d70896e03d90067b4c3296d30ae19d29b607423c4375810d4756bbeb4db0660641bdff303f0ab9e0e87ba00a42ee37b',
    '1e00711944252cb300586e01b00a26da0054470080cee77900e40701b0d6024089601ddcd903000b7b0180d6f95aea0577f2',
    '444760be1f80d2c0c81f536546bde6fbe94d30a3152edb60e6fd5bb6c27daa3bfc149e0ed365fcbb8f61f62fe12141f03cdc',
    'b01d2edf023337c1d91d30ad1d26b5c2986603415c3d44d743541d0cef6c3c43eb0d00514d44f51a00e78288600016bb002c',
    '65b76dbe03c0ca2000dc3e3e1dd40c09c0bb1600a526e9f30390bd7f0078e6cfdf151e803b04404b0080346f43a73032f3bd',
    'a59e42bf967a0afb5eb277e97ab87bbbc9f67ffc5398a78b1e5e8225bf8255bf8182df87fe9dbcf51758f33bc8f80d3cfb2a',
    '2c78191eff253cfc73b8efa770dbf370c60603417a332436c2a87a130186d707996ffefd8dbe03c08d0089cb78c3363f5177',
    'eedb00e4c1056e0478bc07006ed5854b6acdb601586b0190678e6a9deb1ed5ba230200e64600c06d1600aaf0a559cd1c9198',
    'afbb7882977a0afb1af985610cee8bcfb53b606a3b8c6d85d14d10db0023ea2d00ea2d35f07a9f0390b08cd76cf3132c00c6',
    '67c3b45c03c03555a68f2fd4e785bda6c02300ced48dd9f9e6e64d3f00eee5cb538aac933aadf0719855c01cb579ed303fdf',
    '0903c0ad1b4c3b97eafb136d008a2233df5bebc7ab17c05aea9dd70aa5af71503f37ed82d33b60421ba434435c138c6c7001',
    'e86c3e83eb79ad130095bd00405789858800bfb1cdf7039019006046095c55058fae0f0f808e68eb620601a0d3b90240e6eb',
    'a105013026d79cd671ceead5c22d2df0518808f0c74f61d676d3d7a79f6fff39340037ad878b9bcc8d9bdad64db52e5eeec9',
    '7c0f0029de5dee69ee3fb5d164fbbed739a81f4d03676d8449ed90d26201d0d0d9fc2106805f770bc076bebeff002ce765db',
    '7c07805501004ec985738ae0d20a7828ccb9805def743ea2ad13ba0e00d64b1b7a644177edebd0860e6ca86d3b14007ff814',
    '1eda12d09e30005cdb0617369a8b971d007ca6be1faebc6b5fc2a8839a313e0b80da000065870080e902603da4b5ba0034c2',
    '8886cee63baae7a5fd02608005404c16df1500d1cb19e400b0829fdbe6ebf56c01a0e7564ed22ddeeb60ba6ef92883fbc21c',
    '0fdffeb6b9a1434b3c257aba7b37d50520c17d664500e8ccdea9da1fa882ab1a4c8346779ff7ff0af76d34451eedee69cbb7',
    'bb8fee17b85c35807a38a52a70eb76bcdbc5d393f9ba8a4dc7b43c00d4b5abe6cd698d30a30d4a0f3200372b11dc0813bd08',
    'd06c007022806dbe2240032f465513756c3d8304404cb3b92ad601c0d71300ba2c7a0ddf1200a9cb395600c4af6644fc729e',
    'b7cd97f4c0524a268c5d031373e0549dea29853bc2dc10b2e52d53e13b5309a07b3c5b615fe627e8a7eee657655067f6bd33',
    '7bb5f0c167ddff79dafcd176aeae59d775eb6f84b827f0d3bfc3cc26ebc26555ee4a435fb91e6cbe0e68fa01a88024370798',
    'a2e55f0b141de424f0fa5d3075039cd406c92d10eb4680e18d9dcd1f62fe7dd7c80646088041f51ceb0720ec4da1e60af14e',
    '00c4580024ae60ab6dbe0380fbc8529a0e76ae352f6da8b67f6535ac7f0336ee86cdba3efd4dd8f8266cd80d193f33172f3b',
    '173468fed7234aaef19ef4b092ded799a853bb65704e15d4fe1e36bc650e6fd8aafabdd9dcd1fa5e2afb1d6c7c1b36b9d23f',
    '6fd8038dbbe1acbac095eb0aff89e1ae5c0f32df534c9939b02100d26a60423d4c6b3295bee6b761fd5ee8781736bf075bde',
    '83adefc3b6f761c71fe0dd4fbbd7ef3f816d7f30dafa07d8fc3e6c7c1f36bc07adef42d35eb860ab09ffe96d90d402310aff',
    '8d30cc0640ffdc08831bd91a168050ef05740260911501963122218336db7c3dab26009232cddb3a7a6347cfac4cd5393f5d',
    'ebee33dbbacaf625ddcb7381eed373af5ed7b52ccee8d76b5aaef17a5a2dc17d5d2b4d25e222f3b68e20d03d7c17d4c2c5ba',
    'bd5b6a309b3adad2556ddf93ba78d4d0a13e3e257c1af5331a02e64fac34a33f59b76d97b800747fe57a7737703a47b50441',
    'bcae6bd5454eb53049d7b9a9c0a423e3bae66d135cad4b9fb69aca9e0a3b2af3debcc3d24eb8c9d50d96aed3d9831d70c576',
    'b8782b9cbbd984fe29eb61ac56009aff9b21a6c98c7e3f00aef96e04683b30009ee45b0333f84e7a16c7c46432307125c3e3',
    '33a8b2cdf7ded5d3b36a7a594b106843471b3b27bb9b39caf2b5abe7ddc6757a8999f73df3d334fad705ccf7ded413047a5a',
    '2d555344917968e99432731f8feee13b4b173456777e63c751b569e650dfbe967ad3d5dca144ad1a4e51e25711305f9dbba3',
    '7a69be1f8072d3b39fa08b9c74776f1d4c6880a9bad4b115ced6654febe1fc0eb8d095aa7ab62ef4b439a00b36c3f9ba155c',
    'bb821b8df10afb9af73df3137a32bf0906375119ddcaf0e36a1938b89d63066ee13b1103e03d1ae50760890120610579c1e6',
    'eb3d3d0f00bdaea5c795c6e8e52d77474f6bfc930b8ce927179a39dfbb962594f90e007a4b2fd7bcab2708c628592c36b771',
    '4dd6a95b1dbb2a33fbf8ba8dcb51594013d593af860cf7ad1d19afa42fcd32df19fd2521eedb0f61be0340b939ada39f7155',
    '905065faf7d2eb4c27cf844698dc04539ae19416b3b3a78d1dbfda2dadefaaa9ebcd6857b81fef167e94f56bdef7467e940d',
    '4090f92e00b9d1752e0035e6cda0980ef7d1a82e0004bf1b6803b0846346ade084a4e50c4bc86065a81735f5a49a9e567320',
    '7077f4d2f5a6ce3a53d6f5a4028fe67c857dcf7c07809ccecfa9ea25cd780f827c482e3020e85dbdf462572501a5d9d28d5d',
    '3e4b2ad9aab3471b3fa507667e947b485300a85d3bbac274ee0a84c41ad3c6955c6bf6f2a5310d6637cfaf2618d30463b5cb',
    'd762a4fabe23fd730ba4b718c395e927379bf95ea35e495f84e62b2a640c6d66d8f79b39c10f80f76ad84fc3bc1b68033048',
    'af4d6670b40740dc2ae6877b4ed581c07d55cbdbd5f31e5872a4ec5e2f68ba4b3d7be477f796ae078103825ed9d4e54baefc',
    '0f2abad7b178d2c68e2a7b9e92dc428f23cff8e203337f847b505300781044579a06ced86ad3c52325d49a7d7c497bfa49f5',
    '664bd7514390b4dddb0809dae8690ac831bdd168a46b7c4fe60f6e86139b9937b4c60030a485a30775b80f47860440a1c002',
    '40cf8c262ce688c46c8e8a5bcdf1c9990c4d58c9bd3dbda5eb3daa68bfa8693fa7ea2df5ecb774c33da46cbfa5eb97fda46a',
    '4140c1cd1c5e0f9fa3e240b61fd307e68fb0a4b66dbfaa0252178f5f6e3387a4ad5c5bdad593464a0d96dc228f23d7f46111',
    '982f0d69e69e618d0cfd4123c70f6be4a8840e8e18d0c27f3800847c3bd805e0f446fe5d00e8c5690190b0921fa464336454',
    '0657f6c543ca07f28ab6f790726cd05bbaa3829a39fc47b5dc933a91aef3a37a7f1b57a7431b6ade7464f5f0391d3c9e6a83',
    '54e7eee8b9bb7a7e35580ab1d40b65be34ac852b86b731e4f8767e200086b4f16d0780b08f47073f1faf27c733395200a4ad',
    '6670ec4aa67d959e508fa4b63fb20fcdef6deb76884e9e2e1b3b5d8a3c3d983fb8054e6866da312d0c3ebe8e1f8ce8e048bd',
    '1e1ea21b48008881ae0038fb01b981fd80c46c62e256f279bff91cd6e69fd8c2e7319b89e9762bb80b00dec72e07fb82cac1',
    '39816a60dc2a5eef1ff91cb6e63b6ae6b5916d8c38767d5011a8db8da060007a2a0665d2da1ff6397ccd3711a0d5a901b445',
    '52040a10d0ed5230c15d0a7a2b81b8952cea9ff3396ccd1fdcea2c0117392b800e8ed7123021fc12d002a087958012c1f86c',
    'aeea4ff8387ccd97dab86a849b0046b0020802204c2238760d83e233888dcde4d3fe6c9fc3d3fc163e1bd942ace6ff9e13c0',
    '4e00042582d6aea097078c5acb0949590c8bcd6473ff528fc3cf7ca3cdfe127077f37fb70960778960501ee04c03ebdc82d0',
    '6a1ee95fe773389acfa0161e1e5e1f2800859cffbb05c09b0666ba7980370de407a681684d036b488a5dcda7fd451e0e2bf3',
    '4f6ce5d3e88d24850cffa1e7ffeef380e069606c9eb51ac8a2a0bfc2c7e1637e9bf333dfcefe3b857f6ffd1f72fe0f310d0c',
    '703786b41a189169ce0a2a0a8cca62f2a8357cde5fdee5b0307f501b9f0fed60b233fa37719c53fef5b2ffc8c27f8828a0aa',
    'a0cf8d028526195414502e10934d567f6d9f2fdd7c1780d5dafcd1e8ef94fc6defcde80f06204c1488c965605216f1b1d9ec',
    'eedfd8e1cb35bf95dd233613afca9f77143cfce80f0b80350d28195414d04b935e14c8e03bc3dcc250540e27266433635436',
    'fbfa77f5f8b2ccdf37a49d19daf8f10a3feafe19e08d7e6fed1f59f80f1f05bc15813688bca960441e83e3b2b97dd45abee8',
    'dfd2e5909a7f622b5f0c6ee17655fdd4f8a1d0af8d9f01cafc7fca37f66ff4074701f35f767281016e5d4053c1c85cbea75d',
    'c2b87c8e1faedac03a6e8d59cbbefefd7c0ed59cffb721eddc3db0deccfbdaf5d3b26f8042bfb7eef7e6fede8dfe3051c09d',
    '0a545850bfa0f281981c8e5585509120761d3346ad63777f3307077dce77c27e0b8355f11bd4c1b1cafa07a8ed4b9dbf5ee8',
    'cfdcdfd16f4781ee20c8e41bca07125c089c48b09ae395138c28223e2687ac985c3eefefe4a1cf977a83dac852c2a7395f61',
    '5f235f499fd3f3a779df2bfa78a1dfcbfc7b37fabb8902fa833415088246532114048a049a0e9413a854acd5c1f0428644e5',
    '33397a1d05d1b97cdadfc6c50157f84e6ca540eb7c2df594ed2be1d39cafb03fc836ff77aef95d42ff7e01100481970fcce2',
    'df3c08341d2827506238ccc751c9f91ca7bc20ba8041c3d631343e97a4983c1e8ec96373743e9ff5f7f011f1ae9e367606b5',
    'f1b0cabbaaf0a9c8a3f95e4b3d65fb4ec2a7395f61df33dfdbf0e91bf37b86c0c90996f34dad0eb444d49430248fa3075a20',
    '28220ccd6358dc5ae2a20bb832ba8045d105b44617f0fac8423eff676fe03cb185cf0737f3ba3a79d4cc71622b5746b511a7',
    '5d3d6decf88ddfc4712af12ae43b4b3d65fb3e6bce3f38e68781c0cb0916f1753d45a22941d14015435d4e2c10141134358c',
    '2ae60407866c8628322416323c3e971131f9c48c2c625a7411578c2ce2dea842e64715911155425e7431955125b44615b3c3',
    'd58b5125bce2eab5a852f6f8e563cf084f65412a371a2e555aaab254cd9ea1a154633444aab55467a99e3dba96657003afb8',
    '7a7148033b1c35d1aab37a439ac9d3899d139b993fb8917bd5baadeedd61edc4a8874f6d5c1ae99ee94af0b4aba711ef18df',
    'c191aaf039451e857c2df554e7f7e6fc83677e3710d889a1bb4454c958154307049f0141f981a686c1451ce3c1a0c8a05c41',
    '40441573a256108a12c38a19aa48214517325c1a59cc084f51f94445f9ba975ec7e853d54626ddc2d1adaa89d2e95c4f3aa8',
    '296954ebc48e8c1ed8c61065f24ae864b8e6768d74cdef325d73bc42bde6f94ec6abc2a751ef2df502bb7cffdad9fc3e0720',
    '0404563498140482a606ad16fc3064739422437a11c7a4fa3856502415f17d0f0c2d29152d627c0c940489a3722301d34555',
    '7da763a4a603978e65dbd2214d49a35a5206afd17d422bdf97d95acac9708d74db7465f7ce966eb0f1c1a3be8bf907f5e342',
    '60978ceddc40d3820b82a606e5081e0c8a0c5a39b88715bfabbb6b9cbbec5d3024450b69908f636d29aff0aba267e9c5cc88',
    '541d9964546fa4259a2d1dd29464f2900a63b4e673991db39defca7065f41ae97ed37d6e82671b6fcff576c83f34e65b1074',
    '170dec88e00bc0a0b94aab0645060f083f14997c5b6028520caa32d1c20324588a228e2abb4a201d34d576958ceb22f7efa2',
    '0c3d58fa4e924c4e708dd6f796d9515bf996df708df45a777eb74db747bc67fcc10ff9bd8c06dd8160c3d018880e4e84c8e4',
    '1b8a1202c381c3c7373d799038aa36123007558d7d23efef6b4be7f39df62ccf64cf686f84db86dba6678631fed08efa3010',
    'd8208482c1064253850785058623fd12cc4506e697e2c2122c079e70aaed9d061ca864a22debefef37d79667b4a4642ed870',
    'db747b8eef64fc976e7e2f60d097f0be507750d812201e2491ca86e950e857fc5b5875f77794c19ec99921ccb60dff6a98de',
    '0b186c204281114a1e309e3a0e73f922f84ea6561ffcfbf897afb0e9e13ed69709fe92a1e0e88d38c49a75407fd7eebfbffd',
    '3bfae7f9047ff11e20f9aa6a40287db99fff01286486a0a4bab6720000000049454e44ae426082',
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
