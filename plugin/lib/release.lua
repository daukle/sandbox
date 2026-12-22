--- Publishes files to one GitHub release that several hosts may be publishing to at once.
---
--- @implNote answers a problem instead of raising, for the reason lib/files.lua gives. `gh` is
--- handed in as { run, parse, pause }, so a test can put a second host between two calls.

local LOOKS = 20

local VIEW_FILTER = '{isDraft, assets: [.assets[] | {name, state, label: (.label // ""), digest: (.digest // "")}]}'

local HOST_SYSTEMS = { windows = true, linux = true, macos = true }

local NO_RELEASE = "release not found"

-- The three ways gh says another process created the release first, each measured on 2026-10-28.
-- Its exit code is 1 for every failure.
local LOST_RACES = {
  "a release with the same tag name already exists",
  "Release.tag_name already exists",
  "Published releases must have a valid tag",
}

local EMPTY_REPOSITORY = "Repository is empty."

local function holds(text, clause) return text:find(clause, 1, true) ~= nil end

local function lost_the_create_race(result)
  if result.code == 0 or holds(result.stderr, EMPTY_REPOSITORY) then return false end
  for _, clause in ipairs(LOST_RACES) do
    if holds(result.stderr, clause) then return true end
  end
  return false
end

local function failure(command, result)
  return "gh release " .. command .. " exited with code " .. result.code .. ": " .. result.stderr
end

local function release_call(request, command)
  return { "release", command, request.tag, "--repo", request.repo }
end

local function append(argv, values)
  for _, value in ipairs(values) do argv[#argv + 1] = value end
  return argv
end

local function labelled(files)
  local arguments = {}
  for index, file in ipairs(files) do
    arguments[index] = file.path .. "#" .. file.name .. " (" .. file.owner .. ")"
  end
  return arguments
end

local function view(request)
  local result = request.gh.run(append(release_call(request, "view"),
                                       { "--json", "assets,isDraft", "--jq", VIEW_FILTER }))
  if result.code == 0 then return request.gh.parse(result.stdout) end
  if holds(result.stderr, NO_RELEASE) then return nil end
  return nil, failure("view", result)
end

local function create(request, arguments)
  return request.gh.run(append(append(release_call(request, "create"), { "--notes", request.notes }), arguments))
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
local function asset_of(state, file)
  for _, asset in ipairs(state.assets) do
    if asset.name == file.name or owner_in(asset, file.name) ~= nil then return asset end
  end
end

local function taken_by_another(request, state, files)
  for _, file in ipairs(files) do
    local asset = asset_of(state, file)
    local owner = asset ~= nil and owner_in(asset, file.name) or nil
    if owner ~= nil and owner ~= file.owner then
      return '"' .. file.name .. '" from ' .. file.owner .. ' would replace the one ' .. owner
             .. ' uploaded to release "' .. request.tag .. '". Give each host its own name, with {os} and'
             .. ' {arch} in "files"'
    end
  end
end

local function split_by_presence(state, files)
  local new, present = {}, {}
  for _, file in ipairs(files) do
    local list = asset_of(state, file) == nil and new or present
    list[#list + 1] = file
  end
  return new, present
end

local function send(request, files, flags)
  if #files == 0 then return nil end
  local result = request.gh.run(append(append(release_call(request, "upload"), flags), labelled(files)))
  if result.code == 0 then return nil end
  local state = view(request)
  return state ~= nil and taken_by_another(request, state, files) or failure("upload", result)
end

--- @implNote --clobber goes only to a file this host may replace. Without it GitHub itself refuses
--- a name taken since the look, which no look of ours could close.
local function upload(request, state, files)
  local problem = taken_by_another(request, state, files)
  if problem ~= nil then return problem end
  local new, present = split_by_presence(state, files)
  return send(request, new, {}) or send(request, present, { "--clobber" })
end

local function difference(request, state, files)
  for _, file in ipairs(files) do
    local asset = asset_of(state, file)
    local found = asset ~= nil and (asset.digest ~= "" and asset.digest or "no digest") or "no such file"
    if found ~= "sha256:" .. file.digest then
      return 'release "' .. request.tag .. '" does not hold "' .. file.name .. '" as this host has it: GitHub'
             .. ' reports ' .. found .. ', the local file is sha256:' .. file.digest
    end
  end
end

local function look_until(request, answered)
  local problem
  for look = 1, LOOKS do
    local state, unseen = view(request)
    local done
    done, problem = answered(state, unseen)
    if done then return state, problem end
    if look < LOOKS then request.gh.pause() end
  end
  return nil, problem
end

local function verify(request, files, may_be_draft)
  local _, problem = look_until(request, function(state, unseen)
    if state == nil then return false, unseen or 'release "' .. request.tag .. '" is gone after the upload' end
    local taken = taken_by_another(request, state, files)
    if taken ~= nil then return true, taken end
    if state.isDraft and not may_be_draft then
      return false, 'release "' .. request.tag .. '" is still a draft after the upload'
    end
    local differs = difference(request, state, files)
    return differs == nil, differs
  end)
  return problem
end

--- @implNote gh creates a release as a draft, fills it and publishes it, and deletes it if another
--- host published first. A file added to such a draft goes with it, so a draft is waited for; one
--- that stays is held back by a person.
local function wait_for_a_draft_to_settle(request)
  local last
  local state = look_until(request, function(found)
    last = found
    return found == nil or not found.isDraft
  end)
  return state or last
end

local function wait_until_published(request)
  return look_until(request, function(state, unseen)
    if state ~= nil and not state.isDraft then return true end
    return false, unseen or 'another host created release "' .. request.tag .. '" and did not publish it'
  end)
end

local function publish_alone(request)
  local files = append(append({}, request.files), request.once)
  local state = wait_for_a_draft_to_settle(request)
  if state == nil then
    local created = create(request, labelled(files))
    if created.code == 0 then return verify(request, files, false) end
    if not lost_the_create_race(created) then return failure("create", created) end
    local problem
    state, problem = wait_until_published(request)
    if state == nil then return problem end
  end
  return upload(request, state, files) or verify(request, files, state.isDraft)
end

local function already_published(request)
  return 'release "' .. request.tag .. '" is already published, and a step changes only a draft'
end

local function open(request)
  local state, problem = view(request)
  if problem ~= nil then return problem end
  if state ~= nil then return not state.isDraft and already_published(request) or nil end
  local created = create(request, { "--draft" })
  return created.code ~= 0 and failure("create", created) or nil
end

local function opened_draft(request)
  local state, problem = view(request)
  if problem ~= nil then return nil, problem end
  if state == nil then
    return nil, 'there is no release "' .. request.tag .. '": run the step "open" first'
  end
  if not state.isDraft then return nil, already_published(request) end
  return state
end

local function add_to_the_draft(request, files)
  local state, problem = opened_draft(request)
  if problem ~= nil or #files == 0 then return problem end
  return upload(request, state, files) or verify(request, files, true)
end

local function upload_step(request) return add_to_the_draft(request, request.files) end

local function close(request)
  local problem = add_to_the_draft(request, request.once)
  if problem ~= nil then return problem end
  local edited = request.gh.run(append(release_call(request, "edit"), { "--draft=false" }))
  return edited.code ~= 0 and failure("edit", edited) or nil
end

local STEPS = { open = open, upload = upload_step, close = close }

local function unknown_step(step)
  if step == nil or STEPS[step] ~= nil then return nil end
  return 'DAUKLE_RELEASE_STEP is "' .. step .. '", and the steps are open, upload and close'
end

local function publish(request)
  local run = request.step == nil and publish_alone or STEPS[request.step]
  return run(request)
end

return { publish = publish, unknown_step = unknown_step, lost_the_create_race = lost_the_create_race,
         VIEW_FILTER = VIEW_FILTER, LOOKS = LOOKS }
