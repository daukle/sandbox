--- The calls to GitHub's API that lib/release.lua is built on, made through `gh api`. Answers a
--- problem instead of raising, and is handed `gh` as { run, parse, pause }, so a test can do both.
--- @implNote by release id, because `gh release` finds a release by its tag and picks any of them
--- while several hosts each have a draft.

local FIELDS = '{id, title: (.name // ""), notes: (.body // ""), isDraft: .draft, assets: [.assets[]'
               .. ' | {id, name, label: (.label // ""), digest: (.digest // "")}]}'

local function append(argv, values)
  for _, value in ipairs(values) do argv[#argv + 1] = value end
  return argv
end

local function call(request, attempt, arguments)
  local result = request.gh.run(append({ "api" }, arguments))
  if result.code == 0 then return result.stdout end
  return nil, "could not " .. attempt .. " on " .. request.repo .. ". " .. result.stderr
end

local function refused_with(problem, status) return problem:find("HTTP " .. status, 1, true) ~= nil end

local function releases_path(request) return "repos/" .. request.repo .. "/releases" end

local function release_path(request, id) return string.format("%s/%d", releases_path(request), id) end

local function encoded(text)
  return (text:gsub("[^%w%-%._~]", function(byte) return string.format("%%%02X", byte:byte()) end))
end

local function quoted(text) return '"' .. text:gsub('[\\"]', "\\%0") .. '"' end

local function kept_first(left, right)
  if left.isDraft ~= right.isDraft then return right.isDraft end
  return left.id < right.id
end

--- Every release of the tag, the published ones first and then the drafts by age.
--- @implNote one that is created while the pages are read can stand on two of them.
local function list(request)
  local filter = ".[] | select(.tag_name == " .. quoted(request.tag) .. ") | " .. FIELDS .. " | tojson"
  local lines, problem = call(request, "list the releases",
                              { "--paginate", releases_path(request) .. "?per_page=100", "--jq", filter })
  if problem ~= nil then return nil, problem end
  local found, seen = {}, {}
  for line in lines:gmatch("[^\r\n]+") do
    local release = request.gh.parse(line)
    if not seen[release.id] then found[#found + 1] = release end
    seen[release.id] = true
  end
  table.sort(found, kept_first)
  return found
end

local function read_at(request, path)
  local line, problem = call(request, "read the release", { "--method", "GET", path, "--jq", FIELDS .. " | tojson" })
  if line ~= nil then return request.gh.parse((line:gsub("[\r\n]+$", ""))) end
  if refused_with(problem, 404) then return nil end
  return nil, problem
end

local function read(request, id) return read_at(request, release_path(request, id)) end

--- The published release that answers under the tag.
local function read_published(request)
  return read_at(request, releases_path(request) .. "/tags/" .. encoded(request.tag))
end

local function tag_exists(request)
  local path = request.tag:gsub("[^/]+", encoded)
  local _, problem = call(request, "read the tag", { "--method", "GET", "repos/" .. request.repo .. "/git/ref/tags/"
                                                                         .. path, "--silent" })
  if problem == nil then return true end
  if refused_with(problem, 404) then return false end
  return nil, problem
end

local function create_draft(request, title)
  local id, problem = call(request, 'create release "' .. request.tag .. '"',
                           { "--method", "POST", releases_path(request), "-f", "tag_name=" .. request.tag,
                             "-f", "name=" .. title, "-f", "body=" .. request.notes, "-F", "draft=true",
                             "--jq", ".id" })
  return tonumber(id), problem
end

--- @implNote a draft that is changed without naming its tag loses it, measured 2026-12-22.
local function change(request, id, attempt, fields)
  local _, problem = call(request, attempt, append({ "--method", "PATCH", release_path(request, id), "--silent",
                                                     "-f", "tag_name=" .. request.tag }, fields))
  return problem
end

local function remove(request, id)
  local _, problem = call(request, 'remove the second draft of "' .. request.tag .. '"',
                          { "--method", "DELETE", release_path(request, id), "--silent" })
  return problem
end

local function remove_asset(request, asset)
  local _, problem = call(request, 'replace "' .. asset.name .. '"',
                          { "--method", "DELETE", string.format("%s/assets/%d", releases_path(request), asset.id),
                            "--silent" })
  return problem
end

--- Answers a problem, and whether it may be that another host has taken the name.
--- @implNote GitHub answers 422 for a name that is taken, and 404 while it is still taking it.
local function upload(request, id, file, label)
  local url = "https://uploads.github.com/" .. release_path(request, id) .. "/assets?name=" .. encoded(file.name)
              .. "&label=" .. encoded(label)
  local _, problem = call(request, 'upload "' .. file.name .. '"',
                          { "--method", "POST", url, "--input", file.path,
                            "--header", "Content-Type: application/octet-stream", "--silent" })
  return problem, problem ~= nil and (refused_with(problem, 422) or refused_with(problem, 404))
end

return { list = list, read = read, read_published = read_published, tag_exists = tag_exists,
         create_draft = create_draft, change = change, remove = remove, remove_asset = remove_asset,
         upload = upload, FIELDS = FIELDS }
