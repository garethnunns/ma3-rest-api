-- Runs MA3RestAPI.lua outside grandMA3, against a small fake show, and
-- checks what each route answers.  lua5.4 tests/harness.lua
local failures = 0
local function check(name, ok, detail)
  if ok then print('ok   ' .. name) else failures = failures + 1; print('FAIL ' .. name .. (detail and (': ' .. detail) or '')) end
end

-- A fake object: properties shown as grandMA3 shows them, and children.
local Object = {}
Object.__index = function(self, key)
  if Object[key] then return Object[key] end
  local v = rawget(self, '_props')[key:upper()]
  if v ~= nil then return v end
  return rawget(self, '_handles')[key:lower()]
end
Object.__newindex = function(self, key, value) rawget(self, '_props')[key:upper()] = value end
local function obj(class, props, kids, handles)
  local o = setmetatable({ _class = class, _props = props or {}, _kids = kids or {}, _handles = handles or {} }, Object)
  for i, k in ipairs(o._kids) do rawset(k, '_parent', o); rawset(k, '_index', i) end
  return o
end
function Object:GetClass() return rawget(self, '_class') end
function Object:Children() return rawget(self, '_kids') end
function Object:Count() return #rawget(self, '_kids') end
function Object:Parent() return rawget(self, '_parent') end
function Object:Get(name) return rawget(self, '_props')[name:upper()] end
function Object:Set(name, value) rawget(self, '_props')[name:upper()] = value end
function Object:PropertyCount() local n = 0; for _ in pairs(rawget(self, '_props')) do n = n + 1 end; return n end
function Object:PropertyName(i)
  local names = {}
  for k in pairs(rawget(self, '_props')) do names[#names + 1] = k end
  table.sort(names); return names[i + 1]
end
function Object:Addr()
  local p = rawget(self, '_parent')
  if not p then return '1' end
  return p:Addr() .. '.' .. rawget(self, '_index')
end
function Object:AddrNative() return self:Addr() end
function Object:Acquire()
  local o = obj('Child', { NAME = 'new' }); local kids = rawget(self, '_kids')
  kids[#kids + 1] = o; rawset(o, '_parent', self); rawset(o, '_index', #kids); return o
end
function Object:Delete(i) table.remove(rawget(self, '_kids'), i) end

-- A pixel bar: one RGB beam used by three geometry references, three channels apart.
local rgb = obj('Beam', { NAME = 'RGB' })
local function ref(n, patch)
  return obj('GeometryReference', { NAME = 'Pixel' .. n, GEOMETRY = "Beam 1 'RGB'", GRIDX = tostring(n - 1), GRIDY = '0', GRIDZ = '0', POSX = '0', POSY = '0', POSZ = '0' },
    { obj('Break', { NAME = 'Break 1 offset', DMXBREAK = '1', DMXPATCH = tostring(patch) }) })
end
local white = obj('Beam', { NAME = 'White' })
local whiteRef = obj('GeometryReference', { NAME = 'White1', GEOMETRY = "Beam 3 'White'", GRIDX = '3', GRIDY = '0', GRIDZ = '0' },
  { obj('Break', { NAME = 'Break 1 offset', DMXBREAK = '1', DMXPATCH = '11' }) })
local body = obj('Geometry', { NAME = 'Body' }, { ref(1, 2), ref(2, 5), ref(3, 8), whiteRef })
local function channel(coarse, attribute, geometry)
  return obj('DMXChannel', { COARSE = tostring(coarse), FINE = 'None', DMXBREAK = '1', GEOMETRY = geometry },
    { obj('LogicalChannel', { ATTRIBUTE = attribute }) })
end
local mode = obj('DMXMode', { NAME = '10ch', NO = 1 }, {
  obj('DMXChannels', {}, {
    channel(1, 'Dimmer', "Geometry 1 'Body'"),
    channel(1, 'ColorRGB_R', "Beam 1 'RGB'"),
    channel(2, 'ColorRGB_G', "Beam 1 'RGB'"),
    channel(3, 'ColorRGB_B', "Beam 1 'RGB'"),
    channel(1, 'Dimmer', "Beam 3 'White'"),
  }),
}, { geometry = body })
mode._handles.dmxchannels = mode._kids[1]
local fixtureType = obj('FixtureType', { NAME = 'Bar 3', NO = 2, MANUFACTURER = 'Test', SHORTNAME = 'Bar' },
  { obj('Geometries', {}, { rgb, body, white }), obj('DMXModes', {}, { mode }) })
fixtureType._handles.dmxmodes = fixtureType._kids[2]
fixtureType._handles.geometries = fixtureType._kids[1]
local fixture = obj('Fixture', { NAME = 'Bar 1', FID = 101, PATCH = '3.010', BREAK1 = '3.010', POSX = '1.500', POSY = '0.000', POSZ = '4.000',
  ROTX = '0.00°', ROTY = '0.00°', ROTZ = '90.00°', GUID = 'AB CD', MODE = '1 10ch' }, {}, { fixturetype = fixtureType, modedirect = mode })
local fixtures = obj('Fixtures', {}, { fixture })
local stage = obj('Stage', { NAME = 'Stage 1' }, { fixtures }, { fixtures = fixtures })
local patch = obj('Patch', {}, { obj('Stages', {}, { stage }), obj('FixtureTypes', {}, { fixtureType }) })
patch._handles.stages = patch._kids[1]
patch._handles.fixturetypes = patch._kids[2]
local showData = obj('ShowData', { NAME = 'ShowData' }, { patch }, { livepatch = patch })
local root = obj('Root', { NAME = 'Root' }, { showData }, { showdata = showData })

-- grandMA3's globals, as far as the plugin uses them.
Enums = { Roles = { Display = 1 } }
function Root() return root end
function ShowData() return showData end
function Patch() return patch end
function DataPool() return showData end
function Version() return '2.5.1.0' end
function FromAddr(text)
  local o = root
  local first = true
  for n in text:gmatch('%d+') do
    if first then first = false else o = o:Children()[tonumber(n)]; if not o then return nil end end
  end
  return o
end
local vars = {}
function GlobalVars() return vars end
function GetVar(store, name) return store[name] end
function SetVar(store, name, value) store[name] = value end
function Printf() end
function ErrPrintf() end
local commands = {}
function Cmd(command) commands[#commands + 1] = command; return 'Ok' end

MA3RestAPITest = {}
local Main = assert(loadfile(arg[1] or 'MA3RestAPI.lua'))('MA3 REST API', nil, nil, nil)
local T = MA3RestAPITest
local function json(v) return T.encode(v) end
T.state.allowed = { read = true, create = false, update = false, delete = false }

local status, body = T.answer('GET', '/api/v1/info')
check('info answers', status == 200 and body.name == 'MA3 REST API' and body.api == 1, json(body))
check('info says what is allowed', body.allowed.read == true and body.allowed.delete == false)

status, body = T.answer('GET', '/api/v1/patch')
local f = body.fixtures and body.fixtures[1]
check('patch lists the fixture', status == 200 and f and f.fid == 101 and f.name == 'Bar 1', json(body))
check('patch reads the address', f and f.patch.universe == 3 and f.patch.address == 10)
check('patch reads position and rotation', f and f.position[1] == 1.5 and f.position[3] == 4 and f.rotation[3] == 90)
check('patch names the type and mode', f and f.fixtureType.name == 'Bar 3' and f.mode.name == '10ch' and f.mode.no == 1)

status, body = T.answer('GET', '/api/v1/fixturetypes/2/modes/1/pixels')
check('pixels answers', status == 200 and #body.pixels == 3, json(body))
local p = body.pixels or {}
check('pixel channels follow the break offsets', p[1] and p[1].r == 2 and p[1].g == 3 and p[1].b == 4 and p[3].r == 8 and p[3].b == 10, json(p))
check('pixels carry their grid', p[2] and p[2].grid[1] == 1)
check('pixels footprint takes in every referenced geometry', body.footprint == 11, tostring(body.footprint))

status, body = T.answer('GET', '/api/v1/fixturetypes/9/modes/1/pixels')
check('an unknown fixture type is 404', status == 404)

status, body = T.answer('GET', '/api/v1/object?path=Patch.FixtureTypes.1&depth=1')
check('object by path', status == 200 and body.name == 'Bar 3' and #body.children == 2, json(body))
local where = body.addr
status, body = T.answer('GET', '/api/v1/object?addr=' .. where .. '&depth=0&props=0')
check('object by addr', status == 200 and body.name == 'Bar 3' and body.properties == nil and body.children == nil, json(body))
status, body = T.answer('GET', '/api/v1/object?path=Patch.Nothing')
check('a path to nothing is 404', status == 404)

status, body = T.answer('PATCH', '/api/v1/object?path=Patch.FixtureTypes.1', '{"properties":{"Name":"Renamed"}}')
check('updating is refused until allowed', status == 403, json(body))
T.state.allowed.update = true
status, body = T.answer('PATCH', '/api/v1/object?path=Patch.FixtureTypes.1', '{"properties":{"Name":"Renamed"}}')
check('updating once allowed', status == 200 and fixtureType._props.NAME == 'Renamed', json(body))
status, body = T.answer('PATCH', '/api/v1/object?path=Patch.FixtureTypes.1', '{"properties":')
check('bad JSON is 400', status == 400, json(body))

status, body = T.answer('POST', '/api/v1/command', '{"command":"Go+"}')
check('a command needs everything allowed', status == 403)
T.state.allowed.create = true; T.state.allowed.delete = true
status, body = T.answer('POST', '/api/v1/command', '{"command":"Go+ \\"x\\""}')
check('a command once allowed', status == 200 and commands[#commands] == 'Go+ "x"', json(body))

status, body = T.answer('POST', '/api/v1/object/children?path=Patch.Stages', '{"properties":{"Name":"Stage 2"}}')
check('adding a child', status == 200 and #patch._kids[1]._kids == 2 and patch._kids[1]._kids[2]._props.NAME == 'Stage 2', json(body))
status, body = T.answer('DELETE', '/api/v1/object?path=Patch.Stages.2')
check('deleting', status == 200 and #patch._kids[1]._kids == 1, json(body))

status, body = T.answer('PUT', '/api/v1/info')
check('a method a path has not got is 405', status == 405)
status, body = T.answer('GET', '/nothing')
check('an unknown path is 404', status == 404)

local decoded = T.decode('{"a":[1,2.5,-3e2,true,false,null],"b":"x\\u00e9\\n"}')
check('decode', decoded.a[2] == 2.5 and decoded.a[3] == -300 and decoded.a[4] == true and decoded.b == 'x\u{e9}\n')

if failures > 0 then print(failures .. ' failed'); os.exit(1) end
print('all passed')
