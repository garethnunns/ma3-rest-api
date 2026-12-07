-- Asks a running plugin every route over HTTP and checks what each answers
-- has the shape it should, and how long it took. For trying a new version
-- of grandMA3: start the plugin in any show, then
--
--   lua5.4 tests/live.lua [http://127.0.0.1:8089]
--
-- It only reads. A change is only asked for when it isn't allowed, to check
-- it's refused: nothing in the show changes. Numbers for the routes that
-- read one thing are taken from the show's own lists, and a route whose
-- list is empty in this show is skipped, and says so.
--
-- Needs curl. A field marked '?' may be missing; a field not listed may be
-- there (adding one doesn't break the API).

-- 127.0.0.1 rather than localhost: on Windows, curl tries localhost's IPv6
-- address first, and every answer looks 200 ms slower.
local base = (arg[1] or 'http://127.0.0.1:8089'):gsub('/+$', '') .. '/api/v1'
-- The README's yardstick: the whole patch of 640 fixtures in 0.66 s.
local SLOW_MS = 660

-- The plugin's own JSON decoder.
MA3RestAPITest = {}
assert(loadfile('plugin/MA3RestAPI.lua'))('MA3 REST API')
local decode = MA3RestAPITest.decode

local failures, skipped, slow = 0, 0, {}
local function report(ok, name, detail)
  if ok then print('ok   ' .. name) else failures = failures + 1; print('FAIL ' .. name .. (detail and (': ' .. detail) or '')) end
end

local function request(method, path)
  local command = string.format('curl -s -m 60 -X %s -w "\\n%%{http_code} %%{time_total}" "%s%s"', method, base, path)
  local pipe = assert(io.popen(command))
  local out = pipe:read('a')
  pipe:close()
  local body, status, seconds = out:match('^(.*)\n(%d+) ([%d%.]+)%s*$')
  if not status then return 0, nil, 0 end
  local ok, decoded = pcall(decode, body)
  return tonumber(status), ok and decoded or nil, math.floor(tonumber(seconds) * 1000 + 0.5)
end

-- Shapes: 'string', 'number', 'boolean', 'table' (anything), or with '?'
-- when it may be missing; { list = shape } is an array of them; any other
-- table is an object with those fields.
local function check(value, shape, where)
  local optional = false
  if type(shape) == 'string' and shape:sub(-1) == '?' then optional = true; shape = shape:sub(1, -2) end
  if type(shape) == 'table' and shape.optional then optional = true end
  if value == nil then
    if optional then return nil end
    return where .. ' is missing'
  end
  if type(shape) == 'string' then
    if shape == 'table' then
      if type(value) ~= 'table' then return where .. ' is not an object or list' end
      return nil
    end
    if type(value) ~= shape then return where .. ' is ' .. type(value) .. ', not ' .. shape end
    return nil
  end
  if type(value) ~= 'table' then return where .. ' is not ' .. (shape.list and 'a list' or 'an object') end
  if shape.list then
    for i, item in ipairs(value) do
      local problem = check(item, shape.list, where .. '[' .. i .. ']')
      if problem then return problem end
    end
    return nil
  end
  for key, fieldShape in pairs(shape) do
    if key ~= 'optional' then
      local problem = check(value[key], fieldShape, where .. '.' .. key)
      if problem then return problem end
    end
  end
  return nil
end

local function opt(shape) shape.optional = true; return shape end

-- GET a route and check it answers 200 with the shape. Answers the body.
local function get(path, shape)
  local status, body, ms = request('GET', path)
  if ms > SLOW_MS then slow[#slow + 1] = path .. ' ' .. ms .. ' ms' end
  if status ~= 200 then report(false, 'GET ' .. path, 'answered ' .. status); return nil end
  local problem = check(body, shape, 'answer')
  report(not problem, string.format('GET %s (%d ms)', path, ms), problem)
  return body
end

local function expect(method, path, wanted)
  local status = request(method, path)
  report(status == wanted, method .. ' ' .. path .. ' is ' .. wanted, 'answered ' .. status)
end

local function skip(what) skipped = skipped + 1; print('skip ' .. what) end

-- Shapes of what's shared.
local POOL_ITEM = { no = 'number', name = 'string', href = 'string', appearance = opt({ no = 'number?', name = 'string?' }), note = 'string?' }
local function poolItem(extra) local s = {}; for k, v in pairs(POOL_ITEM) do s[k] = v end; for k, v in pairs(extra or {}) do s[k] = v end; return s end
local REF = { no = 'number?', name = 'string?', href = 'string?' }
local CUE_SUMMARY = opt({ number = 'number?', name = 'string?', href = 'string?' })
local SEQUENCE = { no = 'number', name = 'string', href = 'string', cueCount = 'number', running = 'boolean', fader = 'number?', currentCue = CUE_SUMMARY }
local OBJECT = { class = 'string', name = 'string?', addr = 'string?', path = 'string?', childCount = 'number', properties = 'table?', children = opt({ list = { class = 'string', childCount = 'number' } }) }
local TIMING = { inFade = 'number?', outFade = 'number?', inDelay = 'number?', outDelay = 'number?' }
local MEDIA = poolItem({ fileName = 'string?', fileSize = 'string?', source = 'string?' })

-- Info first: it says what's allowed.
local info = get('/info', { name = 'string', version = 'string', api = 'number', grandMA3 = 'string',
  allowed = { read = 'boolean', create = 'boolean', update = 'boolean', delete = 'boolean', playback = 'boolean' } })
if not info then print('Is the plugin running at ' .. base .. '?'); os.exit(1) end
print(string.format('     grandMA3 %s, plugin %s', info.grandMA3, info.version))
if not info.allowed.read then print('Reading is turned off in the plugin\'s window.'); os.exit(1) end

-- The show by path, and objects.
get('/show', OBJECT)
get('/show/DataPool/Sequences?limit=5', OBJECT)
get('/object?path=ShowData.DataPools&depth=1', OBJECT)

-- Sequences and playback.
local sequences = get('/sequences', { sequences = { list = SEQUENCE } })
get('/sequences?running=1', { sequences = { list = SEQUENCE } })
if sequences and sequences.sequences[1] then
  get('/sequences/' .. sequences.sequences[1].no, {
    no = 'number', name = 'string', cueCount = 'number', running = 'boolean',
    cues = { list = { number = 'number?', name = 'string?', href = 'string?', inFade = 'number?', outFade = 'number?',
      trigger = opt({ type = 'string?' }), parts = { list = TIMING } } },
  })
else skip('GET /sequences/<no>: no sequences') end
get('/playback', { running = { list = SEQUENCE }, selectedSequence = opt(REF), page = opt(REF) })

-- Timecodes.
local timecodes = get('/timecodes', { timecodes = { list = { no = 'number', name = 'string', href = 'string', offsetSeconds = 'number?',
  tracks = { list = { key = 'string', name = 'string?', eventCount = 'number', target = opt(REF) } } } } })
local withEvents
for _, timecode in ipairs(timecodes and timecodes.timecodes or {}) do
  for _, track in ipairs(timecode.tracks) do
    if not withEvents and track.eventCount > 0 then withEvents = { timecode.no, track.key } end
  end
end
if timecodes and timecodes.timecodes[1] then
  get('/timecodes/' .. timecodes.timecodes[1].no, { no = 'number', name = 'string', tracks = { list = { key = 'string' } } })
else skip('GET /timecodes/<no>: no timecodes') end
if withEvents then
  get('/timecodes/' .. withEvents[1] .. '/tracks/' .. withEvents[2] .. '/events', {
    offsetSeconds = 'number?', events = { list = { timeSeconds = 'number', token = 'string?', cue = CUE_SUMMARY } } })
else skip('GET /timecodes/<no>/tracks/<key>/events: no track has events') end

-- Pools.
get('/appearances', { appearances = { list = poolItem({ color = opt({ r = 'number', g = 'number', b = 'number', a = 'number', hex = 'string' }) }) } })
local macros = get('/macros', { macros = { list = poolItem({ lineCount = 'number' }) } })
if macros and macros.macros[1] then
  get('/macros/' .. macros.macros[1].no, poolItem({ lines = { list = { no = 'number?', command = 'string?', enabled = 'boolean?' } } }))
else skip('GET /macros/<no>: no macros') end
local groups = get('/groups', { groups = { list = poolItem({ fixtureCount = 'number' }) } })
local group
for _, g in ipairs(groups and groups.groups or {}) do if not group and g.fixtureCount > 0 then group = g end end
if group then
  get('/groups/' .. group.no .. '?limit=50', poolItem({ fixtureCount = 'number', offset = 'number',
    fixtures = { list = { fid = 'number?', name = 'string?', href = 'string?', grid = { x = 'number?', y = 'number?', z = 'number?' } } } }))
else skip('GET /groups/<no>: no group has fixtures') end
local presets = get('/presets', { pools = { list = poolItem({ count = 'number' }) } })
if presets and presets.pools[1] then
  get('/presets/' .. presets.pools[1].no, poolItem({ presets = { list = POOL_ITEM } }))
else skip('GET /presets/<pool>: no preset pools') end
local pages = get('/pages', { pages = { list = poolItem({ executorCount = 'number' }) } })
if pages and pages.pages[1] then
  get('/pages/' .. pages.pages[1].no, poolItem({ executors = { list = { no = 'number', id = 'string', fader = 'number?', object = opt(REF) } } }))
else skip('GET /pages/<no>: no pages') end
get('/timers', { timers = { list = poolItem({ mode = 'string?', elapsed = 'string?', remaining = 'string?' }) } })
get('/masters', 'table')

-- Media.
for _, kind in ipairs({ 'images', 'gobos', 'symbols', 'videos', 'sounds', 'meshes' }) do
  local status = request('GET', '/' .. kind)
  if status == 404 then skip('GET /' .. kind .. ': this show has no such pool') else
    local list = get('/' .. kind, { [kind] = { list = MEDIA } })
    if list and list[kind][1] then
      get('/' .. kind .. '/' .. list[kind][1].no, poolItem({ fileName = 'string?', resource = 'boolean?' }))
    else skip('GET /' .. kind .. '/<no>: none in this show') end
  end
end

-- The patch.
get('/patch', { fixtures = { list = { fid = 'number?', name = 'string?', fixtureType = opt(REF), patch = 'table?' } } })
local types = get('/fixturetypes', { fixtureTypes = { list = { no = 'number', name = 'string', modes = { list = { no = 'number', name = 'string' } } } } })
local fixtureType = types and types.fixtureTypes[1]
if fixtureType and fixtureType.modes[1] then
  get('/fixturetypes/' .. fixtureType.no .. '/modes/' .. fixtureType.modes[1].no .. '/pixels', { footprint = 'number?', pixels = { list = 'table' } })
else skip('GET /fixturetypes/<no>/modes/<no>/pixels: no fixture types') end

-- What isn't there, and what isn't allowed (asked only when it isn't, so
-- nothing changes).
expect('GET', '/nothing', 404)
expect('GET', '/sequences/99999', 404)
if not info.allowed.update then expect('PATCH', '/show/DataPool', 403) else skip('PATCH refused: updating is allowed') end
if not info.allowed.playback then expect('POST', '/macros/1/go', 403) else skip('POST refused: playback is allowed') end

print('')
for _, line in ipairs(slow) do print('slow ' .. line) end
print(string.format('%s; %d skipped, %d slower than %d ms', failures > 0 and (failures .. ' failed') or 'all passed', skipped, #slow, SLOW_MS))
if failures > 0 then os.exit(1) end
