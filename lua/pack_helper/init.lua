local async = require 'pack_helper.async'
local checker = require 'pack_helper.checker'
local config = require 'pack_helper.config'
local manifest_mod = require 'pack_helper.manifest'
local scanner = require 'pack_helper.scanner'
local spec_mod = require 'pack_helper.spec'
local ui = require 'pack_helper.ui'
local writer = require 'pack_helper.writer'

local M = {}

local startup_hook_registered = false
local pack_changed_hook_registered = false

local function reconcile_check(check, rev)
  if not check then
    return nil
  end
  if type(rev) == 'string' and rev ~= '' then
    if check.status == 'up_to_date' then
      if check.sha_head and rev ~= check.sha_head then
        return nil
      end
    elseif check.status == 'outdated' then
      if check.sha_target and rev == check.sha_target then
        return {
          name = check.name,
          status = 'up_to_date',
          sha_head = rev,
          sha_target = check.sha_target,
          version_str = check.version_str,
          behind = 0,
          ahead = 0,
          commits = {},
          newer_tags = {},
          checked_at = check.checked_at,
        }
      elseif check.sha_head and rev ~= check.sha_head then
        return nil
      end
    end
  end
  return check
end

local function format_version_label(version, fallback_text)
  if type(version) == 'string' and version ~= '' then
    return version
  elseif type(version) == 'table' then
    return tostring(version)
  elseif type(fallback_text) == 'string' and fallback_text ~= '' then
    return fallback_text
  end
  return nil
end

local function show_require_warnings(warnings, verb)
  if not warnings or #warnings == 0 then
    return
  end
  local locs = {}
  for _, w in ipairs(warnings) do
    locs[#locs + 1] = ('L%d (`%s`)'):format(w.line, w.module)
  end
  vim.notify(
    ('pack-helper: %s in shared file, but found require() at %s — update or remove it if unused'):format(
      verb,
      table.concat(locs, ', ')
    ),
    vim.log.levels.WARN
  )
end

--- @async
local function pick_plugin_async(prompt, filter_fn)
  local list = M.get_plugins()
  if filter_fn then
    list = vim.tbl_filter(filter_fn, list)
  end
  if #list == 0 then
    vim.notify('pack-helper: no matching plugins found', vim.log.levels.INFO)
    return nil
  end
  local choice = ui.select_async(list, {
    title = prompt,
    format_item = function(p)
      local tag = p.disabled and 'disabled' or (p.orphaned and 'orphaned' or (p.outdated and 'outdated' or 'active'))
      return ('%s [%s]'):format(p.name, tag)
    end,
  })
  return choice
end

local function find_plugin_by_name(name)
  for _, p in ipairs(M.get_plugins()) do
    if p.name == name then
      return p
    end
  end
  return nil
end

local function active_dependent_names(p)
  local names = {}
  for _, req in ipairs(p.required_by or {}) do
    if req.active and not req.disabled then
      names[#names + 1] = req.name
    end
  end
  return names
end

--- @async
local function resolve_and_install_deps(root_name, cfg, mode)
  if mode == 'ignore' then
    return 0
  end

  local visited = { [root_name] = true }
  local queue = { root_name }
  local confirmed = (mode == 'auto')
  local installed_names = {}
  local enabled_names = {}

  while #queue > 0 do
    local cur_name = table.remove(queue, 1)
    local cur = find_plugin_by_name(cur_name)
    local missing = cur and cur.missing_deps or {}

    local pending = {}
    for _, dep in ipairs(missing) do
      local key = spec_mod.normalize_url(dep.src)
      if key == '' then
        key = dep.name
      end
      if not visited[key] and not visited[dep.name] then
        pending[#pending + 1] = dep
      end
    end

    if #pending > 0 then
      if not confirmed then
        local dep_labels = {}
        for _, dep in ipairs(pending) do
          local suffix = dep.status == 'disabled' and ' (disabled)' or ''
          dep_labels[#dep_labels + 1] = dep.name .. suffix
        end
        local install_label = ('Install/enable %d dependency(ies): %s'):format(
          #pending,
          table.concat(dep_labels, ', ')
        )
        local choice = ui.select_async({ install_label, 'Skip' }, {
          title = ('%s has missing dependencies'):format(cur_name),
        })
        if choice ~= install_label then
          return 0
        end
        confirmed = true
      end

      for _, dep in ipairs(pending) do
        local key = spec_mod.normalize_url(dep.src)
        if key ~= '' then
          visited[key] = true
        end
        visited[dep.name] = true

        if dep.status == 'disabled' and dep.plugin and dep.plugin.config then
          local res, err = writer.enable(dep.plugin.config)
          if res then
            if res.renamed and not dep.plugin.active then
              pcall(dofile, res.file)
            end
            if not dep.plugin.installed and cfg.install_on_add then
              pcall(vim.pack.add, { spec_mod.to_vim_pack_spec(dep.spec) }, { confirm = false })
            end
            enabled_names[#enabled_names + 1] = dep.name
            queue[#queue + 1] = dep.name
          else
            vim.notify(('pack-helper: failed to enable dependency %s: %s'):format(dep.name, tostring(err)), vim.log.levels.ERROR)
          end
        else
          local ok_dep = true
          if cfg.install_on_add then
            vim.notify(('pack-helper: installing dependency %s...'):format(dep.name), vim.log.levels.INFO)
            local ok_add, add_err = pcall(vim.pack.add, { spec_mod.to_vim_pack_spec(dep.spec) }, { confirm = false })
            if not ok_add then
              ok_dep = false
              vim.notify(
                ('pack-helper: failed to install dependency %s: %s'):format(dep.name, tostring(add_err)),
                vim.log.levels.ERROR
              )
            end
          end

          if ok_dep then
            local res, write_err = writer.add_plugin(dep.spec, cfg)
            if res then
              installed_names[#installed_names + 1] = dep.name
              queue[#queue + 1] = dep.name
            else
              vim.notify(
                ('pack-helper: failed to write config for dependency %s: %s'):format(dep.name, tostring(write_err)),
                vim.log.levels.ERROR
              )
            end
          end
        end
      end
    end
  end

  local total = #installed_names + #enabled_names
  if total > 0 then
    local parts = {}
    if #installed_names > 0 then
      parts[#parts + 1] = 'added ' .. table.concat(installed_names, ', ')
    end
    if #enabled_names > 0 then
      parts[#parts + 1] = 'enabled ' .. table.concat(enabled_names, ', ')
    end
    vim.notify('pack-helper: dependencies ' .. table.concat(parts, '; '), vim.log.levels.INFO)
    ui.refresh()
  end

  return total
end

--- Configure `pack-helper.nvim`.
--- @param opts? table
function M.setup(opts)
  local cfg = config.setup(opts)
  checker.load_cache()

  if cfg.updates.check_on_startup and not startup_hook_registered then
    startup_hook_registered = true
    local function schedule_startup_check()
      async.run('pack_helper.startup_check', function()
        async.sleep(500)
        M.check { startup = true, silent = not cfg.updates.notify }
      end)
    end
    if vim.v.vim_did_enter == 1 then
      schedule_startup_check()
    else
      vim.api.nvim_create_autocmd('VimEnter', {
        once = true,
        callback = schedule_startup_check,
      })
    end
  end

  if not pack_changed_hook_registered then
    pack_changed_hook_registered = true
    vim.api.nvim_create_autocmd('PackChanged', {
      group = vim.api.nvim_create_augroup('PackHelperPackChanged', { clear = true }),
      callback = function(ev)
        if ev.data and ev.data.kind == 'update' and ev.data.spec and ev.data.spec.name then
          local name = ev.data.spec.name
          local ok_get, list = pcall(vim.pack.get, { name }, { info = false })
          if ok_get and type(list) == 'table' and list[1] then
            checker.reconcile_plugin(name, list[1].rev)
          end
        end
      end,
    })
  end

  return cfg
end

--- Combine native `vim.pack.get`, scanned config files, and update check results.
--- @return table[]
function M.get_plugins()
  local cfg = config.get()
  local ok_get, pack_list = pcall(vim.pack.get, nil, { info = false })
  if not ok_get or type(pack_list) ~= 'table' then
    pack_list = {}
  end

  local scanned = scanner.scan(cfg)
  local by_name = {}

  for _, p_data in ipairs(pack_list) do
    local name = p_data.spec.name
    local cfg_entry = scanned.by_name[name] or scanned.by_url[spec_mod.normalize_url(p_data.spec.src)]
    local check = reconcile_check(checker.get_result(name), p_data.rev)
    local disabled = cfg_entry and cfg_entry.disabled or false
    local orphaned = (not p_data.active) and not disabled and (cfg_entry == nil)
    local outdated = check ~= nil and check.status == 'outdated'
    local up_to_date = check ~= nil and check.status == 'up_to_date'

    by_name[name] = {
      name = name,
      src = p_data.spec.src or (cfg_entry and cfg_entry.src),
      path = p_data.path,
      rev = p_data.rev,
      version = p_data.spec.version,
      version_label = format_version_label(p_data.spec.version, cfg_entry and cfg_entry.version_text),
      installed = true,
      active = p_data.active,
      disabled = disabled,
      orphaned = orphaned,
      outdated = outdated,
      up_to_date = up_to_date,
      config = cfg_entry,
      check = check,
    }
  end

  for _, entry in ipairs(scanned.entries) do
    local norm_url = spec_mod.normalize_url(entry.src)
    local existing = entry.name and by_name[entry.name]
    if not existing and norm_url ~= '' then
      for _, p in pairs(by_name) do
        if spec_mod.normalize_url(p.src) == norm_url then
          existing = p
          break
        end
      end
    end

    if existing then
      if not existing.config then
        existing.config = entry
        existing.disabled = entry.disabled or false
        existing.orphaned = false
      end
    elseif entry.name then
      by_name[entry.name] = {
        name = entry.name,
        src = entry.src,
        path = nil,
        rev = nil,
        version = nil,
        version_label = format_version_label(nil, entry.version_text),
        installed = false,
        active = false,
        disabled = entry.disabled or false,
        orphaned = false,
        outdated = false,
        up_to_date = false,
        config = entry,
        check = checker.get_result(entry.name),
      }
    end
  end

  local result = vim.tbl_values(by_name)
  table.sort(result, function(a, b)
    return a.name:lower() < b.name:lower()
  end)
  manifest_mod.attach(result, cfg.default_host)
  return result
end

function M.open()
  ui.open()
end

function M.close()
  ui.close()
end

function M.toggle()
  if ui.is_open() then
    ui.close()
  else
    ui.open()
  end
end

--- Add a plugin by repository address or `owner/repo[@version]` shorthand.
--- @param input? string
function M.add(input)
  async.run('pack_helper.add', function()
    local cfg = config.get()
    local raw = input
    if not raw or vim.trim(raw) == '' then
      raw = ui.input_async { title = 'Add plugin (owner/repo[@version] or URL)' }
      if not raw or vim.trim(raw) == '' then
        return
      end
    end

    local parsed, parse_err = spec_mod.parse(raw, cfg.default_host)
    if not parsed then
      vim.notify('pack-helper: ' .. tostring(parse_err), vim.log.levels.ERROR)
      return
    end

    local norm_new = spec_mod.normalize_url(parsed.src)
    local match = find_plugin_by_name(parsed.name)
    if not match and norm_new ~= '' then
      for _, p in ipairs(M.get_plugins()) do
        if spec_mod.normalize_url(p.src) == norm_new then
          match = p
          break
        end
      end
    end

    if match then
      if match.disabled then
        local choice = ui.select_async({ 'Re-enable ' .. match.name, 'Cancel' }, {
          title = ('%s already exists in config (disabled)'):format(match.name),
        })
        if choice and vim.startswith(choice, 'Re-enable') then
          M.enable(match.name)
        end
        return
      end
      local loc = match.config
          and (' (' .. vim.fn.fnamemodify(match.config.file, ':~') .. ':' .. match.config.line .. ')')
        or ''
      vim.notify(('pack-helper: %s is already installed%s'):format(match.name, loc), vim.log.levels.WARN)
      return
    end

    if cfg.install_on_add then
      vim.notify(('pack-helper: installing %s...'):format(parsed.name), vim.log.levels.INFO)
      local ok_add, add_err = pcall(vim.pack.add, { spec_mod.to_vim_pack_spec(parsed) }, { confirm = false })
      if not ok_add then
        vim.notify('pack-helper: install failed: ' .. tostring(add_err), vim.log.levels.ERROR)
        return
      end
    end

    local res, write_err = writer.add_plugin(parsed, cfg)
    if not res then
      vim.notify('pack-helper: failed to write config: ' .. tostring(write_err), vim.log.levels.ERROR)
      return
    end

    ui.refresh()
    vim.notify(
      ('pack-helper: added %s -> %s:%d'):format(parsed.name, vim.fn.fnamemodify(res.file, ':~'), res.line or 1),
      vim.log.levels.INFO
    )

    if cfg.install_dependencies ~= 'ignore' then
      resolve_and_install_deps(parsed.name, cfg, cfg.install_dependencies)
    end

    if cfg.open_config_on_add then
      ui.close()
      vim.cmd.edit(vim.fn.fnameescape(res.file))
      pcall(vim.api.nvim_win_set_cursor, 0, { res.line or 1, 0 })
    end
  end)
end

--- Install or re-enable missing `pkg.json` dependencies for a plugin.
--- @param name? string
function M.install_dependencies(name)
  async.run('pack_helper.install_dependencies', function()
    local cfg = config.get()
    local p
    if name then
      p = find_plugin_by_name(name)
      if not p then
        vim.notify('pack-helper: unknown plugin: ' .. name, vim.log.levels.ERROR)
        return
      end
    else
      p = pick_plugin_async('Install dependencies for:', function(item)
        return item.missing_deps and #item.missing_deps > 0
      end)
      if not p then
        return
      end
    end

    if not p.missing_deps or #p.missing_deps == 0 then
      vim.notify(('pack-helper: %s has no missing dependencies'):format(p.name), vim.log.levels.INFO)
      return
    end

    resolve_and_install_deps(p.name, cfg, 'ask')
  end)
end

--- Run async non-destructive update check.
--- Returns a task handle (`vim.async.Task` on Neovim 0.13+) that resolves to the results table.
--- @param opts? table
--- @return table task
function M.check(opts)
  return checker.check(opts)
end

--- Update plugins via native `vim.pack.update()`.
--- @param names? string[]
--- @param opts? table `{ check_up_to_date?: boolean, force?: boolean, offline?: boolean, target?: string }`
function M.update(names, opts)
  opts = opts or {}
  local cfg = config.get()

  local pack_opts = {}
  for k, v in pairs(opts) do
    if k ~= 'check_up_to_date' then
      pack_opts[k] = v
    end
  end
  if pack_opts.force == nil and not cfg.updates.confirm then
    pack_opts.force = true
  end
  local immediate = pack_opts.force == true
  if vim.tbl_isempty(pack_opts) then
    pack_opts = nil
  end

  local bypass = opts.check_up_to_date == false or opts.target == 'lockfile'
  local hint = ui.is_open() and ' (press c to re-check)'
    or ' (run :PackHelper check! to re-check or :PackHelper update! to force)'

  local target_names
  if bypass then
    target_names = (names and #names > 0) and names or nil
  else
    local plugins = M.get_plugins()
    local by_name = {}
    for _, p in ipairs(plugins) do
      by_name[p.name] = p
    end

    if not names or #names == 0 then
      local installed = {}
      local outdated = {}
      local updatable = {}
      for _, p in ipairs(plugins) do
        if p.installed then
          installed[#installed + 1] = p.name
          if p.outdated then
            outdated[#outdated + 1] = p.name
          end
          if not p.up_to_date then
            updatable[#updatable + 1] = p.name
          end
        end
      end

      if #installed == 0 then
        vim.notify('pack-helper: no installed plugins to update', vim.log.levels.INFO)
        return
      end

      if #outdated > 0 then
        target_names = outdated
      elseif #updatable > 0 then
        target_names = updatable
      else
        vim.notify('pack-helper: all plugins are already up to date' .. hint, vim.log.levels.INFO)
        return
      end
    else
      target_names = {}
      local skipped = {}
      for _, n in ipairs(names) do
        local p = by_name[n]
        if p and p.installed and p.up_to_date then
          skipped[#skipped + 1] = n
        else
          target_names[#target_names + 1] = n
        end
      end

      if #target_names == 0 then
        if #skipped == 1 then
          vim.notify(('pack-helper: %s is already up to date%s'):format(skipped[1], hint), vim.log.levels.INFO)
        else
          vim.notify(
            ('pack-helper: %s are already up to date%s'):format(table.concat(skipped, ', '), hint),
            vim.log.levels.INFO
          )
        end
        return
      end

      if #skipped > 0 then
        vim.notify(
          ('pack-helper: skipping up-to-date plugin(s): %s'):format(table.concat(skipped, ', ')),
          vim.log.levels.INFO
        )
      end
    end
  end

  local before_rev = {}
  if immediate then
    local ok_before, before_list = pcall(vim.pack.get, target_names, { info = false })
    if ok_before and type(before_list) == 'table' then
      for _, p_data in ipairs(before_list) do
        before_rev[p_data.spec.name] = p_data.rev
      end
    end
  else
    ui.close()
  end

  local ok, err = pcall(vim.pack.update, target_names, pack_opts)
  if not ok then
    vim.notify('pack-helper: update failed: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end

  if immediate then
    local updated = {}
    local ok_after, after_list = pcall(vim.pack.get, target_names, { info = false })
    if ok_after and type(after_list) == 'table' then
      for _, p_data in ipairs(after_list) do
        local name = p_data.spec.name
        if p_data.rev and p_data.rev ~= before_rev[name] then
          updated[#updated + 1] = name
          if opts.target == 'lockfile' then
            checker.reconcile_plugin(name, p_data.rev)
          else
            checker.mark_up_to_date(name, p_data.rev)
          end
        end
      end
    end
    ui.refresh()
    if #updated > 0 then
      vim.notify(
        ('pack-helper: updated %s (run :restart to load changes)'):format(table.concat(updated, ', ')),
        vim.log.levels.INFO
      )
    else
      vim.notify('pack-helper: no plugin revisions changed', vim.log.levels.INFO)
    end
  end
end

--- Disable a plugin's config entry.
--- @param name? string
function M.disable(name)
  async.run('pack_helper.disable', function()
    local cfg = config.get()
    local p
    if name then
      p = find_plugin_by_name(name)
      if not p then
        vim.notify('pack-helper: unknown plugin: ' .. name, vim.log.levels.ERROR)
        return
      end
    else
      p = pick_plugin_async('Disable plugin:', function(item)
        return item.config ~= nil and not item.disabled
      end)
      if not p then
        return
      end
    end

    if not p.config then
      vim.notify(('pack-helper: %s has no config entry to disable'):format(p.name), vim.log.levels.WARN)
      return
    end
    if p.disabled then
      vim.notify(('pack-helper: %s is already disabled'):format(p.name), vim.log.levels.INFO)
      return
    end

    local dependents = active_dependent_names(p)
    if #dependents > 0 then
      local confirm_label = 'Disable ' .. p.name .. ' anyway'
      local choice = ui.select_async({ confirm_label, 'Cancel' }, {
        title = ('%s is required by %s'):format(p.name, table.concat(dependents, ', ')),
      })
      if choice ~= confirm_label then
        return
      end
    end

    local res, err = writer.disable(p.config, cfg)
    if not res then
      vim.notify('pack-helper: ' .. tostring(err), vim.log.levels.ERROR)
      return
    end
    show_require_warnings(res.warnings, 'disabled ' .. p.name)
    local msg = p.active and ('Disabled %s (restart Neovim to unload)'):format(p.name) or ('Disabled %s'):format(p.name)
    vim.notify('pack-helper: ' .. msg, vim.log.levels.INFO)
    ui.refresh()
  end)
end

--- Enable a disabled plugin's config entry.
--- @param name? string
function M.enable(name)
  async.run('pack_helper.enable', function()
    local p
    if name then
      p = find_plugin_by_name(name)
      if not p then
        vim.notify('pack-helper: unknown plugin: ' .. name, vim.log.levels.ERROR)
        return
      end
    else
      p = pick_plugin_async('Enable plugin:', function(item)
        return item.disabled
      end)
      if not p then
        return
      end
    end

    if not p.config then
      vim.notify(('pack-helper: %s has no config entry'):format(p.name), vim.log.levels.WARN)
      return
    end
    if not p.disabled then
      vim.notify(('pack-helper: %s is already enabled'):format(p.name), vim.log.levels.INFO)
      return
    end
    local res, err = writer.enable(p.config)
    if not res then
      vim.notify('pack-helper: ' .. tostring(err), vim.log.levels.ERROR)
      return
    end

    if res.renamed and not p.active then
      pcall(dofile, res.file)
    end
    vim.notify(('pack-helper: enabled %s (run :restart if not yet active)'):format(p.name), vim.log.levels.INFO)
    ui.refresh()
  end)
end

--- Toggle disabled state for a plugin.
--- @param name? string
function M.toggle_disabled(name)
  async.run('pack_helper.toggle_disabled', function()
    local p
    if name then
      p = find_plugin_by_name(name)
      if not p then
        vim.notify('pack-helper: unknown plugin: ' .. name, vim.log.levels.ERROR)
        return
      end
    else
      p = pick_plugin_async('Toggle plugin:', function(item)
        return item.config ~= nil
      end)
      if not p then
        return
      end
    end

    if p.disabled then
      M.enable(p.name)
    else
      M.disable(p.name)
    end
  end)
end

--- Delete a plugin from disk and handle its config per `delete_action`.
--- @param name? string
function M.delete(name)
  async.run('pack_helper.delete', function()
    local cfg = config.get()
    local p
    if name then
      p = find_plugin_by_name(name)
      if not p then
        vim.notify('pack-helper: unknown plugin: ' .. name, vim.log.levels.ERROR)
        return
      end
    else
      p = pick_plugin_async('Delete plugin:', nil)
      if not p then
        return
      end
    end

    local dependents = active_dependent_names(p)
    if #dependents > 0 then
      local confirm_label = 'Continue deleting ' .. p.name
      local choice = ui.select_async({ confirm_label, 'Cancel' }, {
        title = ('%s is required by %s'):format(p.name, table.concat(dependents, ', ')),
      })
      if choice ~= confirm_label then
        return
      end
    end

    local mode = cfg.delete_action
    if mode ~= 'delete' and mode ~= 'disable' then
      local choices
      if p.config then
        choices = {
          'Delete plugin and config',
          'Delete plugin and disable config',
          'Delete plugin from disk only',
          'Cancel',
        }
      else
        choices = {
          'Delete plugin from disk',
          'Cancel',
        }
      end

      local choice = ui.select_async(choices, { title = ('Delete %s'):format(p.name) })
      if not choice or choice == 'Cancel' then
        return
      end
      if choice == 'Delete plugin and config' then
        mode = 'delete'
      elseif choice == 'Delete plugin and disable config' then
        mode = 'disable'
      else
        mode = 'disk_only'
      end
    end

    if p.installed then
      local ok_del, del_err = pcall(vim.pack.del, { p.name }, { force = true })
      if not ok_del then
        vim.notify('pack-helper: failed to delete from disk: ' .. tostring(del_err), vim.log.levels.ERROR)
        return
      end
    end

    if p.config and mode == 'delete' then
      local res, err = writer.remove_config(p.config, cfg)
      if not res then
        vim.notify('pack-helper: ' .. tostring(err), vim.log.levels.ERROR)
        return
      end
      show_require_warnings(res.warnings, 'removed ' .. p.name)
    elseif p.config and mode == 'disable' then
      local res, err = writer.disable(p.config, cfg)
      if not res then
        vim.notify('pack-helper: ' .. tostring(err), vim.log.levels.ERROR)
        return
      end
      show_require_warnings(res.warnings, 'disabled ' .. p.name)
    end

    checker.clear_plugin(p.name)
    local suffix = p.active and ' (restart Neovim to finish unloading)' or ''
    vim.notify(('pack-helper: deleted %s%s'):format(p.name, suffix), vim.log.levels.INFO)
    ui.refresh()
  end)
end

--- Remove orphaned plugins (installed on disk, inactive, not in config, not disabled).
function M.clean()
  async.run('pack_helper.clean', function()
    local orphaned = {}
    for _, p in ipairs(M.get_plugins()) do
      if p.orphaned then
        orphaned[#orphaned + 1] = p.name
      end
    end

    if #orphaned == 0 then
      vim.notify('pack-helper: no orphaned plugins to clean', vim.log.levels.INFO)
      return
    end

    local label = ('Delete %d orphaned plugin(s): %s'):format(#orphaned, table.concat(orphaned, ', '))
    local choice = ui.select_async({ label, 'Cancel' }, { title = 'Clean orphaned plugins' })
    if choice ~= label then
      return
    end
    local ok, err = pcall(vim.pack.del, orphaned)
    if not ok then
      vim.notify('pack-helper: clean failed: ' .. tostring(err), vim.log.levels.ERROR)
      return
    end
    for _, name in ipairs(orphaned) do
      checker.clear_plugin(name)
    end
    vim.notify(('pack-helper: cleaned %d orphaned plugin(s)'):format(#orphaned), vim.log.levels.INFO)
    ui.refresh()
  end)
end

--- Return whether any checked plugin has available updates.
--- @return boolean
function M.has_updates()
  return checker.outdated_count() > 0
end

--- Return a short statusline badge string (empty when idle with 0 updates).
--- @return string
function M.status()
  local cfg = config.get()
  if checker.is_running() then
    return cfg.ui.icons.checking .. ' pack'
  end
  local count = checker.outdated_count()
  if count > 0 then
    return ('%s %d'):format(cfg.ui.icons.outdated, count)
  end
  return ''
end

return M
