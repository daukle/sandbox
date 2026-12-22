--- Which files of a draft an earlier run left there, kept in the draft's notes from `open` to `close`.
--- @implNote by asset id, since a host that uploads its file again gives it a new one.

local MARK = "\r?\n<!%-%- daukle: files of an earlier run:([%d ]*) %-%->"

local function without_mark(notes) return (notes:gsub(MARK, "")) end

local function is_marked(release) return release.notes:find(MARK) ~= nil end

local function mark(release)
  local ids = {}
  for index, asset in ipairs(release.assets) do ids[index] = string.format(" %d", asset.id) end
  return without_mark(release.notes) .. "\n<!-- daukle: files of an earlier run:" .. table.concat(ids) .. " -->"
end

local function marked_ids(release)
  local ids = {}
  for id in (release.notes:match(MARK) or ""):gmatch("%d+") do ids[tonumber(id)] = true end
  return ids
end

return { mark = mark, is_marked = is_marked, without_mark = without_mark, marked_ids = marked_ids }
