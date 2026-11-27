if vim.g.loaded_pack_helper then
  return
end
vim.g.loaded_pack_helper = true

local subcommands = {
  'ui',
  'add',
  'check',
  'update',
  'delete',
  'disable',
  'enable',
  'toggle',
  'clean',
}

local name_subcommands = {
  update = true,
  delete = true,
  disable = true,
  enable = true,
  toggle = true,
}

vim.api.nvim_create_user_command('PackHelper', function(opts)
  local helper = require 'pack_helper'
  local args = opts.fargs
  local raw_sub = args[1] or 'ui'
  local sub, sub_bang = raw_sub:gsub('!$', '')
  local is_bang = opts.bang or sub_bang > 0
  local rest = vim.list_slice(args, 2)

  if sub == 'ui' then
    helper.open()
  elseif sub == 'add' then
    helper.add(#rest > 0 and table.concat(rest, ' ') or nil)
  elseif sub == 'check' then
    helper.check { force = is_bang }
  elseif sub == 'update' then
    helper.update(#rest > 0 and rest or nil, is_bang and { check_up_to_date = false } or nil)
  elseif sub == 'delete' then
    helper.delete(rest[1])
  elseif sub == 'disable' then
    helper.disable(rest[1])
  elseif sub == 'enable' then
    helper.enable(rest[1])
  elseif sub == 'toggle' then
    helper.toggle_disabled(rest[1])
  elseif sub == 'clean' then
    helper.clean()
  else
    vim.notify('pack-helper: unknown subcommand: ' .. sub, vim.log.levels.ERROR)
  end
end, {
  nargs = '*',
  bang = true,
  desc = 'Manage native vim.pack plugins',
  complete = function(arg_lead, cmd_line)
    local before = cmd_line:sub(1, #cmd_line - #arg_lead)
    local tokens = vim.split(vim.trim(before), '%s+', { trimempty = true })
    if #tokens <= 1 then
      return vim.tbl_filter(function(cmd)
        return vim.startswith(cmd, arg_lead)
      end, subcommands)
    end

    local sub, sub_bang = (tokens[2] or ''):gsub('!$', '')
    local is_bang = vim.endswith(tokens[1] or '', '!') or sub_bang > 0
    if name_subcommands[sub] and (sub == 'update' or #tokens == 2) then
      local ok, helper = pcall(require, 'pack_helper')
      if not ok then
        return {}
      end
      local names = {}
      for _, p in ipairs(helper.get_plugins()) do
        if
          (sub ~= 'disable' or not p.disabled)
          and (sub ~= 'enable' or p.disabled)
          and (sub ~= 'update' or (p.installed and (is_bang or not p.up_to_date)))
          and vim.startswith(p.name, arg_lead)
        then
          names[#names + 1] = p.name
        end
      end
      return names
    end

    return {}
  end,
})
