--- Whose a file on a release is. A file's label is `<name> (<owner>)`, and so is the title of a draft
--- a host opened, with the tag for the name.

local HOST_SYSTEMS = { windows = true, linux = true, macos = true }

local function is_owner(text)
  return text == "all hosts" or HOST_SYSTEMS[text:match("^(%l+) [%w_]+$")] == true
end

local function name_and_owner(text)
  local name, owner = text:match("^(.*) %(([^()]*)%)$")
  if name == nil or not is_owner(owner) then return nil end
  return name, owner
end

local function labelled(name, owner) return name .. " (" .. owner .. ")" end

--- @implNote the label is asked first, since GitHub renames what it stores: "b c.jar" is served as
--- "b.c.jar", measured 2026-12-22, and a file really called that is another one.
local function find(release, file)
  for _, asset in ipairs(release.assets) do
    if name_and_owner(asset.label) == file.name then return asset end
  end
  for _, asset in ipairs(release.assets) do
    if asset.name == file.name then return asset end
  end
end

local function refusal(request, asset, file)
  local name, owner = name_and_owner(asset.label)
  if name == nil then return nil end
  if name ~= file.name then
    return 'GitHub stores "' .. name .. '" from ' .. owner .. ' as "' .. asset.name .. '" on release "'
           .. request.tag .. '", so "' .. file.name .. '" from ' .. file.owner .. ' would replace it. Rename one'
  end
  if owner == file.owner then return nil end
  return '"' .. name .. '" from ' .. file.owner .. ' would replace the one ' .. owner .. ' uploaded to release "'
         .. request.tag .. '". Give each host its own name, with {os} and {arch} in "files"'
end

local function taken_by_another(request, release, files)
  for _, file in ipairs(files) do
    local asset = find(release, file)
    local problem = asset ~= nil and refusal(request, asset, file) or nil
    if problem ~= nil then return problem end
  end
end

local function difference(request, release, files)
  for _, file in ipairs(files) do
    local asset = find(release, file)
    local reported = asset == nil and "no such file" or asset.digest == "" and "no digest" or asset.digest
    if reported ~= "sha256:" .. file.digest then
      return 'release "' .. request.tag .. '" does not hold "' .. file.name .. '" as this host has it: GitHub'
             .. ' reports ' .. reported .. ', the local file is sha256:' .. file.digest
    end
  end
end

return { name_and_owner = name_and_owner, labelled = labelled, find = find, taken_by_another = taken_by_another,
         difference = difference }
