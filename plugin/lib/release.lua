--- Publishes files to one GitHub release that several hosts may be publishing to at once. Answers a
--- problem instead of raising, and is handed `gh` as { run, parse, pause }, so a test can do both.
--- @implNote speaks to the API by release id, because `gh release` finds a release by its tag and
--- picks any of them while several hosts each have a draft.

local LOOKS = 20

local FIELDS = '{id, title: (.name // ""), isDraft: .draft, assets: [.assets[]'
               .. ' | {id, name, label: (.label // ""), digest: (.digest // "")}]}'

local HOST_SYSTEMS = { windows = true, linux = true, macos = true }

local function append(argv, values)
  for _, value in ipairs(values) do argv[#argv + 1] = value end
  return argv
end

local function call(request, attempt, arguments)
  local result = request.gh.run(append({ "api" }, arguments))
  if result.code == 0 then return result.stdout end
  return nil, "could not " .. attempt .. " on " .. request.repo .. ". " .. result.stderr
end

local function releases_path(request) return "repos/" .. request.repo .. "/releases" end

local function release_path(request, id) return string.format("%s/%d", releases_path(request), id) end

local function asset_path(request, id) return string.format("%s/assets/%d", releases_path(request), id) end

local function quoted(text) return '"' .. text:gsub('[\\"]', "\\%0") .. '"' end

local function kept_first(left, right)
  if left.isDraft ~= right.isDraft then return right.isDraft end
  return left.id < right.id
end

--- Every release of the tag. The first is the one all hosts use: the published one, else the oldest.
local function look(request)
  local filter = ".[] | select(.tag_name == " .. quoted(request.tag) .. ") | " .. FIELDS .. " | tojson"
  local lines, problem = call(request, "list the releases",
                              { "--paginate", releases_path(request) .. "?per_page=100", "--jq", filter })
  if problem ~= nil then return nil, problem end
  local found = {}
  for line in lines:gmatch("[^\r\n]+") do found[#found + 1] = request.gh.parse(line) end
  table.sort(found, kept_first)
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

local function with_id(list, id)
  for _, one in ipairs(list) do
    if one.id == id then return one end
  end
end

local function is_owner(text)
  return text == "all hosts" or HOST_SYSTEMS[text:match("^(%l+) [%w_]+$")] == true
end

--- The owner in `<name> (<owner>)`, which labels a file and titles a draft a host is to publish.
local function owner_in(text, name)
  local prefix = name .. " ("
  if text:sub(1, #prefix) ~= prefix or text:sub(-1) ~= ")" then return nil end
  local owner = text:sub(#prefix + 1, -2)
  return is_owner(owner) and owner or nil
end

--- @implNote the label is asked too, since GitHub renames what it stores: "b c.jar" is served as
--- "b.c.jar", measured 2026-12-22.
local function asset_of(release, file)
  for _, asset in ipairs(release.assets) do
    if asset.name == file.name or owner_in(asset.label, file.name) ~= nil then return asset end
  end
end

local function taken_by_another(request, release, files)
  for _, file in ipairs(files) do
    local asset = asset_of(release, file)
    local owner = asset ~= nil and owner_in(asset.label, file.name) or nil
    if owner ~= nil and owner ~= file.owner then
      return '"' .. file.name .. '" from ' .. file.owner .. ' would replace the one ' .. owner
             .. ' uploaded to release "' .. request.tag .. '". Give each host its own name, with {os} and'
             .. ' {arch} in "files"'
    end
  end
end

local function encoded(text)
  return (text:gsub("[^%w%-%._~]", function(byte) return string.format("%%%02X", byte:byte()) end))
end

local function upload_url(request, release, file)
  return "https://uploads.github.com/" .. release_path(request, release.id) .. "/assets?name=" .. encoded(file.name)
         .. "&label=" .. encoded(file.name .. " (" .. file.owner .. ")")
end

local function remove_asset(request, asset)
  local _, problem = call(request, 'replace "' .. asset.name .. '"',
                          { "--method", "DELETE", asset_path(request, asset.id), "--silent" })
  return problem
end

--- @implNote GitHub answers 422 for a name another host took since the look, and 404 while it is
--- still taking that upload. Neither says whose it is, and the listing may lag a second or two.
local function may_be_taken(refused)
  return refused:find("HTTP 422", 1, true) ~= nil or refused:find("HTTP 404", 1, true) ~= nil
end

local function who_took_it(request, release, file)
  local _, taken = look_until(request, function(found)
    local current = with_id(found, release.id)
    local by = current ~= nil and taken_by_another(request, current, { file }) or nil
    return by ~= nil or nil, by
  end)
  return taken
end

local function upload_one(request, release, file)
  local present = asset_of(release, file)
  local problem = present ~= nil and remove_asset(request, present) or nil
  if problem ~= nil then return problem end
  local _, refused = call(request, 'upload "' .. file.name .. '"',
                          { "--method", "POST", upload_url(request, release, file), "--input", file.path,
                            "--header", "Content-Type: application/octet-stream", "--silent" })
  if refused == nil or not may_be_taken(refused) then return refused end
  return who_took_it(request, release, file) or refused
end

local function upload(request, release, files)
  local problem = taken_by_another(request, release, files)
  if problem ~= nil then return problem end
  for _, file in ipairs(files) do
    problem = upload_one(request, release, file)
    if problem ~= nil then return problem end
  end
end

local function difference(request, release, files)
  for _, file in ipairs(files) do
    local asset = asset_of(release, file)
    local reported = asset == nil and "no such file" or asset.digest == "" and "no digest" or asset.digest
    if reported ~= "sha256:" .. file.digest then
      return 'release "' .. request.tag .. '" does not hold "' .. file.name .. '" as this host has it: GitHub'
             .. ' reports ' .. reported .. ', the local file is sha256:' .. file.digest
    end
  end
end

local function verify(request, release, files)
  local _, problem = look_until(request, function(found)
    local current = with_id(found, release.id)
    if current == nil then return nil, 'release "' .. request.tag .. '" is gone after the upload' end
    local taken = taken_by_another(request, current, files)
    if taken ~= nil then return false, taken end
    local differs = difference(request, current, files)
    if differs == nil then return true end
    return nil, differs
  end)
  return problem
end

local function deliver(request, release, files)
  return upload(request, release, files) or verify(request, release, files)
end

--- Answers when the listing shows the release published, and no second one beside it.
local function confirm_published(request, release)
  local _, problem = look_until(request, function(found)
    if found[2] ~= nil and not found[2].isDraft then
      return false, 'two published releases carry the tag "' .. request.tag .. '", and only one of them'
                    .. ' answers. Delete the other'
    end
    if found[1] ~= nil and found[1].id == release.id and not found[1].isDraft then return true end
    return nil, 'release "' .. request.tag .. '" is not published yet'
  end)
  return problem
end

local function publish_draft(request, release)
  local fields = { "--method", "PATCH", release_path(request, release.id), "-F", "draft=false", "--silent" }
  if owner_in(release.title, request.tag) ~= nil then append(fields, { "-f", "name=" }) end
  local _, problem = call(request, 'publish release "' .. request.tag .. '"', fields)
  return problem or confirm_published(request, release)
end

local function create_draft(request, title)
  local id, problem = call(request, 'create release "' .. request.tag .. '"',
                           { "--method", "POST", releases_path(request), "-f", "tag_name=" .. request.tag,
                             "-f", "name=" .. title, "-f", "body=" .. request.notes, "-F", "draft=true",
                             "--jq", ".id" })
  return tonumber(id), problem
end

local function remove_draft(request, id)
  local _, problem = call(request, 'remove the second draft of "' .. request.tag .. '"',
                          { "--method", "DELETE", release_path(request, id), "--silent" })
  return problem
end

--- @implNote GitHub publishes two releases under one tag when both are asked for in the same second,
--- so hosts settle on the oldest draft first. A listing that shows this host's own draft shows every
--- older one too; an earlier listing may show neither.
local function settle_on_a_draft(request)
  local id, problem = create_draft(request, request.tag .. " (" .. request.host .. ")")
  if problem ~= nil then return nil, problem end
  local found
  found, problem = look_until(request, function(listed)
    if with_id(listed, id) ~= nil then return listed end
    return nil, 'GitHub does not list the draft this host created for "' .. request.tag .. '"'
  end)
  if found == nil then return nil, problem end
  if found[1].id ~= id then problem = remove_draft(request, id) end
  return found[1], problem
end

--- A draft without a host in its title is held back by a person or by the step `open`.
local function is_for_this_host_to_publish(request, release)
  return release.isDraft and owner_in(release.title, request.tag) == request.host
end

local function publish_alone(request)
  local found, problem = look(request)
  if problem ~= nil then return problem end
  local release = found[1]
  if release == nil then
    release, problem = settle_on_a_draft(request)
    if problem ~= nil then return problem end
  end
  problem = deliver(request, release, append(append({}, request.files), request.once))
  if problem ~= nil or not is_for_this_host_to_publish(request, release) then return problem end
  return publish_draft(request, release)
end

local function held_draft(request)
  local found, problem = look(request)
  if problem ~= nil then return nil, problem end
  if found[1] ~= nil and not found[1].isDraft then
    return nil, 'release "' .. request.tag .. '" is already published, and a step changes only a draft'
  end
  return found[1]
end

local function open(request)
  local draft, problem = held_draft(request)
  if draft ~= nil or problem ~= nil then return problem end
  local _
  _, problem = create_draft(request, "")
  return problem
end

local function add_to_the_draft(request, files)
  local draft, problem = held_draft(request)
  if problem ~= nil then return nil, problem end
  if draft == nil then
    return nil, 'there is no release "' .. request.tag .. '": run the step "open" first'
  end
  return draft, deliver(request, draft, files)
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
