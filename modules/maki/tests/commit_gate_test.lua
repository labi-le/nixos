local handler

maki = {
  api = {
    set_slot = function(_, callback)
      handler = callback
    end,
  },
}

dofile("modules/maki/lua/commit_gate.lua")

local function run(command)
  local input = { command = command }
  local previous = function(value)
    return value
  end
  return handler(previous, input, {})
end

local function blocked(command)
  local result, reason = run(command)
  return result == nil and type(reason) == "string"
end

local cases = {
  { "git reset --hard", true },
  { "git reset --soft HEAD~1", false },
  { "git push --force origin feature", true },
  { "git push --force-with-lease origin feature", false },
  { "git add -A", true },
  { "git add --all", true },
  { "git add .", true },
  { "git add -N .", false },
  { "git add file.txt", false },
  { "git commit --amend -m 'maki: ok'", true },
  { "git commit -m 'maki: ok'", false },
}

local failed = 0
for _, case in ipairs(cases) do
  local actual = blocked(case[1])
  if actual ~= case[2] then
    failed = failed + 1
    io.stderr:write(string.format("fail: %s expected blocked=%s got %s\n", case[1], tostring(case[2]), tostring(actual)))
  end
end

if failed > 0 then
  os.exit(1)
end
print("commit_gate: " .. #cases .. " cases passed")
