local M = {}

local function is_range_syntax(ver)
  return ver:find '[*%^~><=xX%s]' ~= nil
end

--- Parse a user-provided repo address or `owner/repo[@version]` shorthand.
--- @param input string
--- @param default_host? string
--- @return table|nil, string|nil
function M.parse(input, default_host)
  if type(input) ~= 'string' then
    return nil, 'Repository address must be a string'
  end
  local raw = vim.trim(input)
  if raw == '' then
    return nil, 'Repository address cannot be empty'
  end

  -- Split optional @version only after the final '/' so SSH URLs like git@github.com:u/p keep 'git@'.
  local last_slash = raw:match '^.*()/' or 0
  local tail = raw:sub(last_slash + 1)
  local at_offset = tail:find('@', 1, true)
  local src_part = raw
  local version = nil
  if at_offset then
    local split_idx = last_slash + at_offset
    src_part = vim.trim(raw:sub(1, split_idx - 1))
    version = vim.trim(raw:sub(split_idx + 1))
    if version == '' then
      version = nil
    end
  end

  src_part = src_part:gsub('/+$', '')
  if src_part == '' then
    return nil, 'Repository source cannot be empty'
  end

  local host = default_host or 'https://github.com/'
  if not vim.endswith(host, '/') then
    host = host .. '/'
  end

  local is_explicit_url = src_part:match '^%a[%w+.-]*://'
    or src_part:match '^[^/%s]+@[^:%s]+:'
    or vim.startswith(src_part, '/')
    or vim.startswith(src_part, '~')

  local src = src_part
  if not is_explicit_url then
    if not src_part:match '^[^/]+/[^/]+$' then
      return nil, ("Expected 'owner/repo' or full Git URL, got: %s"):format(src_part)
    end
    src = host .. src_part
  end

  local clean_name_base = src:gsub('%.git$', '')
  local name = clean_name_base:match '[^/]+$'
  if not name or name == '' then
    return nil, ('Could not derive plugin name from: %s'):format(src)
  end

  local is_range = false
  local version_obj = nil
  if version and is_range_syntax(version) then
    local ok, range = pcall(vim.version.range, version)
    if ok and range then
      is_range = true
      version_obj = range
    end
  end

  return {
    src = src,
    name = name,
    version = version,
    is_range = is_range,
    version_obj = version_obj,
  },
    nil
end

--- Normalize a Git repository URL for duplicate comparisons.
--- @param url? string
--- @return string
function M.normalize_url(url)
  if type(url) ~= 'string' or url == '' then
    return ''
  end
  local s = vim.trim(url):gsub('/+$', ''):gsub('%.git$', '')
  local scheme, host, rest = s:match '^(%a[%w+.-]*)://([^/]+)/(.+)$'
  if scheme and host and rest then
    return (host:lower() .. '/' .. rest):lower()
  end
  local ssh_host, ssh_rest = s:match '^[^@]+@([^:]+):(.+)$'
  if ssh_host and ssh_rest then
    return (ssh_host:lower() .. '/' .. ssh_rest):lower()
  end
  return s:lower()
end

--- Derive the target filename in directory config mode.
--- @param spec table
--- @param cfg table
--- @return string
function M.derive_filename(spec, cfg)
  if type(cfg.config.filename) == 'function' then
    local custom = cfg.config.filename(spec)
    if type(custom) == 'string' and custom ~= '' then
      return vim.endswith(custom, '.lua') and custom or (custom .. '.lua')
    end
  end

  local base = spec.name
  local stripped = base:gsub('%.nvim$', ''):gsub('%.lua$', '')
  if stripped == '' then
    stripped = base
  end
  return stripped .. '.lua'
end

--- Format a single plugin spec entry for insertion inside `vim.pack.add { ... }`.
--- @param spec table
--- @return string
function M.format_entry(spec)
  if not spec.version then
    return ("'%s'"):format(spec.src)
  end
  local ver_expr = spec.is_range and ("vim.version.range '%s'"):format(spec.version) or ("'%s'"):format(spec.version)
  return ("{ src = '%s', version = %s }"):format(spec.src, ver_expr)
end

--- Format a complete `vim.pack.add { ... }` block for a plugin.
--- @param spec table
--- @param cfg table
--- @return string
function M.format_block(spec, cfg)
  if type(cfg.config.template) == 'function' then
    local rendered = cfg.config.template(spec)
    if type(rendered) == 'string' and rendered ~= '' then
      return vim.endswith(rendered, '\n') and rendered or (rendered .. '\n')
    end
  end

  if not spec.version then
    return ("vim.pack.add { '%s' }\n"):format(spec.src)
  end
  return ('vim.pack.add {\n  %s,\n}\n'):format(M.format_entry(spec))
end

--- Convert parsed spec into a `vim.pack.add()` spec item.
--- @param spec table
--- @return string|table
function M.to_vim_pack_spec(spec)
  if not spec.version then
    return spec.src
  end
  return {
    src = spec.src,
    name = spec.name,
    version = spec.is_range and spec.version_obj or spec.version,
  }
end

return M
