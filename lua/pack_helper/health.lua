local async = require 'pack_helper.async'
local config = require 'pack_helper.config'
local scanner = require 'pack_helper.scanner'

local M = {}

function M.check()
  vim.health.start 'pack-helper.nvim'

  if vim.fn.has 'nvim-0.12' == 1 and type(vim.pack) == 'table' then
    vim.health.ok 'Neovim >= 0.12 with native vim.pack detected'
  else
    vim.health.error 'Neovim >= 0.12 with native vim.pack is required'
  end

  if async.is_native() then
    vim.health.ok 'Native vim.async (Neovim 0.13+) active'
  else
    vim.health.info 'Using built-in Neovim 0.12 coroutine fallback (upgrade to Neovim 0.13+ for native vim.async)'
  end

  if vim.fn.executable 'git' == 1 then
    local res = vim.system({ 'git', '--version' }, { text = true }):wait()
    vim.health.ok('git found: ' .. vim.trim(res.stdout or ''))
  else
    vim.health.error 'git executable not found in PATH'
  end

  local ok_ts = pcall(vim.treesitter.get_string_parser, 'vim.pack.add {}', 'lua')
  if ok_ts then
    vim.health.ok 'Lua treesitter parser available'
  else
    vim.health.error 'Lua treesitter parser unavailable'
  end

  local cfg = config.get()
  if cfg.config.mode == 'dir' then
    if vim.fn.isdirectory(cfg.config.dir) == 1 then
      vim.health.ok('Config directory exists: ' .. cfg.config.dir)
    else
      vim.health.warn('Config directory does not exist yet: ' .. cfg.config.dir)
    end
  else
    local parent = vim.fs.dirname(cfg.config.file)
    if vim.fn.filereadable(cfg.config.file) == 1 then
      vim.health.ok('Config file exists: ' .. cfg.config.file)
    elseif vim.fn.isdirectory(parent) == 1 then
      vim.health.info('Config file will be created on first add: ' .. cfg.config.file)
    else
      vim.health.warn('Parent directory for config file missing: ' .. parent)
    end
  end

  local scanned = scanner.scan(cfg)
  local disabled_count = 0
  for _, e in ipairs(scanned.entries) do
    if e.disabled then
      disabled_count = disabled_count + 1
    end
  end
  vim.health.info(
    ('Scanned %d plugin spec(s) across %d file(s) (%d disabled)'):format(
      #scanned.entries,
      #scanned.files,
      disabled_count
    )
  )
end

return M
