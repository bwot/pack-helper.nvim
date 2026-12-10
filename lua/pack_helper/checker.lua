local async = require 'pack_helper.async'
local config = require 'pack_helper.config'

local M = {}

local has_progress = vim.fn.has 'nvim-0.13' == 1

local state = {
  results = {},
  running = false,
  task = nil,
  progress = { done = 0, total = 0, current = nil },
  last_checked = nil,
  callbacks = {},
}

local function cache_path()
  return vim.fn.stdpath 'state' .. '/pack-helper-cache.json'
end

local function clean_env()
  local env = vim.fn.environ()
  env.GIT_DIR = nil
  env.GIT_WORK_TREE = nil
  return env
end

local function emit_progress(status, message, percent)
  if not has_progress then
    return
  end
  pcall(vim.api.nvim_echo, { { message } }, false, {
    id = 'pack-helper.check',
    kind = 'progress',
    source = 'pack-helper',
    title = 'Checking plugins',
    status = status,
    percent = percent,
  })
end

--- @async
local function git(args, cwd)
  local cmd = vim.list_extend({ 'git', '-c', 'gc.auto=0' }, args)
  local res = async.system(cmd, { cwd = cwd, text = true, env = clean_env(), clear_env = true })
  if res.code ~= 0 then
    local msg = vim.trim(res.stderr or res.stdout or 'git command failed')
    return false, msg
  end
  return true, (res.stdout or ''):gsub('\n+$', '')
end

local function parse_semver(tag)
  return vim.version.parse(tag, { strict = true })
end

local function is_version_range(v)
  return type(v) == 'table' and pcall(v.has, v, '1.0.0')
end

local function find_latest_matching_tag(tags, range)
  local best_tag, best_ver
  for _, tag in ipairs(tags) do
    local parsed = parse_semver(tag)
    if parsed and range:has(parsed) then
      if not best_ver or parsed > best_ver then
        best_ver = parsed
        best_tag = tag
      end
    end
  end
  return best_tag
end

--- @async
local function collect_newer_semver_tags(tags, cwd, sha_head)
  local all_semver = vim.tbl_filter(function(t)
    return parse_semver(t) ~= nil
  end, tags)
  if #all_semver == 0 then
    return {}
  end

  local ok_cur, cur_out = git({ 'tag', '--list', '--points-at', sha_head }, cwd)
  local ok_old, old_out = git({ 'tag', '--list', '--no-contains', sha_head }, cwd)

  local past = {}
  if ok_cur and cur_out ~= '' then
    vim.list_extend(past, vim.split(cur_out, '\n', { trimempty = true }))
  end
  if ok_old and old_out ~= '' then
    vim.list_extend(past, vim.split(old_out, '\n', { trimempty = true }))
  end

  local best_past
  for _, t in ipairs(past) do
    local pv = parse_semver(t)
    if pv and (not best_past or pv > best_past) then
      best_past = pv
    end
  end
  if not best_past then
    return {}
  end

  local newer = {}
  for _, t in ipairs(all_semver) do
    local tv = parse_semver(t)
    if tv and tv > best_past then
      newer[#newer + 1] = t
    end
  end
  table.sort(newer, function(a, b)
    return parse_semver(a) > parse_semver(b)
  end)
  return newer
end

--- @async
local function resolve_target_ref(plug, cwd)
  local version = plug.spec.version
  if version == nil then
    local ok, out = git({ 'rev-parse', '--abbrev-ref', 'origin/HEAD' }, cwd)
    if not ok or out == '' then
      return false, 'Unable to determine default branch (origin/HEAD)'
    end
    local branch = out:gsub('^origin/', '')
    return true, 'origin/' .. branch, branch, nil
  end

  if type(version) == 'string' then
    local ok_branch = git({ 'rev-parse', '--verify', '--quiet', 'origin/' .. version }, cwd)
    if ok_branch then
      return true, 'origin/' .. version, version, nil
    end
    return true, version, version, nil
  end

  if is_version_range(version) then
    local ok_tags, out = git({ 'tag', '--list', '--sort=-v:refname' }, cwd)
    if not ok_tags then
      return false, 'Failed to list git tags: ' .. out
    end
    local tags = out == '' and {} or vim.split(out, '\n', { trimempty = true })
    local matched = find_latest_matching_tag(tags, version)
    if not matched then
      return false, 'No semver tag satisfies version constraint ' .. tostring(version)
    end
    return true, matched, matched, tags
  end

  return false, 'Unsupported version spec'
end

--- @async
local function check_one_plugin(plug)
  local name = plug.spec.name
  local cwd = plug.path
  local now = os.time()

  if vim.fn.isdirectory(cwd) == 0 then
    return {
      name = name,
      status = 'error',
      err = 'Plugin directory missing on disk',
      checked_at = now,
    }
  end

  local ok_fetch, fetch_err =
    git({ 'fetch', '--quiet', '--tags', '--force', '--recurse-submodules=yes', 'origin' }, cwd)
  if not ok_fetch then
    return {
      name = name,
      status = 'error',
      err = fetch_err,
      checked_at = now,
    }
  end

  local ok_head, sha_head = git({ 'rev-list', '-1', 'HEAD' }, cwd)
  if not ok_head then
    return {
      name = name,
      status = 'error',
      err = sha_head,
      checked_at = now,
    }
  end

  local ok_ref, target_ref_or_err, version_str, cached_tags = resolve_target_ref(plug, cwd)
  if not ok_ref then
    return {
      name = name,
      status = 'error',
      sha_head = sha_head,
      err = target_ref_or_err,
      checked_at = now,
    }
  end

  local ok_target, sha_target = git({ 'rev-list', '-1', target_ref_or_err }, cwd)
  if not ok_target then
    return {
      name = name,
      status = 'error',
      sha_head = sha_head,
      version_str = version_str,
      err = sha_target,
      checked_at = now,
    }
  end

  if sha_head == sha_target then
    local newer_tags = cached_tags and collect_newer_semver_tags(cached_tags, cwd, sha_head) or {}
    return {
      name = name,
      status = 'up_to_date',
      sha_head = sha_head,
      sha_target = sha_target,
      version_str = version_str,
      behind = 0,
      ahead = 0,
      commits = {},
      newer_tags = newer_tags,
      checked_at = now,
    }
  end

  local range_ahead = sha_head .. '..' .. sha_target
  local range_behind = sha_target .. '..' .. sha_head
  local ok_cnt, cnt_out = git({ 'rev-list', '--count', range_ahead }, cwd)
  local behind = ok_cnt and (tonumber(cnt_out) or 0) or 0
  local ok_ah, ah_out = git({ 'rev-list', '--count', range_behind }, cwd)
  local ahead = ok_ah and (tonumber(ah_out) or 0) or 0
  local ok_log, log_out = git({ 'log', '--pretty=format:%h %s', '--max-count=20', range_ahead }, cwd)
  local commits = (ok_log and log_out ~= '') and vim.split(log_out, '\n', { trimempty = true }) or {}

  return {
    name = name,
    status = 'outdated',
    sha_head = sha_head,
    sha_target = sha_target,
    version_str = version_str,
    behind = behind,
    ahead = ahead,
    commits = commits,
    newer_tags = {},
    checked_at = now,
  }
end

--- Persist check results and timestamp to Neovim state directory.
function M.save_cache()
  local path = cache_path()
  pcall(vim.fn.mkdir, vim.fs.dirname(path), 'p')
  local payload = {
    last_checked = state.last_checked,
    results = state.results,
  }
  pcall(vim.fn.writefile, { vim.json.encode(payload) }, path)
end

--- Hydrate cached check results from disk if available.
function M.load_cache()
  local path = cache_path()
  if vim.fn.filereadable(path) == 0 then
    return
  end
  local ok_read, lines = pcall(vim.fn.readfile, path)
  if not ok_read or #lines == 0 then
    return
  end
  local ok_json, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
  if ok_json and type(decoded) == 'table' then
    state.last_checked = tonumber(decoded.last_checked)
    state.results = type(decoded.results) == 'table' and decoded.results or {}
  end
end

--- Run an asynchronous, non-destructive update check across installed `vim.pack` plugins.
--- Always returns a task handle (`vim.async.Task` on Neovim 0.13+) that resolves to the results table.
--- @param opts? table `{ startup?: boolean, force?: boolean, silent?: boolean, on_progress?: fun(p: table, res: table), on_done?: fun(results: table) }`
--- @return table task
function M.check(opts)
  opts = opts or {}
  local cfg = config.get()

  if opts.startup and not opts.force then
    M.load_cache()
    if state.last_checked and (os.time() - state.last_checked) < cfg.updates.check_interval then
      if M.outdated_count() > 0 then
        vim.api.nvim_exec_autocmds('User', { pattern = 'PackHelperUpdateCheckDone' })
        if not opts.silent and cfg.updates.notify then
          vim.notify(
            ('pack-helper: %d plugin update(s) available (cached)'):format(M.outdated_count()),
            vim.log.levels.INFO
          )
        end
      end
      if opts.on_done then
        opts.on_done(state.results)
      end
      return async.run(function()
        return state.results
      end)
    end
  end

  if opts.on_done then
    state.callbacks[#state.callbacks + 1] = opts.on_done
  end

  if state.running and state.task then
    return state.task
  end

  local ok_get, installed = pcall(vim.pack.get, nil, { info = false })
  if not ok_get or type(installed) ~= 'table' or #installed == 0 then
    state.last_checked = os.time()
    M.save_cache()
    vim.api.nvim_exec_autocmds('User', { pattern = 'PackHelperUpdateCheckDone' })
    local cbs = state.callbacks
    state.callbacks = {}
    for _, cb in ipairs(cbs) do
      cb(state.results)
    end
    return async.run(function()
      return state.results
    end)
  end

  state.running = true
  state.progress = { done = 0, total = #installed, current = nil }
  emit_progress('running', ('Checking 0/%d plugins'):format(#installed), 0)

  local max_workers = math.max(1, math.min(cfg.updates.concurrency or 8, #installed))
  local timeout_ms = cfg.updates.timeout or 0
  local completed_normally = false

  local task = async.run('pack_helper.check', function()
    local sem = async.semaphore(max_workers)
    local tasks = {}

    for _, plug in ipairs(installed) do
      tasks[#tasks + 1] = async.run(function()
        return sem:with(function()
          state.progress.current = plug.spec.name
          if timeout_ms > 0 then
            local sub = async.run(check_one_plugin, plug)
            local ok_t, res_or_err = pcall(async.timeout, timeout_ms, sub)
            if ok_t then
              return res_or_err
            end
            if res_or_err == 'timeout' then
              return {
                name = plug.spec.name,
                status = 'error',
                err = ('Timed out after %ds'):format(math.ceil(timeout_ms / 1000)),
                checked_at = os.time(),
              }
            end
            error(res_or_err, 0)
          end
          return check_one_plugin(plug)
        end)
      end)
    end

    local next_task = async.iter(tasks)
    while true do
      local done_task = next_task()
      if done_task == nil then
        break
      end
      local result = async.await(done_task)
      state.results[result.name] = result
      state.progress.done = state.progress.done + 1

      local pct = math.floor((state.progress.done / state.progress.total) * 100)
      emit_progress(
        'running',
        ('Checked %d/%d (%s)'):format(state.progress.done, state.progress.total, result.name),
        pct
      )

      if opts.on_progress then
        opts.on_progress(state.progress, result)
      end
    end

    completed_normally = true
    state.running = false
    state.task = nil
    state.progress.current = nil
    state.last_checked = os.time()
    M.save_cache()

    local outdated = M.outdated_count()
    local done_msg = outdated > 0 and ('%d plugin update(s) available'):format(outdated) or 'All plugins up to date'
    emit_progress('success', done_msg, 100)
    vim.api.nvim_exec_autocmds('User', { pattern = 'PackHelperUpdateCheckDone' })

    if not opts.silent and cfg.updates.notify then
      if outdated > 0 then
        vim.notify(('pack-helper: %d plugin update(s) available'):format(outdated), vim.log.levels.INFO)
      else
        vim.notify('pack-helper: all plugins are up to date', vim.log.levels.INFO)
      end
    end

    local cbs = state.callbacks
    state.callbacks = {}
    for _, cb in ipairs(cbs) do
      cb(state.results)
    end

    return state.results
  end)

  state.task = task

  task:on_complete(function()
    if not completed_normally then
      state.running = false
      if state.task == task then
        state.task = nil
      end
      state.progress.current = nil
      state.callbacks = {}
      emit_progress('cancel', 'Update check cancelled', nil)
    end
  end)

  return task
end

function M.get_result(name)
  return state.results[name]
end

function M.get_all()
  return state.results
end

function M.is_running()
  return state.running
end

function M.get_progress()
  return state.progress
end

function M.get_last_checked()
  return state.last_checked
end

function M.clear_plugin(name)
  if name and state.results[name] ~= nil then
    state.results[name] = nil
    M.save_cache()
  end
end

--- Mark a plugin as up to date at the given revision and persist cache.
--- @param name string
--- @param rev string
function M.mark_up_to_date(name, rev)
  if type(name) ~= 'string' or name == '' or type(rev) ~= 'string' or rev == '' then
    return
  end
  local prev = state.results[name]
  state.results[name] = {
    name = name,
    status = 'up_to_date',
    sha_head = rev,
    sha_target = rev,
    version_str = prev and prev.version_str or nil,
    behind = 0,
    ahead = 0,
    commits = {},
    newer_tags = {},
    checked_at = os.time(),
  }
  M.save_cache()
  vim.api.nvim_exec_autocmds('User', { pattern = 'PackHelperUpdateCheckDone' })
end

--- Reconcile cached check state for a plugin against its current on-disk revision.
--- @param name string
--- @param rev? string
function M.reconcile_plugin(name, rev)
  local res = state.results[name]
  if not res or type(rev) ~= 'string' or rev == '' then
    return
  end

  if res.status == 'outdated' and res.sha_target and rev == res.sha_target then
    state.results[name] = {
      name = res.name or name,
      status = 'up_to_date',
      sha_head = rev,
      sha_target = res.sha_target,
      version_str = res.version_str,
      behind = 0,
      ahead = 0,
      commits = {},
      newer_tags = {},
      checked_at = res.checked_at,
    }
    M.save_cache()
    vim.api.nvim_exec_autocmds('User', { pattern = 'PackHelperUpdateCheckDone' })
  elseif (res.status == 'up_to_date' or res.status == 'outdated') and res.sha_head and rev ~= res.sha_head then
    state.results[name] = nil
    M.save_cache()
    vim.api.nvim_exec_autocmds('User', { pattern = 'PackHelperUpdateCheckDone' })
  end
end

function M.outdated_count()
  local count = 0
  for _, res in pairs(state.results) do
    if res.status == 'outdated' then
      count = count + 1
    end
  end
  return count
end

return M
