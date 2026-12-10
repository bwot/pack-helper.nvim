local async = require 'pack_helper.async'
local checker = require 'pack_helper.checker'
local config = require 'pack_helper.config'

local M = {}

local ns = vim.api.nvim_create_namespace 'pack_helper_ui'
local tabs = { 'all', 'outdated', 'disabled', 'orphaned' }
local tab_labels = {
  all = 'All',
  outdated = 'Outdated',
  disabled = 'Disabled',
  orphaned = 'Orphaned',
}
local spinner_frames = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' }

local ui_state = {
  win = nil,
  buf = nil,
  modal_win = nil,
  modal_relayout = nil,
  resize_au = nil,
  tab = 'all',
  search = '',
  expanded = {},
  show_help = false,
  line_to_plugin = {},
  spinner_idx = 1,
  spinner_task = nil,
}

local function setup_highlights()
  local dimmed = vim.fn.hlexists 'Dimmed' == 1 and 'Dimmed' or 'Comment'
  local links = {
    PackHelperTitle = 'Title',
    PackHelperBorder = 'FloatBorder',
    PackHelperActive = 'DiagnosticOk',
    PackHelperOutdated = 'DiagnosticWarn',
    PackHelperDisabled = dimmed,
    PackHelperOrphaned = 'DiagnosticInfo',
    PackHelperError = 'DiagnosticError',
    PackHelperMuted = dimmed,
    PackHelperTabActive = 'Visual',
    PackHelperKey = 'Special',
  }
  for group, target in pairs(links) do
    vim.api.nvim_set_hl(0, group, { link = target, default = true })
  end
end

local function stop_spinner()
  local task = ui_state.spinner_task
  if task then
    ui_state.spinner_task = nil
    pcall(task.close, task)
  end
end

local function start_spinner()
  if ui_state.spinner_task then
    return
  end
  local task
  task = async.run('pack_helper.spinner', function()
    while true do
      async.sleep(120)
      if not M.is_open() or not checker.is_running() then
        if ui_state.spinner_task == task then
          ui_state.spinner_task = nil
        end
        if M.is_open() then
          M.refresh()
        end
        return
      end
      ui_state.spinner_idx = (ui_state.spinner_idx % #spinner_frames) + 1
      M.refresh()
    end
  end)
  ui_state.spinner_task = task
end

local function short_path(path)
  if not path then
    return '-'
  end
  local cfg_dir = vim.fs.normalize(vim.fn.stdpath 'config')
  local norm = vim.fs.normalize(path)
  if vim.startswith(norm, cfg_dir .. '/') then
    return norm:sub(#cfg_dir + 2)
  end
  return vim.fn.fnamemodify(norm, ':~')
end

local function matches_tab(p, tab)
  if tab == 'all' then
    return true
  elseif tab == 'outdated' then
    return p.outdated
  elseif tab == 'disabled' then
    return p.disabled
  elseif tab == 'orphaned' then
    return p.orphaned
  end
  return true
end

local function matches_search(p, query)
  if query == '' then
    return true
  end
  local q = query:lower()
  if p.name:lower():find(q, 1, true) then
    return true
  end
  if p.src and p.src:lower():find(q, 1, true) then
    return true
  end
  if p.config and p.config.file and p.config.file:lower():find(q, 1, true) then
    return true
  end
  return false
end

local function status_badge(p, icons)
  if p.check and p.check.status == 'error' then
    return icons.error, 'error', 'PackHelperError'
  elseif p.outdated then
    local behind = p.check and p.check.behind or 0
    local badge = behind > 0 and ('outdated +' .. behind) or 'outdated'
    return icons.outdated, badge, 'PackHelperOutdated'
  elseif p.disabled then
    local badge = p.active and 'disabled (restart)' or 'disabled'
    return icons.disabled, badge, 'PackHelperDisabled'
  elseif p.orphaned then
    return icons.orphaned, 'orphaned', 'PackHelperOrphaned'
  elseif not p.installed then
    return icons.disabled, 'not installed', 'PackHelperMuted'
  elseif p.missing_deps and #p.missing_deps > 0 then
    local n = #p.missing_deps
    return icons.outdated, ('missing %d dep%s'):format(n, n == 1 and '' or 's'), 'PackHelperOutdated'
  elseif p.up_to_date and p.check and p.check.newer_tags and #p.check.newer_tags > 0 then
    return icons.active, 'up to date (' .. p.check.newer_tags[1] .. ' avail)', 'PackHelperActive'
  elseif p.up_to_date then
    return icons.active, 'up to date', 'PackHelperActive'
  end
  return icons.active, 'active', 'PackHelperActive'
end

local function current_plugin()
  if not M.is_open() then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(ui_state.win)[1]
  return ui_state.line_to_plugin[row]
end

local function add_hl(hls, line_idx, col_start, col_end, group)
  hls[#hls + 1] = { line = line_idx, col_start = col_start, col_end = col_end, group = group }
end

local function truncate_width(str, max_w)
  str = str or ''
  max_w = math.max(0, max_w)
  if max_w == 0 then
    return ''
  end
  if vim.fn.strdisplaywidth(str) <= max_w then
    return str
  end
  if max_w == 1 then
    return '…'
  end
  local lo, hi = 0, vim.fn.strchars(str)
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    local sub = vim.fn.strcharpart(str, 0, mid)
    if vim.fn.strdisplaywidth(sub) <= max_w - 1 then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return vim.fn.strcharpart(str, 0, lo) .. '…'
end

local function pad_right(str, target_w)
  local s = truncate_width(str, target_w)
  local pad = math.max(0, target_w - vim.fn.strdisplaywidth(s))
  return s .. string.rep(' ', pad)
end

local function wrap_text(prefix, text, max_w, cont_indent)
  max_w = math.max(8, max_w)
  cont_indent = cont_indent or ''
  if vim.fn.strdisplaywidth(cont_indent) > math.floor(max_w * 0.45) then
    cont_indent = '  '
  end
  text = tostring(text or '')
  if text == '' then
    return { truncate_width(prefix, max_w) }
  end

  local lines = {}
  local cur = prefix
  if vim.fn.strdisplaywidth(cur) >= max_w then
    lines[#lines + 1] = truncate_width(cur, max_w)
    cur = cont_indent
  end
  local cur_w = vim.fn.strdisplaywidth(cur)
  local cont_w = vim.fn.strdisplaywidth(cont_indent)

  for word in text:gmatch '%S+' do
    local need_space = cur ~= prefix and cur ~= cont_indent
    local word_w = vim.fn.strdisplaywidth(word)
    local add_w = (need_space and 1 or 0) + word_w

    if cur_w + add_w <= max_w then
      cur = cur .. (need_space and ' ' or '') .. word
      cur_w = cur_w + add_w
    else
      if need_space then
        lines[#lines + 1] = cur
        cur = cont_indent
        cur_w = cont_w
      end
      if cur_w + word_w <= max_w then
        cur = cur .. word
        cur_w = cur_w + word_w
      else
        local pos = 0
        local total = vim.fn.strchars(word)
        while pos < total do
          local avail = math.max(1, max_w - cur_w)
          local lo, hi = 1, total - pos
          while lo < hi do
            local mid = math.floor((lo + hi + 1) / 2)
            if vim.fn.strdisplaywidth(vim.fn.strcharpart(word, pos, mid)) <= avail then
              lo = mid
            else
              hi = mid - 1
            end
          end
          local chunk = vim.fn.strcharpart(word, pos, lo)
          cur = cur .. chunk
          cur_w = cur_w + vim.fn.strdisplaywidth(chunk)
          pos = pos + lo
          if pos < total then
            lines[#lines + 1] = cur
            cur = cont_indent
            cur_w = cont_w
          end
        end
      end
    end
  end

  if #lines == 0 or cur ~= cont_indent then
    lines[#lines + 1] = cur
  end
  return lines
end

local function wrap_chips(chips, indent, sep, max_w)
  max_w = math.max(12, max_w)
  local indent_w = vim.fn.strdisplaywidth(indent)
  local sep_w = vim.fn.strdisplaywidth(sep)
  local rows = {}
  local cur = { { text = indent } }
  local cur_w = indent_w

  for _, chip in ipairs(chips) do
    local chip_w = vim.fn.strdisplaywidth(chip.text)
    if #cur > 1 and cur_w + sep_w + chip_w <= max_w then
      cur[#cur + 1] = { text = sep }
      cur[#cur + 1] = { text = chip.text, hl = chip.hl }
      cur_w = cur_w + sep_w + chip_w
    elseif #cur > 1 then
      rows[#rows + 1] = cur
      local clipped = truncate_width(chip.text, max_w - indent_w)
      cur = { { text = indent }, { text = clipped, hl = chip.hl } }
      cur_w = indent_w + vim.fn.strdisplaywidth(clipped)
    else
      local clipped = truncate_width(chip.text, max_w - indent_w)
      cur[#cur + 1] = { text = clipped, hl = chip.hl }
      cur_w = indent_w + vim.fn.strdisplaywidth(clipped)
    end
  end

  if #cur > 1 then
    rows[#rows + 1] = cur
  end
  return rows
end

local function push_segments(lines, hls, segments)
  local parts = {}
  local byte_pos = 0
  local line_idx = #lines
  for _, seg in ipairs(segments) do
    if seg.text and seg.text ~= '' then
      parts[#parts + 1] = seg.text
      if seg.hl then
        add_hl(hls, line_idx, byte_pos, byte_pos + #seg.text, seg.hl)
      end
      byte_pos = byte_pos + #seg.text
    end
  end
  lines[#lines + 1] = table.concat(parts)
  return #lines
end

local function render()
  if not M.is_open() then
    return
  end

  local cfg = config.get()
  local icons = cfg.ui.icons
  local helper = require 'pack_helper'
  local all_plugins = helper.get_plugins()

  local counts = { all = #all_plugins, outdated = 0, disabled = 0, orphaned = 0 }
  for _, p in ipairs(all_plugins) do
    if p.outdated then
      counts.outdated = counts.outdated + 1
    end
    if p.disabled then
      counts.disabled = counts.disabled + 1
    end
    if p.orphaned then
      counts.orphaned = counts.orphaned + 1
    end
  end

  local filtered = {}
  for _, p in ipairs(all_plugins) do
    if matches_tab(p, ui_state.tab) and matches_search(p, ui_state.search) then
      filtered[#filtered + 1] = p
    end
  end

  local win_width = vim.api.nvim_win_get_width(ui_state.win)
  local content_w = math.max(16, win_width - 2)
  local lines = {}
  local hls = {}
  local line_to_plugin = {}

  local function push(text)
    lines[#lines + 1] = text
    return #lines
  end

  -- Title line(s)
  local mode_desc = cfg.config.mode == 'dir' and ('dir: ' .. short_path(cfg.config.dir))
    or ('file: ' .. short_path(cfg.config.file) .. ' [' .. cfg.config.order .. ']')
  local check_status = ''
  if checker.is_running() then
    local prog = checker.get_progress()
    local frame = spinner_frames[ui_state.spinner_idx]
    check_status = ('  %s Checking %d/%d'):format(frame, prog.done, prog.total)
  elseif checker.get_last_checked() then
    check_status = '  Checked ' .. os.date('%H:%M', checker.get_last_checked())
  end

  local meta_str = ('(%s)%s'):format(mode_desc, check_status)
  local single_title_w = 2 + #'pack-helper.nvim' + 2 + vim.fn.strdisplaywidth(meta_str)
  if single_title_w <= content_w then
    push_segments(lines, hls, {
      { text = '  ' },
      { text = 'pack-helper.nvim', hl = 'PackHelperTitle' },
      { text = '  ' .. meta_str, hl = 'PackHelperMuted' },
    })
  else
    push_segments(lines, hls, {
      { text = '  ' },
      { text = truncate_width('pack-helper.nvim', content_w - 2), hl = 'PackHelperTitle' },
    })
    for _, mline in ipairs(wrap_text('  ', meta_str, content_w, '  ')) do
      local mln = push(mline)
      add_hl(hls, mln - 1, 0, #mline, 'PackHelperMuted')
    end
  end

  -- Filter tabs bar
  local tab_chips = {}
  for _, t in ipairs(tabs) do
    tab_chips[#tab_chips + 1] = {
      text = ('[%s %d]'):format(tab_labels[t], counts[t] or 0),
      hl = ui_state.tab == t and 'PackHelperTabActive' or 'PackHelperMuted',
    }
  end
  if ui_state.search ~= '' then
    tab_chips[#tab_chips + 1] = {
      text = ('Filter: "%s"'):format(ui_state.search),
      hl = 'PackHelperKey',
    }
  end
  for _, segs in ipairs(wrap_chips(tab_chips, '  ', '  ', content_w)) do
    push_segments(lines, hls, segs)
  end

  local sep = '  ' .. string.rep('─', math.max(8, win_width - 4))
  local sep1 = push(sep)
  add_hl(hls, sep1 - 1, 0, #sep, 'PackHelperBorder')

  -- Plugin rows (responsive columns)
  if #filtered == 0 then
    for _, eline in ipairs(wrap_text('  ', 'No plugins match the current filter.', content_w, '  ')) do
      local eln = push(eline)
      add_hl(hls, eln - 1, 0, #eline, 'PackHelperMuted')
    end
  else
    local avail = math.max(12, content_w - 6)
    for _, p in ipairs(filtered) do
      local icon, badge, badge_hl = status_badge(p, icons)
      local expanded = ui_state.expanded[p.name] == true
      local caret = expanded and '▾ ' or '▸ '
      local ver = p.version_label and ('[' .. p.version_label .. ']') or ''
      local cfg_loc = p.config and (short_path(p.config.file) .. ':' .. p.config.line) or 'no config'

      local segs = {
        { text = '  ' .. caret },
        { text = icon, hl = badge_hl },
        { text = ' ' },
      }

      if win_width >= 94 then
        local badge_w = 18
        local ver_w = 11
        local name_w = math.min(28, math.max(16, math.floor(avail * 0.30)))
        local cfg_w = math.max(10, avail - name_w - badge_w - ver_w - 3)
        if p.disabled then
          local row_tail = ('%s %s %s %s'):format(
            pad_right(p.name, name_w),
            pad_right(badge, badge_w),
            pad_right(ver, ver_w),
            truncate_width(cfg_loc, cfg_w)
          )
          segs[#segs + 1] = { text = row_tail, hl = 'PackHelperDisabled' }
        else
          segs[#segs + 1] = { text = pad_right(p.name, name_w) .. ' ' }
          segs[#segs + 1] = { text = pad_right(badge, badge_w), hl = badge_hl }
          segs[#segs + 1] =
            { text = ' ' .. pad_right(ver, ver_w) .. ' ' .. truncate_width(cfg_loc, cfg_w), hl = 'PackHelperMuted' }
        end
      elseif win_width >= 66 then
        local badge_w = 16
        local name_w = math.min(24, math.max(14, math.floor(avail * 0.36)))
        local cfg_w = math.max(10, avail - name_w - badge_w - 2)
        if p.disabled then
          local row_tail = ('%s %s %s'):format(
            pad_right(p.name, name_w),
            pad_right(badge, badge_w),
            truncate_width(cfg_loc, cfg_w)
          )
          segs[#segs + 1] = { text = row_tail, hl = 'PackHelperDisabled' }
        else
          segs[#segs + 1] = { text = pad_right(p.name, name_w) .. ' ' }
          segs[#segs + 1] = { text = pad_right(badge, badge_w), hl = badge_hl }
          segs[#segs + 1] = { text = ' ' .. truncate_width(cfg_loc, cfg_w), hl = 'PackHelperMuted' }
        end
      else
        local badge_w = math.min(16, math.max(8, math.floor(avail * 0.38)))
        local name_w = math.max(6, avail - badge_w - 1)
        if p.disabled then
          local row_tail = ('%s %s'):format(pad_right(p.name, name_w), truncate_width(badge, badge_w))
          segs[#segs + 1] = { text = row_tail, hl = 'PackHelperDisabled' }
        else
          segs[#segs + 1] = { text = pad_right(p.name, name_w) .. ' ' }
          segs[#segs + 1] = { text = truncate_width(badge, badge_w), hl = badge_hl }
        end
      end

      local ln = push_segments(lines, hls, segs)
      line_to_plugin[ln] = p

      if expanded then
        local field_cont = win_width >= 48 and '                ' or '        '
        local detail_specs = {}
        if p.manifest and type(p.manifest.description) == 'string' and p.manifest.description ~= '' then
          detail_specs[#detail_specs + 1] = {
            prefix = '      Desc:     ',
            text = p.manifest.description,
            cont = field_cont,
            hl = 'PackHelperMuted',
          }
        end
        vim.list_extend(detail_specs, {
          { prefix = '      Source:   ', text = p.src or '-', cont = field_cont, hl = 'PackHelperMuted' },
          {
            prefix = '      Path:     ',
            text = p.path and short_path(p.path) or '-',
            cont = field_cont,
            hl = 'PackHelperMuted',
          },
          {
            prefix = '      Revision: ',
            text = p.rev and p.rev:sub(1, 10) or '-',
            cont = field_cont,
            hl = 'PackHelperMuted',
          },
          {
            prefix = '      Config:   ',
            text = p.config and (short_path(p.config.file) .. ':' .. p.config.line) or 'none (orphaned)',
            cont = field_cont,
            hl = 'PackHelperMuted',
          },
        })
        if p.engine_warning then
          detail_specs[#detail_specs + 1] = {
            prefix = '      Engines:  ',
            text = p.engine_warning,
            cont = field_cont,
            hl = 'PackHelperOutdated',
          }
        end
        if p.dependencies and #p.dependencies > 0 then
          local dep_parts = {}
          for _, dep in ipairs(p.dependencies) do
            local label = dep.name
            if dep.version then
              label = label .. ' (' .. dep.version .. ')'
            end
            if dep.status ~= 'ok' then
              label = label .. ' [' .. dep.status .. ']'
            end
            dep_parts[#dep_parts + 1] = label
          end
          local has_missing = p.missing_deps and #p.missing_deps > 0
          detail_specs[#detail_specs + 1] = {
            prefix = '      Deps:     ',
            text = table.concat(dep_parts, ', ') .. (has_missing and ' (press i to install)' or ''),
            cont = field_cont,
            hl = has_missing and 'PackHelperOutdated' or 'PackHelperMuted',
          }
        end
        if p.required_by and #p.required_by > 0 then
          local req_names = {}
          for _, req in ipairs(p.required_by) do
            req_names[#req_names + 1] = req.disabled and (req.name .. ' [disabled]') or req.name
          end
          detail_specs[#detail_specs + 1] = {
            prefix = '      Req by:   ',
            text = table.concat(req_names, ', '),
            cont = field_cont,
            hl = 'PackHelperMuted',
          }
        end
        if p.check and p.check.err then
          detail_specs[#detail_specs + 1] = {
            prefix = '      Error:    ',
            text = p.check.err,
            cont = field_cont,
            hl = 'PackHelperError',
          }
        end
        if p.check and p.check.newer_tags and #p.check.newer_tags > 0 then
          detail_specs[#detail_specs + 1] = {
            prefix = '      Newer tags (outside range): ',
            text = table.concat(p.check.newer_tags, ', '),
            cont = '        ',
            hl = 'PackHelperMuted',
          }
        end
        if p.check and p.check.commits and #p.check.commits > 0 then
          detail_specs[#detail_specs + 1] = {
            prefix = '      Pending commits:',
            text = '',
            cont = '        ',
            hl = 'PackHelperMuted',
          }
          for _, c in ipairs(p.check.commits) do
            detail_specs[#detail_specs + 1] = {
              prefix = '        • ',
              text = c,
              cont = '          ',
              hl = 'PackHelperMuted',
            }
          end
        end

        for _, spec in ipairs(detail_specs) do
          for _, dline in ipairs(wrap_text(spec.prefix, spec.text, content_w, spec.cont)) do
            local dln = push(dline)
            line_to_plugin[dln] = p
            add_hl(hls, dln - 1, 0, #dline, spec.hl)
          end
        end
      end
    end
  end

  local sep2 = push(sep)
  add_hl(hls, sep2 - 1, 0, #sep, 'PackHelperBorder')

  local footer_chips = {
    { text = '[a] Add', hl = 'PackHelperMuted' },
    { text = '[c] Check', hl = 'PackHelperMuted' },
    { text = '[u] Update', hl = 'PackHelperMuted' },
    { text = '[U] Update All', hl = 'PackHelperMuted' },
    { text = '[x] Disable/Enable', hl = 'PackHelperMuted' },
    { text = '[d] Delete', hl = 'PackHelperMuted' },
    { text = '[C] Clean', hl = 'PackHelperMuted' },
    { text = '[?] Help', hl = 'PackHelperMuted' },
    { text = '[q] Close', hl = 'PackHelperMuted' },
  }
  for _, segs in ipairs(wrap_chips(footer_chips, '  ', '  ', content_w)) do
    push_segments(lines, hls, segs)
  end

  if ui_state.show_help then
    local help_chips = {
      { text = '<Tab>/K expand', hl = 'PackHelperKey' },
      { text = 'e/<CR> open config', hl = 'PackHelperKey' },
      { text = 'gx open repo', hl = 'PackHelperKey' },
      { text = '/ search', hl = 'PackHelperKey' },
      { text = '1-4 or [/] tabs', hl = 'PackHelperKey' },
      { text = 'r refresh', hl = 'PackHelperKey' },
      { text = 'u update', hl = 'PackHelperKey' },
      { text = 'U update all', hl = 'PackHelperKey' },
      { text = 'c check', hl = 'PackHelperKey' },
      { text = 'a add', hl = 'PackHelperKey' },
      { text = 'i install deps', hl = 'PackHelperKey' },
      { text = 'x disable/enable', hl = 'PackHelperKey' },
      { text = 'd delete', hl = 'PackHelperKey' },
      { text = 'C clean orphans', hl = 'PackHelperKey' },
    }
    for _, segs in ipairs(wrap_chips(help_chips, '  ', ' | ', content_w)) do
      push_segments(lines, hls, segs)
    end
  end

  local saved_cursor = vim.api.nvim_win_get_cursor(ui_state.win)
  vim.bo[ui_state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(ui_state.buf, 0, -1, false, lines)
  vim.bo[ui_state.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(ui_state.buf, ns, 0, -1)
  for _, hl in ipairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, ui_state.buf, ns, hl.line, hl.col_start, {
      end_col = hl.col_end,
      hl_group = hl.group,
    })
  end

  ui_state.line_to_plugin = line_to_plugin
  local target_row = math.min(saved_cursor[1], #lines)
  if not line_to_plugin[target_row] then
    for r = 1, #lines do
      if line_to_plugin[r] then
        target_row = r
        break
      end
    end
  end
  pcall(vim.api.nvim_win_set_cursor, ui_state.win, { target_row, 0 })
end

function M.is_open()
  return ui_state.win ~= nil
    and vim.api.nvim_win_is_valid(ui_state.win)
    and ui_state.buf ~= nil
    and vim.api.nvim_buf_is_valid(ui_state.buf)
end

local function clear_resize_au()
  if ui_state.resize_au then
    pcall(vim.api.nvim_del_autocmd, ui_state.resize_au)
    ui_state.resize_au = nil
  end
end

local function reset_view_state()
  ui_state.tab = 'all'
  ui_state.search = ''
  ui_state.expanded = {}
  ui_state.show_help = false
  ui_state.line_to_plugin = {}
  ui_state.spinner_idx = 1
end

function M.close()
  stop_spinner()
  clear_resize_au()
  ui_state.modal_relayout = nil
  if ui_state.modal_win and vim.api.nvim_win_is_valid(ui_state.modal_win) then
    pcall(vim.api.nvim_win_close, ui_state.modal_win, true)
  end
  ui_state.modal_win = nil
  if ui_state.win and vim.api.nvim_win_is_valid(ui_state.win) then
    pcall(vim.api.nvim_win_close, ui_state.win, true)
  end
  ui_state.win = nil
  ui_state.buf = nil
  reset_view_state()
end

function M.refresh()
  if M.is_open() then
    render()
  end
end

local function dashboard_win_config(cfg)
  local base_ratio = cfg.ui.width or 0.82
  local ratio = vim.o.columns < 100 and math.max(base_ratio, 0.94) or base_ratio
  local max_w = math.max(12, vim.o.columns - 2)
  local clamp_w = math.max(12, vim.o.columns - 4)
  local width = math.min(max_w, math.min(clamp_w, math.floor(vim.o.columns * ratio)))
  width = math.max(math.min(24, max_w), width)

  local max_h = math.max(6, vim.o.lines - 2)
  local clamp_h = math.max(6, vim.o.lines - 4)
  local height = math.min(max_h, math.min(clamp_h, math.floor(vim.o.lines * (cfg.ui.height or 0.80))))
  height = math.max(math.min(10, max_h), height)

  local row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  return {
    relative = 'editor',
    width = width,
    height = height,
    row = row,
    col = col,
    style = 'minimal',
    border = cfg.ui.border or 'rounded',
    title = ' pack-helper ',
    title_pos = 'center',
  }
end

local function modal_win_config(desired_w, desired_h, title, footer)
  local cfg = config.get()
  local anchor_win = M.is_open()
  local parent_w = anchor_win and vim.api.nvim_win_get_width(ui_state.win) or vim.o.columns
  local parent_h = anchor_win and vim.api.nvim_win_get_height(ui_state.win) or vim.o.lines
  local max_w = math.max(20, parent_w - 4)
  local w = math.max(math.min(20, max_w), math.min(desired_w, max_w))
  local max_h = math.max(1, parent_h - (anchor_win and 3 or 5))
  local h = math.min(desired_h, max_h)

  local title_str = truncate_width(vim.trim(title), math.max(8, w - 2))
  local footer_str = truncate_width(vim.trim(footer), math.max(8, w - 2))

  local opts = {
    width = w,
    height = h,
    style = 'minimal',
    border = cfg.ui.border or 'rounded',
    title = ' ' .. title_str .. ' ',
    title_pos = 'left',
    footer = ' ' .. footer_str .. ' ',
    footer_pos = 'right',
    zindex = 100,
  }

  if anchor_win then
    opts.relative = 'win'
    opts.win = ui_state.win
    opts.row = math.max(1, math.floor((parent_h - h) / 2))
    opts.col = math.max(1, math.floor((parent_w - w) / 2))
  else
    opts.relative = 'editor'
    opts.row = math.max(0, math.floor((parent_h - h) / 2) - 1)
    opts.col = math.max(0, math.floor((parent_w - w) / 2))
  end

  return opts
end

--- Open a floating single-line input prompt inside the dashboard (or centered in editor).
--- @param opts table `{ title?: string, prompt?: string, default?: string, on_change?: fun(text: string) }`
--- @param on_confirm fun(value: string|nil)
function M.input(opts, on_confirm)
  opts = opts or {}
  setup_highlights()

  local title = (opts.title or opts.prompt or 'Input'):gsub(':%s*$', '')
  local footer = '<CR> Confirm  <Esc> Cancel'
  local win_cfg = modal_win_config(72, 1, title, footer)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'pack-helper-prompt'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { opts.default or '' })

  local win = vim.api.nvim_open_win(buf, true, win_cfg)
  ui_state.modal_win = win
  ui_state.modal_relayout = function()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_config, win, modal_win_config(72, 1, title, footer))
    end
  end
  vim.wo[win].wrap = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = 'no'

  local finished = false
  local function finish(val)
    if finished then
      return
    end
    finished = true
    ui_state.modal_relayout = nil
    if ui_state.modal_win == win then
      ui_state.modal_win = nil
    end
    pcall(vim.cmd, 'stopinsert')
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if M.is_open() and vim.api.nvim_win_is_valid(ui_state.win) then
      pcall(vim.api.nvim_set_current_win, ui_state.win)
    end
    if on_confirm then
      vim.schedule(function()
        on_confirm(val)
      end)
    end
  end

  local function confirm()
    if not vim.api.nvim_buf_is_valid(buf) then
      finish(nil)
      return
    end
    local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ''
    finish(line)
  end

  local map_opts = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set({ 'i', 'n' }, '<CR>', confirm, map_opts)
  vim.keymap.set({ 'i', 'n' }, '<Esc>', function()
    finish(nil)
  end, map_opts)
  vim.keymap.set({ 'i', 'n' }, '<C-c>', function()
    finish(nil)
  end, map_opts)
  vim.keymap.set('n', 'q', function()
    finish(nil)
  end, map_opts)

  if type(opts.on_change) == 'function' then
    vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
      buffer = buf,
      callback = function()
        if not finished and vim.api.nvim_buf_is_valid(buf) then
          local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ''
          opts.on_change(line)
        end
      end,
    })
  end

  vim.api.nvim_create_autocmd({ 'WinClosed', 'BufLeave' }, {
    buffer = buf,
    once = true,
    callback = function()
      finish(nil)
    end,
  })

  vim.cmd 'startinsert!'
  return {
    close = function()
      finish(nil)
    end,
  }
end

--- Async variant of `M.input`, awaitable inside an async task.
--- @async
--- @param opts? table
--- @return string|nil
M.input_async = async.wrap(2, M.input)

--- Open a floating selection menu inside the dashboard (or centered in editor).
--- @param items any[]
--- @param opts table `{ title?: string, prompt?: string, format_item?: fun(item: any): string }`
--- @param on_choice fun(item: any|nil, idx: integer|nil)
function M.select(items, opts, on_choice)
  opts = opts or {}
  if not items or #items == 0 then
    if on_choice then
      on_choice(nil, nil)
    end
    return
  end

  setup_highlights()
  local fmt = opts.format_item or tostring
  local title = (opts.title or opts.prompt or 'Select'):gsub(':%s*$', '')
  local footer = '<CR> Select  1-9 Quick  q/<Esc> Cancel'

  local desired_w = math.max(#title + 4, #footer + 4, 42)
  for idx, item in ipairs(items) do
    local prefix = idx <= 9 and ('  %d. '):format(idx) or '     '
    desired_w = math.max(desired_w, vim.fn.strdisplaywidth(prefix .. tostring(fmt(item)) .. '  '))
  end

  local line_to_idx = {}
  local function build_select_layout()
    local probe_cfg = modal_win_config(desired_w, #items, title, footer)
    local lines = {}
    local map_idx = {}
    local max_line_w = math.max(14, probe_cfg.width - 2)
    for idx, item in ipairs(items) do
      local prefix = idx <= 9 and ('  %d. '):format(idx) or '     '
      for _, wline in ipairs(wrap_text(prefix, tostring(fmt(item)), max_line_w, '     ')) do
        lines[#lines + 1] = wline
        map_idx[#lines] = idx
      end
    end
    local final_cfg = modal_win_config(desired_w, math.max(1, #lines), title, footer)
    return lines, map_idx, final_cfg
  end

  local lines, initial_map, win_cfg = build_select_layout()
  line_to_idx = initial_map

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'pack-helper-select'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  local win = vim.api.nvim_open_win(buf, true, win_cfg)
  ui_state.modal_win = win
  ui_state.modal_relayout = function()
    if not (vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(buf)) then
      return
    end
    local new_lines, new_map, new_cfg = build_select_layout()
    line_to_idx = new_map
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, new_lines)
    vim.bo[buf].modifiable = false
    pcall(vim.api.nvim_win_set_config, win, new_cfg)
  end
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = 'no'

  local finished = false
  local function finish(item, idx)
    if finished then
      return
    end
    finished = true
    ui_state.modal_relayout = nil
    if ui_state.modal_win == win then
      ui_state.modal_win = nil
    end
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if M.is_open() and vim.api.nvim_win_is_valid(ui_state.win) then
      pcall(vim.api.nvim_set_current_win, ui_state.win)
    end
    if on_choice then
      vim.schedule(function()
        on_choice(item, idx)
      end)
    end
  end

  local map_opts = { buffer = buf, nowait = true, silent = true }
  local function choose_cursor()
    if not vim.api.nvim_win_is_valid(win) then
      finish(nil, nil)
      return
    end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local idx = line_to_idx[row]
    if idx then
      finish(items[idx], idx)
    end
  end

  vim.keymap.set('n', '<CR>', choose_cursor, map_opts)
  vim.keymap.set('n', '<Space>', choose_cursor, map_opts)
  vim.keymap.set('n', 'q', function()
    finish(nil, nil)
  end, map_opts)
  vim.keymap.set('n', '<Esc>', function()
    finish(nil, nil)
  end, map_opts)
  vim.keymap.set('n', '<C-c>', function()
    finish(nil, nil)
  end, map_opts)

  for i = 1, math.min(9, #items) do
    vim.keymap.set('n', tostring(i), function()
      finish(items[i], i)
    end, map_opts)
  end

  vim.api.nvim_create_autocmd({ 'WinClosed', 'BufLeave' }, {
    buffer = buf,
    once = true,
    callback = function()
      finish(nil, nil)
    end,
  })

  return {
    close = function()
      finish(nil, nil)
    end,
  }
end

--- Async variant of `M.select`, awaitable inside an async task.
--- @async
--- @param items any[]
--- @param opts? table
--- @return any|nil, integer|nil
M.select_async = async.wrap(3, M.select)

local function bind_keymaps(buf)
  local function map(lhs, rhs, desc)
    vim.keymap.set('n', lhs, rhs, { buffer = buf, nowait = true, silent = true, desc = desc })
  end

  map('q', M.close, 'Close dashboard')
  map('<Esc>', function()
    if ui_state.search ~= '' then
      ui_state.search = ''
      render()
    else
      M.close()
    end
  end, 'Clear filter or close')

  map('r', M.refresh, 'Refresh')
  map('?', function()
    ui_state.show_help = not ui_state.show_help
    render()
  end, 'Toggle help')

  map('<Tab>', function()
    local p = current_plugin()
    if p then
      ui_state.expanded[p.name] = not ui_state.expanded[p.name]
      render()
    end
  end, 'Toggle details')
  map('K', function()
    local p = current_plugin()
    if p then
      ui_state.expanded[p.name] = not ui_state.expanded[p.name]
      render()
    end
  end, 'Toggle details')

  map('/', function()
    local prev_search = ui_state.search
    M.input({
      title = 'Filter plugins (empty to clear)',
      default = ui_state.search,
      on_change = function(text)
        ui_state.search = vim.trim(text)
        render()
      end,
    }, function(input)
      if input == nil then
        ui_state.search = prev_search
      else
        ui_state.search = vim.trim(input)
      end
      render()
    end)
  end, 'Filter plugins')

  for idx, t in ipairs(tabs) do
    map(tostring(idx), function()
      ui_state.tab = t
      render()
    end, 'Tab: ' .. tab_labels[t])
  end

  map(']', function()
    local cur = vim.fn.index(tabs, ui_state.tab) + 1
    ui_state.tab = tabs[(cur % #tabs) + 1]
    render()
  end, 'Next filter tab')

  map('[', function()
    local cur = vim.fn.index(tabs, ui_state.tab) + 1
    ui_state.tab = tabs[((cur - 2) % #tabs) + 1]
    render()
  end, 'Previous filter tab')

  map('a', function()
    require('pack_helper').add()
  end, 'Add plugin')

  map('i', function()
    local p = current_plugin()
    if p then
      require('pack_helper').install_dependencies(p.name)
    end
  end, 'Install missing dependencies')

  map('c', function()
    start_spinner()
    require('pack_helper').check {
      force = true,
      on_progress = function()
        M.refresh()
      end,
      on_done = function()
        stop_spinner()
        M.refresh()
      end,
    }
    M.refresh()
  end, 'Check for updates')

  map('u', function()
    local p = current_plugin()
    if p and p.installed then
      require('pack_helper').update { p.name }
    elseif p then
      vim.notify('pack-helper: plugin is not installed on disk', vim.log.levels.WARN)
    end
  end, 'Update plugin')

  map('U', function()
    require('pack_helper').update()
  end, 'Update all outdated')

  map('x', function()
    local p = current_plugin()
    if p then
      require('pack_helper').toggle_disabled(p.name)
    end
  end, 'Disable/Enable plugin')

  map('d', function()
    local p = current_plugin()
    if p then
      require('pack_helper').delete(p.name)
    end
  end, 'Delete plugin')

  map('C', function()
    require('pack_helper').clean()
  end, 'Clean orphaned plugins')

  local function open_config()
    local p = current_plugin()
    if not p or not p.config or not p.config.file then
      vim.notify('pack-helper: no config file found for this plugin', vim.log.levels.WARN)
      return
    end
    local file, line = p.config.file, p.config.line or 1
    M.close()
    vim.cmd.edit(vim.fn.fnameescape(file))
    pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
  end
  map('e', open_config, 'Open config file')
  map('<CR>', open_config, 'Open config file')

  map('gx', function()
    local p = current_plugin()
    if p and p.src and p.src ~= '' then
      vim.ui.open(p.src)
    else
      vim.notify('pack-helper: no repository URL available', vim.log.levels.WARN)
    end
  end, 'Open repo in browser')
end

function M.open()
  if M.is_open() then
    vim.api.nvim_set_current_win(ui_state.win)
    M.refresh()
    return
  end

  setup_highlights()
  local cfg = config.get()

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'pack-helper'

  local win = vim.api.nvim_open_win(buf, true, dashboard_win_config(cfg))

  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = 'no'

  ui_state.buf = buf
  ui_state.win = win

  ui_state.resize_au = vim.api.nvim_create_autocmd('VimResized', {
    callback = function()
      if not M.is_open() then
        clear_resize_au()
        return
      end
      pcall(vim.api.nvim_win_set_config, ui_state.win, dashboard_win_config(config.get()))
      render()
      if type(ui_state.modal_relayout) == 'function' then
        ui_state.modal_relayout()
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(win),
    once = true,
    callback = function()
      stop_spinner()
      clear_resize_au()
      ui_state.win = nil
      ui_state.buf = nil
      reset_view_state()
    end,
  })

  bind_keymaps(buf)
  if checker.is_running() then
    start_spinner()
  end
  render()
end

return M
