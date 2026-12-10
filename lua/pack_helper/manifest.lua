local spec_mod = require 'pack_helper.spec'

local M = {}

--- Parse a packspec dependency `version` string.
--- Per packspec (https://packspec.org/):
--- - Quoted string like `"'branch'"` or `'"v1.0.0"'` describes an exact branch/tag/commit.
--- - Unquoted string like `">=1.0.0"` or `"1.*"` describes a `vim.version.range()` constraint.
--- @param raw? string
--- @return string|nil version, boolean is_range, table|nil version_obj
function M.parse_dep_version(raw)
  if type(raw) ~= 'string' then
    return nil, false, nil
  end
  local trimmed = vim.trim(raw)
  if trimmed == '' then
    return nil, false, nil
  end

  local single_quoted = trimmed:match "^'(.*)'$"
  if single_quoted then
    return single_quoted ~= '' and single_quoted or nil, false, nil
  end
  local double_quoted = trimmed:match '^"(.*)"$'
  if double_quoted then
    return double_quoted ~= '' and double_quoted or nil, false, nil
  end

  local ok, range = pcall(vim.version.range, trimmed)
  if ok and range then
    return trimmed, true, range
  end
  return trimmed, false, nil
end

--- Parse a packspec dependency table `{ src = ..., version? = ... }` into a normalized spec.
--- @param dep table
--- @param default_host? string
--- @return table|nil
function M.parse_dependency(dep, default_host)
  if type(dep) ~= 'table' or type(dep.src) ~= 'string' or vim.trim(dep.src) == '' then
    return nil
  end
  local parsed = spec_mod.parse(dep.src, default_host)
  if not parsed then
    return nil
  end
  local ver, is_range, ver_obj = M.parse_dep_version(dep.version)
  parsed.version = ver
  parsed.is_range = is_range
  parsed.version_obj = ver_obj
  parsed.raw_version = dep.version
  return parsed
end

--- Read and parse a plugin's `pkg.json` manifest from its directory on disk.
--- Returns `nil` if no valid `pkg.json` exists.
--- @param path? string
--- @return table|nil
function M.read(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local manifest_path = vim.fs.joinpath(path, 'pkg.json')
  local stat = vim.uv.fs_stat(manifest_path)
  if not stat or stat.type ~= 'file' then
    return nil
  end
  local ok_read, lines = pcall(vim.fn.readfile, manifest_path)
  if not ok_read or type(lines) ~= 'table' or #lines == 0 then
    return nil
  end
  local ok_json, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
  if not ok_json or type(decoded) ~= 'table' then
    return nil
  end
  return decoded
end

--- Check whether `engines.nvim` is satisfied by the running Neovim version.
--- Returns `true, nil` when compatible or unspecified; `false, warning_msg` when incompatible.
--- @param manifest? table
--- @return boolean, string|nil
function M.check_engine(manifest)
  if type(manifest) ~= 'table' or type(manifest.engines) ~= 'table' then
    return true, nil
  end
  local req = manifest.engines.nvim
  if type(req) ~= 'string' or vim.trim(req) == '' then
    return true, nil
  end
  local ok, range = pcall(vim.version.range, req)
  if not ok or not range then
    return true, nil
  end
  local cur = vim.version()
  if range:has(cur) then
    return true, nil
  end
  local cur_str = ('%d.%d.%d'):format(cur.major, cur.minor, cur.patch)
  return false, ('Requires Neovim %s (current: %s)'):format(req, cur_str)
end

--- Attach manifest metadata, resolved dependency statuses, and `required_by`
--- reverse dependencies to a list of plugin records from `M.get_plugins()`.
--- @param plugins table[]
--- @param default_host? string
function M.attach(plugins, default_host)
  local by_name = {}
  local by_url = {}

  for _, p in ipairs(plugins) do
    p.manifest = p.path and M.read(p.path) or nil
    p.dependencies = {}
    p.missing_deps = {}
    p.required_by = {}
    local engine_ok, engine_warn = M.check_engine(p.manifest)
    p.engine_ok = engine_ok
    p.engine_warning = engine_warn

    by_name[p.name] = p
    local norm = spec_mod.normalize_url(p.src)
    if norm ~= '' then
      by_url[norm] = p
    end
  end

  for _, p in ipairs(plugins) do
    local raw_deps = p.manifest and type(p.manifest.dependencies) == 'table' and p.manifest.dependencies or nil
    if raw_deps then
      for _, raw_dep in ipairs(raw_deps) do
        local dep_spec = M.parse_dependency(raw_dep, default_host)
        if dep_spec then
          local norm = spec_mod.normalize_url(dep_spec.src)
          local target = (norm ~= '' and by_url[norm]) or by_name[dep_spec.name]

          local status
          if target and target.installed and not target.disabled then
            status = 'ok'
          elseif target and target.disabled then
            status = 'disabled'
          else
            status = 'missing'
          end

          local dep_info = {
            name = target and target.name or dep_spec.name,
            src = dep_spec.src,
            version = dep_spec.version,
            spec = dep_spec,
            status = status,
            plugin = target,
          }
          p.dependencies[#p.dependencies + 1] = dep_info

          if status ~= 'ok' then
            p.missing_deps[#p.missing_deps + 1] = dep_info
          end

          if target and target ~= p then
            target.required_by[#target.required_by + 1] = {
              name = p.name,
              active = p.active,
              disabled = p.disabled,
            }
          end
        end
      end
    end
  end

  for _, p in ipairs(plugins) do
    if #p.required_by > 1 then
      table.sort(p.required_by, function(a, b)
        return a.name:lower() < b.name:lower()
      end)
    end
  end
end

return M
