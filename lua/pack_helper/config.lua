local M = {}

local defaults = {
  config = {
    mode = 'dir', -- 'dir' | 'file'
    dir = vim.fn.stdpath 'config' .. '/plugin',
    file = vim.fn.stdpath 'config' .. '/lua/plugins.lua',
    order = 'append', -- 'append' | 'prepend' | 'alphabetical'
    single_file_style = 'auto', -- 'auto' | 'table' | 'blocks'
    extra_scan_paths = {},
    filename = nil,
    template = nil,
  },
  default_host = 'https://github.com/',
  install_on_add = true,
  install_dependencies = 'ask', -- 'ask' | 'auto' | 'ignore'
  open_config_on_add = true,
  delete_action = 'ask', -- 'ask' | 'delete' | 'disable'
  updates = {
    confirm = false,
    check_on_startup = false,
    check_interval = 86400,
    notify = true,
    concurrency = 8,
    timeout = 30000,
  },
  ui = {
    border = 'rounded',
    width = 0.82,
    height = 0.80,
    icons = {
      active = '●',
      outdated = '↑',
      disabled = '○',
      orphaned = '?',
      error = '✗',
      checking = '⟳',
    },
  },
}

local current

local function normalize_path(path)
  if type(path) ~= 'string' or path == '' then
    return path
  end
  return vim.fs.normalize(path):gsub('/+$', '')
end

--- Merge user options into defaults and validate configuration values.
--- @param opts? table
--- @return table
function M.setup(opts)
  local cfg = vim.tbl_deep_extend('force', vim.deepcopy(defaults), opts or {})

  vim.validate('config.mode', cfg.config.mode, function(v)
    return v == 'dir' or v == 'file'
  end, false, "'dir' or 'file'")
  vim.validate('config.order', cfg.config.order, function(v)
    return v == 'append' or v == 'prepend' or v == 'alphabetical'
  end, false, "'append', 'prepend', or 'alphabetical'")
  vim.validate('config.single_file_style', cfg.config.single_file_style, function(v)
    return v == 'auto' or v == 'table' or v == 'blocks'
  end, false, "'auto', 'table', or 'blocks'")
  vim.validate('delete_action', cfg.delete_action, function(v)
    return v == 'ask' or v == 'delete' or v == 'disable'
  end, false, "'ask', 'delete', or 'disable'")
  vim.validate('install_dependencies', cfg.install_dependencies, function(v)
    return v == 'ask' or v == 'auto' or v == 'ignore'
  end, false, "'ask', 'auto', or 'ignore'")
  vim.validate('updates.confirm', cfg.updates.confirm, 'boolean')
  vim.validate('updates.timeout', cfg.updates.timeout, function(v)
    return type(v) == 'number' and v >= 0
  end, false, 'non-negative number')

  cfg.config.dir = normalize_path(cfg.config.dir)
  cfg.config.file = normalize_path(cfg.config.file)
  local extra = {}
  for _, p in ipairs(cfg.config.extra_scan_paths or {}) do
    extra[#extra + 1] = normalize_path(p)
  end
  cfg.config.extra_scan_paths = extra

  if not vim.endswith(cfg.default_host, '/') then
    cfg.default_host = cfg.default_host .. '/'
  end

  current = cfg
  return current
end

--- Return active configuration, initializing defaults if setup() was not called yet.
--- @return table
function M.get()
  if not current then
    return M.setup()
  end
  return current
end

return M
