-- Asks a running plugin every route over HTTP and checks what each answers
-- has the shape it should, and how long it took. For trying a new version
-- of grandMA3: start the plugin in any show, then
--
--   lua5.4 tests/live.lua [http://127.0.0.1:8089] [--playback]
--
-- It only reads. A change is only asked for when it isn't allowed, to check
-- it's refused: nothing in the show changes. With --playback, and only in
-- a throwaway show with everything allowed, it also stores a sequence, an
-- executor page, a timer, a macro and a timecode, all numbered 9001, plays
-- each through its routes, checks what changed, and deletes them. Numbers for the routes that
-- read one thing are taken from the show's own lists, and a route whose
-- list is empty in this show is skipped, and says so.
--
-- Needs curl. A field marked '?' may be missing; a field not listed may be
-- there (adding one doesn't break the API).

-- 127.0.0.1 rather than localhost: on Windows, curl tries localhost's IPv6
-- address first, and every answer looks 200 ms slower.
local url, playbackToo = 'http://127.0.0.1:8089', false
for _, a in ipairs(arg) do if a == '--playback' then playbackToo = true else url = a end end
local base = url:gsub('/+$', '') .. '/api/v1'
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

-- A body is sent as JSON, from a file, as shells quote differently.
-- Paths are under /api/v1, unless from says otherwise.
local function request(method, path, body, from)
  local data = ''
  local file
  if body ~= nil then
    -- os.tmpname is the drive's root on Windows, which can't be written.
    file = (os.getenv('TEMP') or os.getenv('TMPDIR') or '/tmp') .. '/ma3restapi-' .. os.time() .. '-' .. math.random(1000000) .. '.json'
    local out = assert(io.open(file, 'wb')); out:write(MA3RestAPITest.encode(body)); out:close()
    data = string.format(' -H "Content-Type: application/json" --data-binary "@%s"', file)
  end
  local command = string.format('curl -s -m 60 -X %s%s -w "\\n%%{http_code} %%{time_total}" "%s%s"', method, data, from or base, path)
  local pipe = assert(io.popen(command))
  local out = pipe:read('a')
  pipe:close()
  if file then os.remove(file) end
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
local function get(path, shape, from)
  local status, body, ms = request('GET', path, nil, from)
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

-- The root, and /api/v1 itself: where the docs are.
local WELCOME = { name = 'string', version = 'string', api = 'number', docs = 'string', info = 'string' }
get('', WELCOME)
get('/', WELCOME, url:gsub('/+$', ''))

-- Info first: it says what's allowed.
local info = get('/info', { name = 'string', version = 'string', api = 'number', grandMA3 = 'string', host = { type = 'string', model = 'string?', os = 'string?' },
  allowed = { read = 'boolean', create = 'boolean', update = 'boolean', delete = 'boolean', playback = 'boolean' } })
if not info then print('Is the plugin running at ' .. base .. '?'); os.exit(1) end
print(string.format('     grandMA3 %s on %s, plugin %s', info.grandMA3, info.host.type, info.version))
if not info.allowed.read then print('Reading is turned off in the plugin\'s window.'); os.exit(1) end

-- System Info.
get('/system', { serialNumber = 'string?', host = { type = 'string' }, software = { version = 'string' },
  parameters = { used = 'number' }, patch = { fixtures = 'number' }, memory = { showData = { usedBytes = 'number', maxBytes = 'number' } },
  drives = { list = { name = 'string', freeMB = 'number', totalMB = 'number', selected = 'boolean' } },
  network = { counts = { console = 'number', onPC = 'number', pu = 'number', node = 'number' }, stations = { list = { name = 'string', type = 'string' } } } })

-- The log: what's been asked so far, the newest first.
local log = get('/log', { logging = 'boolean', requests = { list = { time = 'string', method = 'string', path = 'string', status = 'number', ms = 'number', error = 'string?' } } })
if log then report(log.requests[1] and log.requests[1].path:find('/system', 1, true) ~= nil, 'GET /log has /system last', log.requests[1] and log.requests[1].path) end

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
-- Refused or not there, either way nothing changes.
expect('PATCH', '/sequences/99999/cues/1', info.allowed.update and 404 or 403)
expect('PATCH', '/timecodes/99999/tracks/1.1/events/1', info.allowed.update and 404 or 403)

-- Playback, with --playback only: in a throwaway show, as it stores test
-- objects (cues storing whatever's in the programmer) and runs them.
if playbackToo then
  print('')
  local allowed = info.allowed
  if not (allowed.create and allowed.update and allowed.delete and allowed.playback) then
    report(false, '--playback', 'needs creating, updating, deleting and playback allowed in the plugin\'s window')
  else
    local N = 9001
    local function free(path, key)
      local _, list = request('GET', path)
      for _, item in ipairs(list and list[key] or {}) do if item.no == N then return false end end
      return true
    end
    local clear = free('/sequences', 'sequences') and free('/timers', 'timers') and free('/macros', 'macros')
      and free('/timecodes', 'timecodes') and free('/pages', 'pages')
    if not clear then
      report(false, '--playback', 'something in this show is already number ' .. N .. ': it uses that number in each pool')
    else
      local function command(text)
        local status, body = request('POST', '/command', { command = text })
        if status ~= 200 or not body.ok then report(false, 'set up: ' .. text, 'answered ' .. status) end
      end
      for _, text in ipairs({
        'Store Sequence 9001 Cue 1 /NoConfirm', 'Store Sequence 9001 Cue 2 /NoConfirm', 'Store Sequence 9001 Cue 3 /NoConfirm',
        'Label Sequence 9001 "MA3 REST API test"', 'Store Timer 9001 /NoConfirm', 'Store Macro 9001 /NoConfirm',
        'Store Timecode 9001 /NoConfirm', 'Store Page 9001 /NoConfirm', 'Assign Sequence 9001 At Page 9001.101',
      }) do command(text) end
      request('PATCH', '/show/DataPool/Timecodes/9001', { properties = { Duration = '1m' } })

      -- grandMA3 acts once a request is answered, so what changed is read
      -- in the requests after, a few times over until it shows.
      local function eventually(path, test)
        local body
        for _ = 1, 10 do
          local status
          status, body = request('GET', path)
          if status == 200 and test(body) then return true end
        end
        return false, body
      end
      local function near(a, b) return type(a) == 'number' and math.abs(a - b) < 0.5 end
      local function sequence() local _, b = request('GET', '/sequences'); for _, s in ipairs(b and b.sequences or {}) do if s.no == N then return s end end end
      local function act(path, body, label, path2, test)
        local status, answer = request('POST', path, body)
        if status ~= 200 then report(false, 'POST ' .. path .. (label and (' ' .. label) or ''), 'answered ' .. status .. ' ' .. tostring(answer and answer.error)); return end
        if not path2 then report(true, 'POST ' .. path .. (label and (' ' .. label) or '')); return end
        local ok, seen = eventually(path2, test)
        report(ok, 'POST ' .. path .. (label and (' ' .. label) or ''), 'GET ' .. path2 .. ' never showed it')
      end
      local function seqIs(running, cue)
        return function(b)
          for _, s in ipairs(b.sequences or {}) do
            if s.no == N then return s.running == running and (cue == nil or (s.currentCue and s.currentCue.number == cue)) end
          end
        end
      end
      local function seqFader(value) return function(b) for _, s in ipairs(b.sequences or {}) do if s.no == N then return near(s.fader, value) end end end end

      act('/sequences/9001/off', nil, nil, '/sequences', seqIs(false))
      act('/sequences/9001/go', nil, nil, '/sequences', seqIs(true, 1))
      act('/sequences/9001/go', nil, 'again', '/sequences', seqIs(true, 2))
      act('/sequences/9001/goback', nil, nil, '/sequences', seqIs(true, 1))
      act('/sequences/9001/goto', { cue = 3 }, nil, '/sequences', seqIs(true, 3))
      act('/sequences/9001/pause')
      act('/sequences/9001/off', nil, 'after pause', '/sequences', seqIs(false))
      act('/sequences/9001/fader', { value = 50 }, nil, '/sequences', seqFader(50))
      act('/sequences/9001/fader', { value = 30, fader = 'rate' }, '(rate)', '/sequences', seqFader(50))
      act('/sequences/9001/fader', { value = 100 }, 'back', '/sequences', seqFader(100))

      local function execIs(running, fader)
        return function(b)
          for _, e in ipairs(b.executors or {}) do
            if e.no == 101 then return (running == nil or e.running == running) and (fader == nil or near(e.fader, fader)) end
          end
        end
      end
      act('/pages/9001/executors/101/go', nil, nil, '/pages/9001', execIs(true))
      act('/pages/9001/executors/101/fader', { value = 40 }, nil, '/pages/9001', execIs(nil, 40))
      act('/pages/9001/executors/101/fader', { value = 100 }, 'back', '/pages/9001', execIs(nil, 100))
      act('/pages/9001/executors/101/off', nil, nil, '/pages/9001', execIs(false))
      act('/pages/9001/executors/101/press', nil, nil, '/pages/9001', execIs(true))
      act('/pages/9001/executors/101/release')
      act('/pages/9001/executors/101/off', nil, 'after the key', '/pages/9001', execIs(false))

      local _, masters = request('GET', '/masters')
      local grand = masters and masters.grand and masters.grand[1]
      if grand then
        local function grandIs(value) return function(b) return b.grand and near(b.grand[1].value, value) end end
        act('/masters/grand/' .. grand.no .. '/fader', { value = 90 }, nil, '/masters', grandIs(90))
        act('/masters/grand/' .. grand.no .. '/fader', { value = grand.value }, 'back', '/masters', grandIs(grand.value))
      else skip('POST /masters/grand/<no>/fader: no grand master') end

      local function timerIs(test) return function(b) for _, t in ipairs(b.timers or {}) do if t.no == N then return test(t) end end end end
      act('/timers/9001/go', nil, nil, '/timers', timerIs(function(t) return t.elapsed ~= '0.00' end))
      act('/timers/9001/pause')
      act('/timers/9001/off', nil, nil, '/timers', timerIs(function(t) return t.elapsed == '0.00' end))

      act('/timecodes/9001/go')
      act('/timecodes/9001/goto', { seconds = 12.5 }, nil, '/timecodes/9001', function(b) return near(b.cursorSeconds, 12.5) end)
      act('/timecodes/9001/pause')
      act('/timecodes/9001/off')
      act('/macros/9001/go')
      for _, mode in ipairs({ 'highlight', 'solo', 'freeze', 'preview', 'blind' }) do
        act('/programmer/' .. mode, { on = true }, '(on)')
        act('/programmer/' .. mode, { on = false }, '(off)')
      end
      act('/programmer/clear', { scope = 'all' })

      -- Changing a cue, a part, and the test timecode's markers.
      local function change(method, path, body, label, test)
        local status, answer = request(method, path, body)
        local ok = status == 200 and (test == nil or test(answer))
        report(ok, method .. ' ' .. path .. (label and (' ' .. label) or ''), 'answered ' .. status .. ' ' .. tostring(answer and (answer.error or MA3RestAPITest.encode(answer))))
        return answer
      end
      change('PATCH', '/sequences/9001/cues/2', { inFade = 2.5, outDelay = 0.5, note = 'API' }, nil,
        function(c) return near(c.inFade, 2.5) and near(c.outDelay, 0.5) and c.note == 'API' end)
      change('PATCH', '/sequences/9001/cues/2/parts/0', { inDelay = 1 }, nil, function(p) return near(p.inDelay, 1) end)
      -- A new timecode has no tracks, so a marker is added to the first
      -- timecode that has a marker track, and deleted again.
      local _, all = request('GET', '/timecodes')
      local markerTrack, markerTimecode
      for _, timecode in ipairs(all and all.timecodes or {}) do
        for _, track in ipairs(timecode.tracks or {}) do
          if track.target == nil and not markerTrack then markerTrack, markerTimecode = track.key, timecode.no end
        end
      end
      if markerTrack then
        local path = '/timecodes/' .. markerTimecode .. '/tracks/' .. markerTrack .. '/events'
        local added = change('POST', path, { timeSeconds = 10, name = 'Test' }, '(a marker)', function(m) return near(m.timeSeconds, 10) and m.name == 'Test' end)
        if added and added.id then
          change('PATCH', path .. '/' .. added.id, { timeSeconds = 12, durationSeconds = 4 }, nil,
            function(m) return near(m.timeSeconds, 12) and near(m.durationSeconds, 4) end)
          change('DELETE', path .. '/' .. added.id, nil, nil, function(d) return d.deleted and d.deleted.name == 'Test' end)
        end
      else skip('timecode events: no timecode has a marker track') end

      for _, text in ipairs({ 'Delete Page 9001 /NoConfirm', 'Delete Sequence 9001 /NoConfirm', 'Delete Timer 9001 /NoConfirm',
        'Delete Macro 9001 /NoConfirm', 'Delete Timecode 9001 /NoConfirm' }) do command(text) end
      report(free('/sequences', 'sequences') and free('/pages', 'pages') and free('/timers', 'timers') and free('/macros', 'macros')
        and free('/timecodes', 'timecodes'), 'the test objects are deleted')
    end
  end
end

print('')
for _, line in ipairs(slow) do print('slow ' .. line) end
print(string.format('%s; %d skipped, %d slower than %d ms', failures > 0 and (failures .. ' failed') or 'all passed', skipped, #slow, SLOW_MS))
if failures > 0 then os.exit(1) end
