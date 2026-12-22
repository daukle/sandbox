--- Publishes files to one GitHub release that several hosts may be publishing to at once. Answers a
--- problem instead of raising. When GitHub's answers leave a doubt, that is a problem too.

local api = daukle.require("lib/api")
local assets = daukle.require("lib/assets")
local leftovers = daukle.require("lib/leftovers")

local LOOKS = 20
local SETTLING_LOOKS = 5

local function named(request) return 'release "' .. request.tag .. '"' end

local function look_until(request, look, answered)
  local problem
  for number = 1, LOOKS do
    local seen, unseen = look()
    local answer
    if unseen == nil then answer, problem = answered(seen) else problem = unseen end
    if answer ~= nil then return answer, problem end
    if number < LOOKS then request.gh.pause() end
  end
  return nil, problem
end

local function two_published(request, found)
  if found[2] == nil or found[2].isDraft then return nil end
  return 'two published releases carry the tag "' .. request.tag .. '", and only one of them answers.'
         .. ' Delete the other'
end

local function already_published(request)
  return named(request) .. ' is already published, and a step changes only a draft'
end

local function given_up_title(request) return request.tag .. " (given up)" end

local function is_given_up(request, release) return release.title == given_up_title(request) end

local function is_opened_by_a_host(request, release)
  return assets.name_and_owner(release.title) == request.tag
end

--- Collects what several looks show, since one look may miss a release that was just created.
local function remember(request, known, found)
  for _, release in ipairs(found) do
    if not is_given_up(request, release) then known[release.id] = release end
  end
end

local function oldest(known)
  local first
  for _, release in pairs(known) do
    if first == nil or release.id < first.id then first = release end
  end
  return first
end

--- The release all hosts use: the published one, or the oldest draft.
--- @implNote GitHub publishes two releases of one tag when both are asked for in the same second. It
--- listed a new draft within 4 seconds, measured 2026-12-22; five looks take about ten.
local function settle(request, own_id)
  local known, looks = {}, 0
  return look_until(request, function() return api.list(request) end, function(found)
    local doubt = two_published(request, found)
    if doubt ~= nil then return false, doubt end
    if found[1] ~= nil and not found[1].isDraft then return found[1] end
    remember(request, known, found)
    looks = looks + 1
    if looks >= SETTLING_LOOKS and next(known) ~= nil and (own_id == nil or known[own_id] ~= nil) then
      return oldest(known)
    end
    return nil, 'GitHub does not list the draft of ' .. named(request)
  end)
end

--- Removes a draft this host created in this run.
--- @implNote the title goes first and the files are looked at after it. A host that uploads here looks
--- at the title after its upload, so one of the two always sees the other.
local function give_up(request, id)
  local problem = api.change(request, id, 'give up the second draft of "' .. request.tag .. '"',
                             { "-f", "name=" .. given_up_title(request) })
  if problem ~= nil then return problem end
  local draft
  draft, problem = api.read(request, id)
  if problem ~= nil then return problem end
  if draft ~= nil and #draft.assets > 0 then
    return 'the draft this host opened for ' .. named(request) .. ' is not the oldest and holds "'
           .. draft.assets[1].name .. '", so it was left. Delete it and run again'
  end
  return draft ~= nil and api.remove(request, id) or nil
end

local function create_own_draft(request)
  return api.create_draft(request, assets.labelled(request.tag, request.host))
end

local function agree_on_a_release(request)
  local found, problem = api.list(request)
  if problem ~= nil then return nil, problem end
  local own_id
  if #found == 0 then own_id, problem = create_own_draft(request) end
  if problem ~= nil then return nil, problem end

  local release
  release, problem = settle(request, own_id)
  if not release then return nil, problem end
  if own_id ~= nil and release.id ~= own_id then problem = give_up(request, own_id) end
  if problem == nil and release.isDraft and not is_opened_by_a_host(request, release) then
    problem = named(request) .. ' is a draft someone holds back, and without DAUKLE_RELEASE_STEP everything'
              .. ' is published at once. Set it to upload to add to the draft, and to close to publish it'
  end
  return release, problem
end

--- The release as it is now, or a problem when it is no longer the one to upload to.
local function still_there(request, release)
  local current, problem = api.read(request, release.id)
  if problem ~= nil then return nil, problem end
  if current == nil or is_given_up(request, current) then
    return nil, 'the draft of ' .. named(request) .. ' this host uploads to was removed. Run again'
  end
  return current
end

local function who_took_it(request, release, file)
  local _, taken = look_until(request, function() return api.read(request, release.id) end, function(current)
    local by = current ~= nil and assets.taken_by_another(request, current, { file }) or nil
    return by ~= nil or nil, by
  end)
  return taken
end

local function upload_one(request, release, file)
  local present = assets.find(release, file)
  local problem = present ~= nil and api.remove_asset(request, present) or nil
  if problem ~= nil then return problem end
  local may_be_taken
  problem, may_be_taken = api.upload(request, release.id, file, assets.labelled(file.name, file.owner))
  return may_be_taken and who_took_it(request, release, file) or problem
end

local function upload(request, release, files)
  local current, problem = still_there(request, release)
  if problem ~= nil then return problem end
  problem = assets.taken_by_another(request, current, files)
  if problem ~= nil then return problem end
  for _, file in ipairs(files) do
    problem = upload_one(request, current, file)
    if problem ~= nil then return problem end
  end
end

local function verify(request, release, files)
  local _, problem = look_until(request, function() return still_there(request, release) end, function(current)
    local taken = assets.taken_by_another(request, current, files)
    if taken ~= nil then return false, taken end
    local differs = assets.difference(request, current, files)
    if differs == nil then return true end
    return nil, differs
  end)
  return problem
end

local function deliver(request, release, files)
  if #files == 0 then return nil end
  return upload(request, release, files) or verify(request, release, files)
end

local function comes_first(request, other, release)
  return other.id ~= release.id and not is_given_up(request, other) and (not other.isDraft or other.id < release.id)
end

--- @implNote the release under the tag is asked as well, since the listing may not show it yet.
local function problem_with_publishing(request, release)
  local found, problem = api.list(request)
  if problem ~= nil then return problem end
  found[#found + 1], problem = api.read_published(request)
  if problem ~= nil then return problem end
  for _, other in ipairs(found) do
    if comes_first(request, other, release) then
      return 'another release of the tag "' .. request.tag .. '" comes before the one this host uploaded to,'
             .. ' so it was not published. Run again'
    end
  end
end

--- @implNote GitHub answers 422 to all but one of the hosts that publish one draft in the same second.
local function is_published_by_now(request, release)
  local looks = 0
  return look_until(request, function() return api.read(request, release.id) end, function(current)
    looks = looks + 1
    if current ~= nil and not current.isDraft then return true end
    if looks >= SETTLING_LOOKS then return false end
  end)
end

local function make_public(request, release)
  local current, problem = still_there(request, release)
  if problem ~= nil or not current.isDraft then return problem end
  problem = problem_with_publishing(request, release)
  if problem ~= nil then return problem end
  local fields = { "-F", "draft=false" }
  if is_opened_by_a_host(request, current) then fields[#fields + 1] = "-f" fields[#fields + 1] = "name=" end
  if leftovers.is_marked(current) then
    fields[#fields + 1] = "-f"
    fields[#fields + 1] = "body=" .. leftovers.without_mark(current.notes)
  end
  problem = api.change(request, release.id, 'publish ' .. named(request), fields)
  return problem ~= nil and not is_published_by_now(request, release) and problem or nil
end

--- Green means that the release answering under the tag holds these files.
local function confirm_public(request, release, files)
  local _, problem = look_until(request, function() return api.read_published(request) end, function(answering)
    if answering == nil then return nil, named(request) .. ' is not public' end
    if answering.id ~= release.id then
      return false, 'another published release answers under the tag "' .. request.tag .. '", and not the one'
                    .. ' this host uploaded to. Delete one of them'
    end
    local differs = assets.taken_by_another(request, answering, files) or assets.difference(request, answering, files)
    if differs == nil then return true end
    return nil, differs
  end)
  if problem ~= nil then return problem end
  local found
  found, problem = api.list(request)
  return problem or two_published(request, found)
end

--- @implNote every host publishes the draft, not only the one that opened it, which may be gone.
local function publish_alone(request)
  local release, problem = agree_on_a_release(request)
  if problem ~= nil then return problem end
  local files = {}
  for _, list in ipairs{ request.files, request.once } do
    for _, file in ipairs(list) do files[#files + 1] = file end
  end
  return deliver(request, release, files) or make_public(request, release)
         or confirm_public(request, release, files)
end

--- The release a step works on, or nil when a few looks show none.
local function find_release(request)
  local looks = 0
  local found, problem = look_until(request, function() return api.list(request) end, function(found)
    looks = looks + 1
    return (#found > 0 or looks >= SETTLING_LOOKS) and found or nil
  end)
  if found == nil then return nil, problem end
  return found[1], two_published(request, found)
end

local function mark_leftovers(request, draft)
  local current, problem = still_there(request, draft)
  if problem ~= nil or #current.assets == 0 then return problem end
  return api.change(request, draft.id, 'mark what an earlier run left in ' .. named(request),
                    { "-f", "body=" .. leftovers.mark(current) })
end

local function open(request)
  local exists, problem = api.tag_exists(request)
  if problem ~= nil then return problem end
  if not exists then
    return 'there is no tag "' .. request.tag .. '" on ' .. request.repo .. ', and GitHub would make it from the'
           .. ' default branch, which nobody built. Push the tag first'
  end
  local release
  release, problem = find_release(request)
  if problem ~= nil then return problem end
  if release ~= nil then
    return not release.isDraft and already_published(request) or mark_leftovers(request, release)
  end
  local _
  _, problem = api.create_draft(request, "")
  return problem
end

local function opened_release(request)
  local release, problem = find_release(request)
  if release == nil and problem == nil then
    problem = 'there is no ' .. named(request) .. ': run the step "open" first'
  end
  return release, problem
end

local function upload_step(request)
  local release, problem = opened_release(request)
  if problem ~= nil then return problem end
  if not release.isDraft then return already_published(request) end
  return deliver(request, release, request.files)
end

local function unknown_files(request, release)
  local current, problem = still_there(request, release)
  if problem ~= nil then return problem end
  local left, names = leftovers.marked_ids(current), {}
  for _, asset in ipairs(current.assets) do
    if left[asset.id] or assets.name_and_owner(asset.label) == nil then names[#names + 1] = '"' .. asset.name .. '"' end
  end
  if #names == 0 then return nil end
  return named(request) .. ' holds files no host uploaded in this run: ' .. table.concat(names, ", ")
         .. '. Delete them from the draft and run "close" again'
end

local function close(request)
  local release, problem = opened_release(request)
  if problem ~= nil then return problem end
  if not release.isDraft then
    local current = api.read(request, release.id) or release
    return assets.difference(request, current, request.once) ~= nil and already_published(request)
           or confirm_public(request, release, request.once)
  end
  return deliver(request, release, request.once) or unknown_files(request, release)
         or make_public(request, release) or confirm_public(request, release, request.once)
end

local STEPS = { open = open, upload = upload_step, close = close }

local function unknown_step(step)
  if step == nil or step == "check" or STEPS[step] ~= nil then return nil end
  return 'DAUKLE_RELEASE_STEP is "' .. step .. '", and the steps are check, open, upload and close'
end

local function publish(request)
  local run = request.step == nil and publish_alone or STEPS[request.step]
  return run(request)
end

return { publish = publish, unknown_step = unknown_step, LOOKS = LOOKS, SETTLING_LOOKS = SETTLING_LOOKS }
