--- Reads a list of files a manifest publishes: what each is called on the release, where it lies
--- in the project, and which host owns it there.
---
--- @implNote answers a problem instead of raising, because the sandbox has no pcall and a test
--- could not catch it.

local ALL_HOSTS = "all hosts"

local function interpolate(template, values)
  local unknown
  local text = template:gsub("{([^{}]*)}", function(name)
    if values[name] == nil then unknown = unknown or name end
    return values[name]
  end)
  return text, unknown
end

local function placeholders_of(request)
  if request.key == "once" then return { version = request.version }, "{version}" end
  return { version = request.version, os = request.host.os, arch = request.host.arch },
         "{version}, {os} and {arch}"
end

local function owner_of(request)
  if request.key == "once" then return ALL_HOSTS end
  return request.host.os .. " " .. request.host.arch
end

local function with_slashes(path, host)
  if host.os ~= "windows" then return path end
  return (path:gsub("\\", "/"))
end

local function is_absolute(path)
  return path:sub(1, 1) == "/" or path:find("^%a:") ~= nil
end

local function resolve(directory, path)
  local segments = {}
  for segment in (directory .. "/" .. path):gmatch("[^/]+") do
    if segment == ".." then
      if #segments == 0 then return nil end
      segments[#segments] = nil
    elseif segment ~= "." then
      segments[#segments + 1] = segment
    end
  end
  return table.concat(segments, "/")
end

local function empty_list(request)
  if request.key == "once" then
    return request.publisher .. ".once names no file. It lists what one host uploads for all of them,"
           .. " so leave it out when there is none"
  end
  return request.publisher .. ' needs a "files" list naming at least one file to upload:'
         .. ' a release with no asset is not a publish'
end

--[[ daukle never runs a shell, so a "*" reaches gh as a literal asterisk and it
     reports a file it cannot find. The mistake is what the shape invites, so it
     is answered here rather than by the tool. ]]
local function glob(where, path)
  if path:find("*", 1, true) == nil then return nil end
  return where .. ' holds "' .. path .. '", and there are no globs here: daukle runs no shell, so spell'
         .. ' every file and interpolate a version with {version}'
end

local function label(where, path)
  if path:find("#", 1, true) == nil then return nil end
  return where .. ' holds "' .. path .. '". gh reads what follows a "#" as the label, which is where'
         .. ' the host that uploaded a file is written'
end

local function read_one(request, path)
  local where = request.publisher .. "." .. request.key
  local problem = glob(where, path) or label(where, path)
  if problem ~= nil then return nil, problem end

  local values, taken = placeholders_of(request)
  local named, unknown = interpolate(path, values)
  if unknown ~= nil then
    return nil, where .. ' holds "' .. path .. '", and there is no {' .. unknown .. '}: this list takes '
                .. taken
  end

  local slashed = with_slashes(named, request.host)
  local in_project = not is_absolute(slashed) and resolve(request.directory, slashed) or nil
  if in_project == nil then
    return nil, where .. ' holds "' .. path .. '", which is outside the project. What arrives on the'
                .. ' release is compared with the local file, and daukle reads none out there'
  end
  return { path = named, name = in_project:match("[^/]+$"), in_project = in_project,
           owner = owner_of(request) }
end

local function read(request)
  if type(request.declared) ~= "table" or #request.declared == 0 then return nil, empty_list(request) end
  local found = {}
  for index, path in ipairs(request.declared) do
    if type(path) ~= "string" or path == "" then
      return nil, request.publisher .. "." .. request.key .. "[" .. index .. "] must be a file path"
    end
    local file, problem = read_one(request, path)
    if problem ~= nil then return nil, problem end
    found[index] = file
  end
  return found
end

local function repeated_name(publisher, lists)
  local seen = {}
  for _, list in ipairs(lists) do
    for _, file in ipairs(list) do
      if seen[file.name] then
        return publisher .. ' names two files "' .. file.name .. '", and a release holds one file of a name'
      end
      seen[file.name] = true
    end
  end
end

return { read = read, repeated_name = repeated_name }
