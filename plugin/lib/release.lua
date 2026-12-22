--- Publishes files to one GitHub release that several hosts may be publishing to at once. Answers a
--- problem instead of raising, and is handed `gh` as { run, parse, pause }, so a test can do both.

local LOOKS = 20
local DELIVERIES = 2

local FIELDS = '{id, title: (.name // ""), isDraft: .draft, assets: [.assets[]'
               .. ' | {name, label: (.label // ""), digest: (.digest // "")}]}'

local HOST_SYSTEMS = { windows = true, linux = true, macos = true }

local function append(argv, values)
  for _, value in ipairs(values) do argv[#argv + 1] = value end
  return argv
end

local function run(request, argv)
  local result = request.gh.run(argv)
  if result.code == 0 then return result end
  return nil, "gh " .. argv[1] .. " " .. argv[2] .. " exited with code " .. result.code .. ": " .. result.stderr
end

local function run_on_release(request, command, arguments)
  local _, problem = run(request, append({ "release", command, request.tag, "--repo", request.repo }, arguments))
  return problem
end

local function quoted(text) return '"' .. text:gsub('[\\"]', "\\%0") .. '"' end

local function oldest_first(left, right)
  if left.isDraft ~= right.isDraft then return right.isDraft end
  return left.id < right.id
end

--- Every release of the tag, the published one first and then the drafts by age.
--- @implNote `gh release view` answers one of them, and not always the same one.
local function look(request)
  local filter = ".[] | select(.tag_name == " .. quoted(request.tag) .. ") | " .. FIELDS .. " | tojson"
  local result, problem = run(request, { "api", "--paginate", "repos/" .. request.repo .. "/releases?per_page=100",
                                         "--jq", filter })
  if problem ~= nil then return nil, problem end
  local found = {}
  for line in result.stdout:gmatch("[^\r\n]+") do found[#found + 1] = request.gh.parse(line) end
  table.sort(found, oldest_first)
  return found
end

local function look_until(request, answered)
  local problem
  for number = 1, LOOKS do
    local found, unseen = look(request)
    local answer
    if found ~= nil then answer, problem = answered(found) else problem = unseen end
    if answer ~= nil then return answer, problem end
    if number < LOOKS then request.gh.pause() end
  end
  return nil, problem
end

--- The title of a draft this host is about to publish. A draft without it is held back by a person
--- or by the step `open`, and is never published here.
local function own_title(request) return request.tag .. " (" .. request.host .. ")" end

local function is_own_draft(request, release)
  return release.isDraft and release.title == own_title(request)
end

local function several(request, found)
  return #found .. ' releases carry the tag "' .. request.tag .. '", and a file can be on only one of them.'
         .. ' Delete the ones that are not wanted'
end

local function api_on_release(request, method, release, fields)
  local argv = { "api", "--method", method, "repos/" .. request.repo .. "/releases/" .. release.id, "--silent" }
  local _, problem = run(request, append(argv, fields))
  return problem
end

--- A draft left by an earlier run may hold files other hosts uploaded, so only an empty one goes.
local function may_be_removed(request, release)
  return is_own_draft(request, release) and (request.has_created or #release.assets == 0)
end

local function remove_surplus_drafts(request, found)
  for index = 2, #found do
    if may_be_removed(request, found[index]) then api_on_release(request, "DELETE", found[index], {}) end
  end
end

--- @implNote GitHub publishes two releases under one tag when both are asked for in the same second,
--- measured 2026-12-22. So hosts create empty drafts, all keep the oldest, and one host publishes it.
local function agree_on_one(request)
  return look_until(request, function(found)
    if #found == 1 then return found[1] end
    remove_surplus_drafts(request, found)
    return nil, #found == 0 and 'release "' .. request.tag .. '" is gone' or several(request, found)
  end)
end

local function is_owner(text)
  return text == "all hosts" or HOST_SYSTEMS[text:match("^(%l+) [%w_]+$")] == true
end

local function owner_in(asset, name)
  local prefix = name .. " ("
  if asset.label:sub(1, #prefix) ~= prefix or asset.label:sub(-1) ~= ")" then return nil end
  local owner = asset.label:sub(#prefix + 1, -2)
  return is_owner(owner) and owner or nil
end

--- @implNote the label is asked too, since GitHub renames what it stores: "b c.jar" is served as
--- "b.c.jar", measured 2026-12-22.
local function asset_of(release, file)
  for _, asset in ipairs(release.assets) do
    if asset.name == file.name or owner_in(asset, file.name) ~= nil then return asset end
  end
end

local function taken_by_another(request, release, files)
  for _, file in ipairs(files) do
    local asset = asset_of(release, file)
    local owner = asset ~= nil and owner_in(asset, file.name) or nil
    if owner ~= nil and owner ~= file.owner then
      return '"' .. file.name .. '" from ' .. file.owner .. ' would replace the one ' .. owner
             .. ' uploaded to release "' .. request.tag .. '". Give each host its own name, with {os} and'
             .. ' {arch} in "files"'
    end
  end
end

local function split_by_presence(release, files)
  local new, present = {}, {}
  for _, file in ipairs(files) do
    local list = asset_of(release, file) == nil and new or present
    list[#list + 1] = file
  end
  return new, present
end

local function labelled(files)
  local arguments = {}
  for index, file in ipairs(files) do
    arguments[index] = file.path .. "#" .. file.name .. " (" .. file.owner .. ")"
  end
  return arguments
end

local function send(request, files, flags)
  if #files == 0 then return nil end
  local problem = run_on_release(request, "upload", append(flags, labelled(files)))
  if problem == nil then return nil end
  local found = look(request)
  return found ~= nil and #found > 0 and taken_by_another(request, found[1], files) or problem
end

--- @implNote --clobber goes only to a file this host may replace. Without it GitHub itself refuses
--- a name taken since the look, which no look of ours could close.
local function upload(request, release, files)
  local problem = taken_by_another(request, release, files)
  if problem ~= nil then return problem end
  local new, present = split_by_presence(release, files)
  return send(request, new, {}) or send(request, present, { "--clobber" })
end

local function difference(request, release, files)
  for _, file in ipairs(files) do
    local asset = asset_of(release, file)
    local reported = asset == nil and "no such file" or asset.digest == "" and "no digest" or asset.digest
    if reported ~= "sha256:" .. file.digest then
      return 'release "' .. request.tag .. '" does not hold "' .. file.name .. '" as this host has it: GitHub'
             .. ' reports ' .. reported .. ', the local file is sha256:' .. file.digest, asset == nil
    end
  end
end

--- Answers a problem, and whether a file is missing altogether, which another upload can mend.
local function verify(request, files)
  local is_missing = false
  local _, problem = look_until(request, function(found)
    if #found == 0 then return nil, 'release "' .. request.tag .. '" is gone after the upload' end
    local taken = taken_by_another(request, found[1], files)
    if taken ~= nil then return false, taken end
    local differs
    differs, is_missing = difference(request, found[1], files)
    if differs == nil then return true end
    return nil, differs
  end)
  return problem, is_missing
end

--- @implNote gh finds the release by its tag, so an upload can still land in the draft of a host that
--- arrived a moment ago and removes it again. The file is then missing, and is sent once more.
local function deliver(request, files)
  local release, problem, is_missing
  for _ = 1, DELIVERIES do
    release, problem = agree_on_one(request)
    if release == nil then return nil, problem end
    problem = upload(request, release, files)
    if problem ~= nil then return nil, problem end
    problem, is_missing = verify(request, files)
    if problem == nil then return release end
    if not is_missing then return nil, problem end
  end
  return nil, problem
end

local function publish_draft(request, release)
  local fields = { "-F", "draft=false" }
  if is_own_draft(request, release) then append(fields, { "-f", "name=" }) end
  return api_on_release(request, "PATCH", release, fields)
end

local function published_twice(request)
  local found, problem = look(request)
  if problem ~= nil then return problem end
  return #found > 1 and several(request, found) or nil
end

local function create_draft(request, flags)
  return run_on_release(request, "create", append({ "--notes", request.notes, "--draft" }, flags))
end

local function publish_alone(request)
  local found, problem = look(request)
  if problem ~= nil then return problem end
  if #found == 0 then
    problem = create_draft(request, { "--title", own_title(request) })
    if problem ~= nil then return problem end
    request.has_created = true
  end
  local release
  release, problem = deliver(request, append(append({}, request.files), request.once))
  if problem ~= nil then return problem end
  if not is_own_draft(request, release) then return nil end
  return publish_draft(request, release) or published_twice(request)
end

local function already_published(request)
  return 'release "' .. request.tag .. '" is already published, and a step changes only a draft'
end

local function held_draft(request)
  local found, problem = look(request)
  if problem ~= nil then return nil, problem end
  if #found > 0 and not found[1].isDraft then return nil, already_published(request) end
  if #found > 1 then return nil, several(request, found) end
  return found[1]
end

local function open(request)
  local draft, problem = held_draft(request)
  if draft ~= nil or problem ~= nil then return problem end
  return create_draft(request, {})
end

local function add_to_the_draft(request, files)
  local draft, problem = held_draft(request)
  if problem ~= nil then return nil, problem end
  if draft == nil then
    return nil, 'there is no release "' .. request.tag .. '": run the step "open" first'
  end
  if #files == 0 then return draft end
  return deliver(request, files)
end

local function upload_step(request)
  local _, problem = add_to_the_draft(request, request.files)
  return problem
end

local function close(request)
  local draft, problem = add_to_the_draft(request, request.once)
  if problem ~= nil then return problem end
  return publish_draft(request, draft)
end

local STEPS = { open = open, upload = upload_step, close = close }

local function unknown_step(step)
  if step == nil or STEPS[step] ~= nil then return nil end
  return 'DAUKLE_RELEASE_STEP is "' .. step .. '", and the steps are open, upload and close'
end

local function publish(request)
  local steps = request.step == nil and publish_alone or STEPS[request.step]
  return steps(request)
end

return { publish = publish, unknown_step = unknown_step, FIELDS = FIELDS, LOOKS = LOOKS }
