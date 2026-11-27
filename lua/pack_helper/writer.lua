local scanner = require 'pack_helper.scanner'
local spec_mod = require 'pack_helper.spec'

local M = {}

local function read_lines(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or type(lines) ~= 'table' then
    return {}
  end
  return lines
end

local function validate_lua_lines(lines)
  local text = table.concat(lines, '\n')
  local chunk, err = load(text, 'pack-helper-check')
  if not chunk then
    return false, err
  end
  return true, nil
end

local function write_lines_checked(path, lines)
  local ok_lua, lua_err = validate_lua_lines(lines)
  if not ok_lua then
    return false, 'Refusing to write invalid Lua: ' .. tostring(lua_err)
  end
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local ok_write, write_err = pcall(vim.fn.writefile, lines, path)
  if not ok_write then
    return false, tostring(write_err)
  end
  return true, nil
end

local function build_module_candidates(name, src)
  local seen = {}
  local candidates = {}
  local function add(s)
    if type(s) == 'string' and s ~= '' and not seen[s] then
      seen[s] = true
      candidates[#candidates + 1] = s
    end
  end

  local raw_names = { name }
  if src then
    local repo = src:gsub('/+$', ''):gsub('%.git$', ''):match '[^/]+$'
    if repo then
      raw_names[#raw_names + 1] = repo
    end
  end

  for _, base in ipairs(raw_names) do
    add(base)
    local stripped = base:gsub('^nvim%-', ''):gsub('^vim%-', ''):gsub('%.nvim$', ''):gsub('%.lua$', '')
    add(stripped)
    add((stripped:gsub('%-', '_')))
    add((base:gsub('%-', '_')))
    local dot_head = stripped:match '^([^.]+)%.?'
    add(dot_head)
  end

  return candidates
end

--- Detect `require(...)` calls in other lines of a shared file that appear to reference the plugin.
--- @param lines string[]
--- @param skip_start integer
--- @param skip_end integer
--- @param name string
--- @param src? string
--- @return table[]
function M.find_require_warnings(lines, skip_start, skip_end, name, src)
  local candidates = build_module_candidates(name, src)
  local warnings = {}

  for idx, line in ipairs(lines) do
    if (idx < skip_start or idx > skip_end) and not line:match '^%s*%-%-' then
      for mod in line:gmatch 'require%s*%(?%s*[\'"]([^\'"]+)[\'"]' do
        local head = mod:match '^([^./]+)' or mod
        for _, cand in ipairs(candidates) do
          if mod == cand or head == cand then
            warnings[#warnings + 1] = {
              line = idx,
              module = mod,
              text = vim.trim(line),
            }
            break
          end
        end
      end
    end
  end

  return warnings
end

local function ensure_trailing_comma(line)
  local code, comment = line:match '^(.-)(%s*%-%-.*)$'
  if not code then
    code, comment = line, ''
  end
  local trimmed = code:gsub('%s+$', '')
  if trimmed == '' or vim.endswith(trimmed, ',') or vim.endswith(trimmed, '{') then
    return line
  end
  return trimmed .. ',' .. comment
end

local function split_lines(text)
  local lines = vim.split(text, '\n', { plain = true })
  if #lines > 0 and lines[#lines] == '' then
    table.remove(lines, #lines)
  end
  return lines
end

local function expand_single_line_call(lines, call_info)
  local updated = vim.deepcopy(lines)
  local tbl = call_info.table_node
  local tsr, tsc, ter, tec = tbl:range()
  local line = updated[tsr + 1]
  local prefix = line:sub(1, tsc)
  local suffix = line:sub(tec + 1)
  local base_indent = line:match '^(%s*)' or ''
  local inner_indent = base_indent .. '  '

  local existing_items = {}
  local src_text = table.concat(updated, '\n')
  for _, field in ipairs(call_info.fields) do
    existing_items[#existing_items + 1] = vim.trim(vim.treesitter.get_node_text(field, src_text))
  end

  local expanded = { prefix .. '{' }
  for _, item in ipairs(existing_items) do
    expanded[#expanded + 1] = inner_indent .. ensure_trailing_comma(item)
  end
  expanded[#expanded + 1] = base_indent .. '}' .. suffix

  local new_lines = {}
  for i = 1, tsr do
    new_lines[#new_lines + 1] = updated[i]
  end
  vim.list_extend(new_lines, expanded)
  for i = ter + 2, #updated do
    new_lines[#new_lines + 1] = updated[i]
  end
  return new_lines
end

local function ensure_multiline_entry(entry, cfg)
  if not (entry.shared and entry.single_line_call) then
    return entry
  end
  local lines = read_lines(entry.file)
  local _, calls = scanner.scan_file(entry.file, cfg)
  for _, call in ipairs(calls) do
    if call.single_line_call and call.call_line == entry.call_line then
      local expanded = expand_single_line_call(lines, call)
      local ok, err = write_lines_checked(entry.file, expanded)
      if not ok then
        return nil, err
      end
      local entries = scanner.scan_file(entry.file, cfg)
      for _, e in ipairs(entries) do
        if e.name == entry.name and e.src == entry.src then
          return e
        end
      end
      break
    end
  end
  return entry
end

local function insert_into_table(lines, path, call_info, entry_text, spec, order)
  local updated = vim.deepcopy(lines)

  -- Expand single-line `vim.pack.add { ... }` into multiline first so entries are line-addressable.
  if call_info.single_line_call then
    return expand_single_line_call(updated, call_info)
  end

  local tbl_sr, _, tbl_er, _ = call_info.table_node:range()
  local open_line = tbl_sr + 1
  local close_line = tbl_er + 1

  -- Collect existing entries (both active via AST and disabled marker lines) inside this table.
  local entries_in_table = {}
  local file_entries = select(1, scanner.scan_file(path, { config = { mode = 'file', file = path } }))
  for _, e in ipairs(file_entries) do
    if e.line >= open_line and e.end_line <= close_line then
      entries_in_table[#entries_in_table + 1] = e
    end
  end

  local indent = '  '
  if #entries_in_table > 0 then
    indent = updated[entries_in_table[1].line]:match '^(%s*)' or '  '
    if indent == '' then
      indent = '  '
    end
  end

  local formatted = indent .. entry_text .. ','
  local insert_at = close_line

  if #entries_in_table == 0 then
    insert_at = open_line + 1
  elseif order == 'prepend' then
    insert_at = entries_in_table[1].line
  elseif order == 'alphabetical' then
    local target_key = spec.name:lower()
    insert_at = entries_in_table[#entries_in_table].end_line + 1
    for _, e in ipairs(entries_in_table) do
      if e.name and e.name:lower() > target_key then
        insert_at = e.line
        break
      end
    end
  else
    insert_at = entries_in_table[#entries_in_table].end_line + 1
  end

  if insert_at > open_line + 1 and #entries_in_table > 0 then
    local prev_line = insert_at - 1
    if prev_line >= open_line + 1 and not updated[prev_line]:match '^%s*%-%-' then
      updated[prev_line] = ensure_trailing_comma(updated[prev_line])
    end
  end

  table.insert(updated, insert_at, formatted)
  return updated, insert_at
end

local function insert_as_block(lines, path, block_text, spec, order)
  local block_lines = split_lines(block_text)
  local entries, calls = scanner.scan_file(path, { config = { mode = 'file', file = path } })

  if #calls == 0 or order == 'append' then
    local updated = vim.deepcopy(lines)
    if #updated > 0 and vim.trim(updated[#updated]) ~= '' then
      updated[#updated + 1] = ''
    end
    local insert_line = #updated + 1
    vim.list_extend(updated, block_lines)
    return updated, insert_line
  end

  -- Map each call to its earliest leading comment line and first plugin name.
  local call_blocks = {}
  for idx, call in ipairs(calls) do
    local first_line = call.call_line
    while first_line > 1 and lines[first_line - 1]:match '^%s*%-%-' do
      first_line = first_line - 1
    end
    local first_name = ''
    for _, e in ipairs(entries) do
      if e.line >= call.call_line and e.end_line <= call.call_end_line and e.name then
        first_name = e.name
        break
      end
    end
    call_blocks[idx] = {
      start_line = first_line,
      name = first_name,
    }
  end

  local insert_before
  if order == 'prepend' then
    insert_before = call_blocks[1].start_line
  elseif order == 'alphabetical' then
    local target_key = spec.name:lower()
    for _, cb in ipairs(call_blocks) do
      if cb.name:lower() > target_key then
        insert_before = cb.start_line
        break
      end
    end
  end

  local updated = vim.deepcopy(lines)
  if not insert_before then
    if #updated > 0 and vim.trim(updated[#updated]) ~= '' then
      updated[#updated + 1] = ''
    end
    local insert_line = #updated + 1
    vim.list_extend(updated, block_lines)
    return updated, insert_line
  end

  local out = {}
  for i = 1, insert_before - 1 do
    out[#out + 1] = updated[i]
  end
  vim.list_extend(out, block_lines)
  out[#out + 1] = ''
  for i = insert_before, #updated do
    out[#out + 1] = updated[i]
  end
  return out, insert_before
end

--- Write a new plugin spec to config according to configured mode/order/style.
--- @param spec table
--- @param cfg table
--- @return table|nil, string|nil
function M.add_plugin(spec, cfg)
  if cfg.config.mode == 'dir' then
    local dir = cfg.config.dir
    vim.fn.mkdir(dir, 'p')
    local filename = spec_mod.derive_filename(spec, cfg)
    local target = dir .. '/' .. filename

    -- Avoid overwriting an unrelated existing config file with a different plugin name.
    if vim.fn.filereadable(target) == 1 then
      local existing_lines = read_lines(target)
      if #existing_lines > 0 then
        local fallback = dir .. '/' .. spec.name .. '.lua'
        if fallback ~= target and vim.fn.filereadable(fallback) == 0 then
          target = fallback
        else
          local block = spec_mod.format_block(spec, cfg)
          local updated, line_no = insert_as_block(existing_lines, target, block, spec, 'append')
          local ok, err = write_lines_checked(target, updated)
          if not ok then
            return nil, err
          end
          return { file = target, line = line_no }, nil
        end
      end
    end

    local lines = split_lines(spec_mod.format_block(spec, cfg))
    local ok, err = write_lines_checked(target, lines)
    if not ok then
      return nil, err
    end
    return { file = target, line = 1 }, nil
  end

  -- Single-file mode
  local target = cfg.config.file
  local lines = read_lines(target)
  local has_content = false
  for _, l in ipairs(lines) do
    if vim.trim(l) ~= '' then
      has_content = true
      break
    end
  end

  local entry_text = spec_mod.format_entry(spec)
  if not has_content then
    local initial = {
      'vim.pack.add {',
      '  ' .. entry_text .. ',',
      '}',
    }
    local ok, err = write_lines_checked(target, initial)
    if not ok then
      return nil, err
    end
    return { file = target, line = 2 }, nil
  end

  local _, calls = scanner.scan_file(target, cfg)
  local style = cfg.config.single_file_style
  local use_table = false

  if style == 'table' and #calls >= 1 then
    use_table = true
  elseif style == 'auto' and #calls == 1 then
    local call = calls[1]
    local has_trailing_code = false
    for i = call.call_end_line + 1, #lines do
      local trimmed = vim.trim(lines[i])
      if trimmed ~= '' and not vim.startswith(trimmed, '--') then
        has_trailing_code = true
        break
      end
    end
    if #call.fields >= 2 or not call.single_line_call or not has_trailing_code then
      use_table = true
    end
  end

  if use_table then
    local call = calls[1]
    if call.single_line_call then
      -- Expand single-line table first, then re-scan to insert with accurate lines & ordering.
      local expanded = insert_into_table(lines, target, call, entry_text, spec, cfg.config.order)
      local ok_expand, err_expand = write_lines_checked(target, expanded)
      if not ok_expand then
        return nil, err_expand
      end
      lines = expanded
      _, calls = scanner.scan_file(target, cfg)
      call = calls[1]
    end
    local updated, insert_line = insert_into_table(lines, target, call, entry_text, spec, cfg.config.order)
    local ok, err = write_lines_checked(target, updated)
    if not ok then
      return nil, err
    end
    return { file = target, line = insert_line }, nil
  end

  local block = spec_mod.format_block(spec, cfg)
  local updated, insert_line = insert_as_block(lines, target, block, spec, cfg.config.order)
  local ok, err = write_lines_checked(target, updated)
  if not ok then
    return nil, err
  end
  return { file = target, line = insert_line }, nil
end

--- Disable a plugin's config entry (rename dedicated file or comment marker in shared file).
--- @param entry table
--- @param cfg? table
--- @return table|nil, string|nil
function M.disable(entry, cfg)
  if not entry or not entry.file then
    return nil, 'No config entry found for plugin'
  end

  if entry.disabled then
    return { file = entry.file, warnings = {} }, nil
  end

  if not entry.shared then
    local dest = entry.file .. '.disabled'
    local ok, err = vim.uv.fs_rename(entry.file, dest)
    if not ok then
      return nil, 'Failed to rename config file: ' .. tostring(err)
    end
    return { file = dest, renamed = true, warnings = {} }, nil
  end

  local expanded_entry, exp_err = ensure_multiline_entry(entry, cfg or require('pack_helper.config').get())
  if not expanded_entry then
    return nil, exp_err
  end
  entry = expanded_entry

  local lines = read_lines(entry.file)
  local warnings = M.find_require_warnings(lines, entry.line, entry.end_line, entry.name, entry.src)
  local updated = vim.deepcopy(lines)
  for i = entry.line, entry.end_line do
    local indent, rest = updated[i]:match '^(%s*)(.*)$'
    updated[i] = (indent or '') .. scanner.DISABLED_MARKER .. ' ' .. (rest or '')
  end

  local ok, err = write_lines_checked(entry.file, updated)
  if not ok then
    return nil, err
  end
  return { file = entry.file, renamed = false, warnings = warnings }, nil
end

--- Re-enable a disabled plugin's config entry.
--- @param entry table
--- @return table|nil, string|nil
function M.enable(entry)
  if not entry or not entry.file then
    return nil, 'No config entry found for plugin'
  end

  if not entry.disabled then
    return { file = entry.file, warnings = {} }, nil
  end

  if entry.file_disabled and not entry.shared then
    local dest = entry.file:gsub('%.disabled$', '')
    local ok, err = vim.uv.fs_rename(entry.file, dest)
    if not ok then
      return nil, 'Failed to re-enable config file: ' .. tostring(err)
    end
    return { file = dest, renamed = true }, nil
  end

  local target_file = entry.file
  if entry.file_disabled then
    local dest = entry.file:gsub('%.disabled$', '')
    local ok, err = vim.uv.fs_rename(entry.file, dest)
    if not ok then
      return nil, 'Failed to re-enable config file: ' .. tostring(err)
    end
    target_file = dest
  end

  if entry.comment_disabled then
    local lines = read_lines(target_file)
    local updated = vim.deepcopy(lines)
    for i = entry.line, entry.end_line do
      updated[i] = updated[i]:gsub('^(%s*)%-%-%s*%[pack%-helper:disabled%]%s?', '%1', 1)
    end
    local ok, err = write_lines_checked(target_file, updated)
    if not ok then
      return nil, err
    end
  end

  return { file = target_file, renamed = entry.file_disabled }, nil
end

--- Remove a plugin's config (delete dedicated file or remove entry from shared file).
--- @param entry table
--- @param cfg? table
--- @return table|nil, string|nil
function M.remove_config(entry, cfg)
  if not entry or not entry.file then
    return nil, 'No config entry found for plugin'
  end

  if not entry.shared then
    local ok, err = vim.uv.fs_unlink(entry.file)
    if not ok then
      return nil, 'Failed to delete config file: ' .. tostring(err)
    end
    return { file = entry.file, deleted_file = true, warnings = {} }, nil
  end

  local expanded_entry, exp_err = ensure_multiline_entry(entry, cfg or require('pack_helper.config').get())
  if not expanded_entry then
    return nil, exp_err
  end
  entry = expanded_entry

  local lines = read_lines(entry.file)
  local warnings = M.find_require_warnings(lines, entry.line, entry.end_line, entry.name, entry.src)

  local updated = {}
  for i, line in ipairs(lines) do
    if i < entry.line or i > entry.end_line then
      updated[#updated + 1] = line
    end
  end

  -- If the enclosing `vim.pack.add { ... }` block is now empty, remove that empty block too.
  if entry.call_line and entry.call_end_line then
    local removed_count = entry.end_line - entry.line + 1
    local new_call_end = entry.call_end_line - removed_count
    local has_inner = false
    for i = entry.call_line, new_call_end do
      local l = updated[i] or ''
      local stripped = l:gsub('vim%.pack%.add%s*%b()', ''):gsub('vim%.pack%.add', ''):gsub('[{}%s,]', '')
      if stripped ~= '' and not l:match '^%s*%-%-' then
        has_inner = true
        break
      end
    end
    if not has_inner then
      local pruned = {}
      for i, line in ipairs(updated) do
        if i < entry.call_line or i > new_call_end then
          pruned[#pruned + 1] = line
        end
      end
      updated = pruned
    end
  end

  local ok, err = write_lines_checked(entry.file, updated)
  if not ok then
    return nil, err
  end
  return { file = entry.file, deleted_file = false, warnings = warnings }, nil
end

return M
