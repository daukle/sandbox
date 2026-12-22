daukle.plugin{ api = 2, uses = { "fetch", "cache", "env", "parse", "exec", "provision",
                               "tool", "digest", "json_parse" },
              env = { "DAUKLE_TOKEN", "GITHUB_TOKEN", "DAUKLE_RELEASE_STEP" } }

--- The replacement is a function so a version containing "%" is not read as a
--- capture reference, and the extra parentheses drop gsub's match count.
local function substitute_version(template, version)
  return (template:gsub("{version}", function() return version end))
end

--- An absent key takes the fallback, but a key written with the wrong type is
--- the manifest author's mistake and must name where, since a non-string would
--- otherwise surface only as a concatenation failure inside this plugin.
local function optional_string(block, key, project, fallback)
  local value = block[key]
  if value == nil then return fallback end
  if type(value) ~= "string" then
    error("sources." .. project .. "." .. key .. " must be a string")
  end
  return value
end

--- DAUKLE_TOKEN wins over GITHUB_TOKEN, so a daukle-specific token cannot be
--- shadowed by whatever the surrounding CI already exports.
local function authorization()
  local token = daukle.env("DAUKLE_TOKEN")
  if token == nil or token == "" then token = daukle.env("GITHUB_TOKEN") end
  if token == nil or token == "" then return nil end
  return { Authorization = "Bearer " .. token }
end

daukle.source{
  name = "github-releases",
  load = function(project, block, base_dir)
    if type(block.repo) ~= "string" then error("sources." .. project .. " has no \"repo\"") end
    if type(block.version) ~= "string" then error("sources." .. project .. " has no \"version\"") end

    local asset = optional_string(block, "asset", project, "daukle.toml")
    local tag_template = optional_string(block, "tag", project, "{version}")
    local tag = substitute_version(tag_template, block.version)
    local url = "https://github.com/" .. block.repo .. "/releases/download/" .. tag .. "/" .. asset

    -- daukle.cache writes whatever the producer returns, so the parse has to
    -- happen here too or an unparseable body would be served from cache next run.
    local text = daukle.cache(project, block.version, url, function()
      local body = daukle.fetch(url, authorization())
      daukle.parse(body, asset)
      return body
    end)
    return daukle.parse(text, asset)
  end,
}

--- Publishes files a toolchain built as assets on a GitHub release.
---
--- @implNote core cannot upload: there is no POST or PUT behind any verb and no
--- listing verb either, which is why this runs a tool rather than speaking to
--- the API itself. The publishing spec records that as model B and measured
--- the three core gaps model A would need.
local gh = daukle.require("lib/gh")
local files = daukle.require("lib/files")
local release = daukle.require("lib/release")

local KEYS = { "repo", "tokenEnv", "tag", "files", "notes", "once" }

local function known_keys()
  return table.concat(KEYS, ", ")
end

local function refuse_an_unknown_key(name, config)
  local allowed = {}
  for index = 1, #KEYS do allowed[KEYS[index]] = true end
  for key in pairs(config) do
    if not allowed[key] then
      error('publish.' .. name .. ' has no "' .. tostring(key) .. '". This publisher takes '
            .. known_keys(), 0)
    end
  end
end

local function required_string(name, config, key)
  local value = config[key]
  if type(value) ~= "string" or value == "" then
    error('publish.' .. name .. ' needs a "' .. key .. '"', 0)
  end
  return value
end

local function optional_publish_string(name, config, key, fallback)
  local value = config[key]
  if value == nil then return fallback end
  if type(value) ~= "string" then
    error('publish.' .. name .. '.' .. key .. ' must be a string', 0)
  end
  return value
end

local function refuse_a_repo_that_is_not_owner_name(name, repo)
  if repo:match("^[^/]+/[^/]+$") == nil then
    error('publish.' .. name .. '.repo must be "owner/name", not "' .. repo .. '". It names a'
          .. ' GitHub repository, which a daukle project id only resembles', 0)
  end
end

local function raise(problem)
  if problem ~= nil then error(problem, 0) end
end

local function read_files(context, key)
  local found, problem = files.read{
    publisher = "publish." .. context.publish.name, key = key, declared = context.publish.config[key],
    version = context.version, host = context.host, directory = "build/daukle/" .. context.toolchain.name,
  }
  raise(problem)
  return found
end

local function files_of(context)
  local each = read_files(context, "files")
  local once = context.publish.config.once ~= nil and read_files(context, "once") or {}
  raise(files.repeated_name("publish." .. context.publish.name, { each, once }))
  return each, once
end

local function step_of_the_run()
  local step = daukle.env("DAUKLE_RELEASE_STEP")
  if step == "" then step = nil end
  raise(release.unknown_step(step))
  return step
end

local function token_of(name, config)
  local variable = optional_publish_string(name, config, "tokenEnv", "GITHUB_TOKEN")
  local token = daukle.env(variable)
  if token == nil or token == "" then
    error('publish.' .. name .. ' reads its token from ' .. variable .. ', which is empty or'
          .. ' unset. The manifest names the VARIABLE and never a token, so set it in the'
          .. ' environment, or point "tokenEnv" at one that is set', 0)
  end
  return token
end

local function provision_gh(context)
  local pick = gh.for_host{ os = context.host.os, arch = context.host.arch }
  local root = daukle.provision{ url = pick.url, sha256 = pick.sha256,
                                 as = "gh " .. pick.version }
  return root:tool(pick.executable)
end

local function pause_on(host)
  local options = { capture = true, check = false }
  if host.os == "windows" then
    daukle.exec(daukle.tool("ping"), { "-n", "3", "127.0.0.1" }, options)
  else
    daukle.exec(daukle.tool("sleep"), { "2" }, options)
  end
end

local function gh_for(context, token)
  local tool = provision_gh(context)
  return {
    run = function(argv)
      return daukle.exec(tool, argv, { check = false, capture = true, env = { GH_TOKEN = token } })
    end,
    parse = daukle.json_parse,
    pause = function() pause_on(context.host) end,
  }
end

local function digest_each(list)
  for _, file in ipairs(list) do file.digest = daukle.digest(file.in_project) end
end

daukle.publisher{
  name = "github-release",
  publish = function(context)
    local name = context.publish.name
    local config = context.publish.config
    refuse_an_unknown_key(name, config)

    local repo = required_string(name, config, "repo")
    refuse_a_repo_that_is_not_owner_name(name, repo)

    local tag = substitute_version(optional_publish_string(name, config, "tag", "{version}"),
                                   context.version)
    -- gh opens an editor when a release is created with no body, which in CI is
    -- a job that hangs rather than one that fails, so there is always a note.
    local notes = optional_publish_string(name, config, "notes",
                                          context.project .. " " .. context.version)
    local each, once = files_of(context)
    local step = step_of_the_run()
    local token = token_of(name, config)

    if step == nil or step == "upload" then digest_each(each) end
    if step == nil or step == "close" then digest_each(once) end
    raise(release.publish{ gh = gh_for(context, token), repo = repo, tag = tag, notes = notes, step = step,
                           host = context.host.os .. " " .. context.host.arch, files = each, once = once })
  end,
}
