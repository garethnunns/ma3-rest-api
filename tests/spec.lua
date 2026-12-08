-- Checks docs/openapi.yaml has no field or response without a description,
-- and no plain value without an example.  lua5.4 tests/spec.lua
--
-- It reads the spec a line at a time, as it's written: each field under a
-- `properties:` either a flow map on one line ({ type: ..., description:
-- ..., example: ... }) or a block below its name. A field that is only a
-- `$ref` is described by the schema it names.
local lines = {}
for line in io.lines('docs/openapi.yaml') do lines[#lines + 1] = line end

local problems = {}
local function problem(n, what) problems[#problems + 1] = string.format('line %d: %s', n, what) end

local function indent(line) return #line:match('^(%s*)') end
local function blank(line) return line:match('^%s*$') or line:match('^%s*#') end

-- The lines of the block under line n: those indented more than it.
local function block(n)
  local own, out = indent(lines[n]), {}
  for i = n + 1, #lines do
    if not blank(lines[i]) then
      if indent(lines[i]) <= own then break end
      out[#out + 1] = { n = i, text = lines[i] }
    end
  end
  return out
end

-- Whether a block has this key directly in it (not in a deeper block).
local function has(n, key)
  local own = indent(lines[n])
  local first
  for _, entry in ipairs(block(n)) do
    first = first or indent(entry.text)
    if indent(entry.text) == first and entry.text:match('^%s*' .. key .. ':') then return true end
  end
  return false
end

local PLAIN = { string = true, number = true, integer = true, boolean = true }

local function checkField(n, name, rest)
  if rest:match('^{') then
    if rest:match('%$ref') and not rest:match('type:') then return end
    if not rest:match('description:') then problem(n, name .. ' has no description') end
    local kind = rest:match('type: (%a+)')
    if kind and PLAIN[kind] and not rest:match('example:') then problem(n, name .. ' has no example') end
    return
  end
  if rest ~= '' then return end
  if has(n, '%$ref') and not has(n, 'type') then return end
  if not has(n, 'description') then problem(n, name .. ' has no description') end
  local kind
  for _, entry in ipairs(block(n)) do
    kind = kind or entry.text:match('^%s*type: (%a+)%s*$')
  end
  if kind and PLAIN[kind] and not has(n, 'example') then problem(n, name .. ' has no example') end
end

for n, line in ipairs(lines) do
  -- Each field of an object.
  -- (A field called `properties`, with a type of its own, is a field, not a list of them.)
  if line:match('^%s*properties:%s*$') and not has(n, 'type') then
    local own = indent(line)
    local first
    for _, entry in ipairs(block(n)) do
      first = first or indent(entry.text)
      if indent(entry.text) == first then
        local name, rest = entry.text:match('^%s*([%w_]+):%s*(.-)%s*$')
        if name then checkField(entry.n, name, rest) end
      end
    end
  end
  -- Each response: a status with its own description, or a $ref to one.
  local status, rest = line:match("^%s*'(%d%d%d)':%s*(.-)%s*$")
  if status then
    if rest == '' and not has(n, 'description') then problem(n, 'response ' .. status .. ' has no description') end
  end
  -- An array's items, said once.
  if line:match('^%s*type: array%s*$') then
    local field = n - 1
    if not (lines[field]:match('^%s*[%w_]+:%s*$') or lines[field]:match('additionalProperties')) then field = nil end
    if field and not has(field, 'description') and not lines[field]:match('additionalProperties') then
      -- An array under a $ref'd schema name describes itself.
      if not lines[field]:match('^    %u') then problem(field, 'an array with no description') end
    end
  end
end

-- Each link to a route or tag goes somewhere: Redoc anchors a tag as
-- `#/<tag>` and a route as `#/<tag>/<operationId>`, in lower case. The
-- README's table links to the same anchors in the API docs.
local tags, operations = {}, {}
do
  local tag
  for _, line in ipairs(lines) do
    local name = line:match('^  %- name: (%a+)%s*$')
    if name then tags[name:lower()] = true end
    tag = line:match('^      tags: %[(%a+)%]') or tag
    local id = line:match('^      operationId: (%S+)')
    if id then operations[tag:lower() .. '/' .. id:lower()] = true end
  end
end
local function checkLinks(where, number, line)
  for anchor in line:gmatch('%]%([^)#]*#/([%w/]+)%)') do
    if not (tags[anchor] or operations[anchor]) then
      problems[#problems + 1] = string.format('%s line %d: no section or route for #/%s', where, number, anchor)
    end
  end
end
for n, line in ipairs(lines) do checkLinks('docs/openapi.yaml', n, line) end
local n = 0
for line in io.lines('README.md') do n = n + 1; checkLinks('README.md', n, line) end

if #problems == 0 then
  print('docs/openapi.yaml: every field and response is described, every plain value has an example, and every link goes somewhere')
else
  for _, p in ipairs(problems) do print(p) end
  print(#problems .. ' to fix in docs/openapi.yaml')
  os.exit(1)
end
