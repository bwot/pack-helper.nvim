local spec_mod = require 'pack_helper.spec'

local M = {}

M.DISABLED_MARKER = '-- [pack-helper:disabled]'

local function normalize_path(path)
  return vim.fs.normalize(path):gsub('/+$', '')
end

local function is_lua_config_file(name)
  return vim.endswith(name, '.lua') or vim.endswith(name, '.lua.disabled')
end

local function collect_from_dir(dir, out, seen)
  if vim.fn.isdirectory(dir) == 0 then
    return
  end
  for name, kind in vim.fs.dir(dir) do
    local full = normalize_path(dir .. '/' .. name)
    if kind == 'directory' then
      collect_from_dir(full, out, seen)
    elseif (kind == 'file' or kind == 'link') and is_lua_config_file(name) and not seen[full] then
      seen[full] = true
      out[#out + 1] = full
    end
  end
end

--- Collect all candidate config files according to active config mode.
--- @param cfg table
--- @return string[]
function M.collect_files(cfg)
  local files = {}
  local seen = {}

  local function add_path(p)
    if type(p) ~= 'string' or p == '' then
      return
    end
    local norm = normalize_path(p)
    if vim.fn.isdirectory(norm) == 1 then
      collect_from_dir(norm, files, seen)
    elseif vim.fn.filereadable(norm) == 1 and not seen[norm] then
      seen[norm] = true
      files[#files + 1] = norm
    end
  end

  if cfg.config.mode == 'dir' then
    add_path(cfg.config.dir)
  else
    add_path(cfg.config.file)
  end

  for _, extra in ipairs(cfg.config.extra_scan_paths or {}) do
    add_path(extra)
  end

  table.sort(files)
  return files
end

local function unquote_lua_string(node, src)
  local raw = vim.treesitter.get_node_text(node, src)
  if node:type() ~= 'string' then
    return nil
  end
  for child in node:iter_children() do
    if child:type() == 'string_content' then
      return vim.treesitter.get_node_text(child, src)
    end
  end
  -- Empty string literal like '' or ""
  if raw == "''" or raw == '""' then
    return ''
  end
  return nil
end

local function field_key_name(field_node, src)
  local name_node = field_node:field('name')[1]
  if name_node then
    return vim.treesitter.get_node_text(name_node, src)
  end
  return nil
end

local function field_value_node(field_node)
  local val_node = field_node:field('value')[1]
  if val_node then
    return val_node
  end
  for child in field_node:iter_children() do
    if child:named() then
      return child
    end
  end
  return nil
end

local function derive_name(src_url, explicit_name)
  if explicit_name and explicit_name ~= '' then
    return explicit_name
  end
  if not src_url or src_url == '' then
    return nil
  end
  return src_url:gsub('/+$', ''):gsub('%.git$', ''):match '[^/]+$'
end

local function extract_entry_from_field(field_node, src, call_meta)
  local val = field_value_node(field_node)
  if not val then
    return nil
  end

  local sr, sc, er, _ = field_node:range()
  local entry = {
    line = sr + 1,
    end_line = er + 1,
    col = sc + 1,
    call_line = call_meta and call_meta.call_line or (sr + 1),
    call_end_line = call_meta and call_meta.call_end_line or (er + 1),
    single_line_call = call_meta and call_meta.single_line_call or false,
  }

  if val:type() == 'string' then
    local url = unquote_lua_string(val, src)
    if not url or url == '' then
      return nil
    end
    entry.src = url
    entry.name = derive_name(url)
    entry.kind = 'string'
    return entry
  end

  if val:type() == 'table_constructor' then
    local url, explicit_name, version_text
    local positional_idx = 0
    for child in val:iter_children() do
      if child:type() == 'field' then
        local k = field_key_name(child, src)
        local vnode = field_value_node(child)
        if k == 'src' and vnode and vnode:type() == 'string' then
          url = unquote_lua_string(vnode, src)
        elseif k == 'name' and vnode and vnode:type() == 'string' then
          explicit_name = unquote_lua_string(vnode, src)
        elseif k == 'version' and vnode then
          version_text = vim.treesitter.get_node_text(vnode, src)
        elseif not k and vnode and vnode:type() == 'string' then
          positional_idx = positional_idx + 1
          if positional_idx == 1 then
            url = unquote_lua_string(vnode, src)
          end
        end
      end
    end
    if not url or url == '' then
      return nil
    end
    entry.src = url
    entry.name = derive_name(url, explicit_name)
    entry.version_text = version_text
    entry.kind = 'table'
    return entry
  end

  return nil
end

local function find_pack_add_calls(root, src)
  local calls = {}

  local function visit(node)
    if node:type() == 'function_call' then
      local name_node = node:field('name')[1]
      local args_node = node:field('arguments')[1]
      if name_node and args_node and vim.treesitter.get_node_text(name_node, src) == 'vim.pack.add' then
        local tbl_node
        if args_node:type() == 'table_constructor' then
          tbl_node = args_node
        else
          for child in args_node:iter_children() do
            if child:type() == 'table_constructor' then
              tbl_node = child
              break
            end
          end
        end
        if tbl_node then
          local csr, _, cer, _ = node:range()
          local fields = {}
          for child in tbl_node:iter_children() do
            if child:type() == 'field' then
              fields[#fields + 1] = child
            end
          end
          calls[#calls + 1] = {
            call_node = node,
            table_node = tbl_node,
            fields = fields,
            call_line = csr + 1,
            call_end_line = cer + 1,
            single_line_call = csr == cer,
          }
        end
      end
    end

    for child in node:iter_children() do
      if child:named() then
        visit(child)
      end
    end
  end

  visit(root)
  return calls
end

local function parse_commented_disabled(lines, file_path)
  local entries = {}
  local i = 1
  while i <= #lines do
    local inner = lines[i]:match '^%s*%-%-%s*%[pack%-helper:disabled%]%s?(.*)$'
    if inner then
      local start_line = i
      local buf = { inner }
      i = i + 1
      while i <= #lines do
        local next_inner = lines[i]:match '^%s*%-%-%s*%[pack%-helper:disabled%]%s?(.*)$'
        if not next_inner then
          break
        end
        buf[#buf + 1] = next_inner
        i = i + 1
      end
      local end_line = i - 1
      local snippet = table.concat(buf, '\n')

      -- Try parsing as a full vim.pack.add call first, otherwise wrap as table element(s).
      local parsed_entries = {}
      local ok_direct, p_direct = pcall(vim.treesitter.get_string_parser, snippet, 'lua')
      if ok_direct and p_direct then
        local root = p_direct:parse()[1]:root()
        for _, call in ipairs(find_pack_add_calls(root, snippet)) do
          for _, field in ipairs(call.fields) do
            local e = extract_entry_from_field(field, snippet)
            if e then
              e.line = start_line + e.line - 1
              e.end_line = start_line + e.end_line - 1
              e.call_line = start_line + call.call_line - 1
              e.call_end_line = start_line + call.call_end_line - 1
              parsed_entries[#parsed_entries + 1] = e
            end
          end
        end
      end

      if #parsed_entries == 0 then
        local wrapped = 'return {\n' .. snippet .. '\n}'
        local ok_wrap, p_wrap = pcall(vim.treesitter.get_string_parser, wrapped, 'lua')
        if ok_wrap and p_wrap then
          local root = p_wrap:parse()[1]:root()
          local function find_ret_table(node)
            if node:type() == 'table_constructor' then
              return node
            end
            for child in node:iter_children() do
              if child:named() then
                local found = find_ret_table(child)
                if found then
                  return found
                end
              end
            end
            return nil
          end
          local tbl = find_ret_table(root)
          if tbl then
            for child in tbl:iter_children() do
              if child:type() == 'field' then
                local e = extract_entry_from_field(child, wrapped)
                if e then
                  -- Offset by -1 for the prepended 'return {\n'
                  e.line = start_line + math.max(0, e.line - 2)
                  e.end_line = math.min(end_line, start_line + math.max(0, e.end_line - 2))
                  parsed_entries[#parsed_entries + 1] = e
                end
              end
            end
          end
        end
      end

      for _, e in ipairs(parsed_entries) do
        e.file = file_path
        e.comment_disabled = true
        e.disabled = true
        entries[#entries + 1] = e
      end
    else
      i = i + 1
    end
  end

  return entries
end

--- Parse a single Lua config file and return plugin entries plus raw call metadata.
--- @param file_path string
--- @param cfg table
--- @return table[] entries, table[] calls, string[] lines
function M.scan_file(file_path, cfg)
  local norm_path = normalize_path(file_path)
  local ok_read, lines = pcall(vim.fn.readfile, norm_path)
  if not ok_read or type(lines) ~= 'table' then
    return {}, {}, {}
  end

  local src = table.concat(lines, '\n')
  local file_disabled = vim.endswith(norm_path, '.lua.disabled')
  local entries = {}
  local calls = {}

  local ok_ts, parser = pcall(vim.treesitter.get_string_parser, src, 'lua')
  if ok_ts and parser then
    local root = parser:parse()[1]:root()
    calls = find_pack_add_calls(root, src)
    for _, call in ipairs(calls) do
      for _, field in ipairs(call.fields) do
        local entry = extract_entry_from_field(field, src, call)
        if entry then
          entry.file = norm_path
          entry.file_disabled = file_disabled
          entry.comment_disabled = false
          entry.disabled = file_disabled
          entries[#entries + 1] = entry
        end
      end
    end
  end

  local disabled_entries = parse_commented_disabled(lines, norm_path)
  for _, entry in ipairs(disabled_entries) do
    entry.file_disabled = file_disabled
    entries[#entries + 1] = entry
  end

  table.sort(entries, function(a, b)
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.col < b.col
  end)

  local is_single_cfg_file = cfg.config.mode == 'file' and norm_path == normalize_path(cfg.config.file)
  local shared = is_single_cfg_file or #entries > 1
  for _, entry in ipairs(entries) do
    entry.shared = shared
  end

  return entries, calls, lines
end

--- Scan all configured paths for `vim.pack.add` plugin specs.
--- @param cfg table
--- @return table
function M.scan(cfg)
  local files = M.collect_files(cfg)
  local all_entries = {}
  local by_name = {}
  local by_url = {}

  for _, file in ipairs(files) do
    local entries = M.scan_file(file, cfg)
    for _, entry in ipairs(entries) do
      all_entries[#all_entries + 1] = entry
      if entry.name then
        by_name[entry.name] = by_name[entry.name] or entry
      end
      if entry.src then
        local norm_url = spec_mod.normalize_url(entry.src)
        if norm_url ~= '' then
          by_url[norm_url] = by_url[norm_url] or entry
        end
      end
    end
  end

  return {
    files = files,
    entries = all_entries,
    by_name = by_name,
    by_url = by_url,
  }
end

return M
