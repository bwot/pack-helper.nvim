local config = require 'pack_helper.config'

local M = {}

local state = {
  results = {},
  running = false,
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

local function git_async(args, cwd, cb)
  local cmd = vim.list_extend({ 'git', '-c', 'gc.auto=0' }, args)
  vim.system(cmd, { cwd = cwd, text = true, env = clean_env(), clear_env = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local msg = vim.trim(res.stderr or res.stdout or 'git command failed')
        cb(false, msg)
      else
        cb(true, (res.stdout or ''):gsub('\n+$', ''))
      end
    end)
  end)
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

local function collect_newer_semver_tags(tags, cwd, sha_head, cb)
  local all_semver = vim.tbl_filter(function(t)
    return parse_semver(t) ~= nil
  end, tags)
  if #all_semver == 0 then
    cb {}
    return
  end

  git_async({ 'tag', '--list', '--points-at', sha_head }, cwd, function(ok_cur, cur_out)
    git_async({ 'tag', '--list', '--no-contains', sha_head }, cwd, function(ok_old, old_out)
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
        cb {}
        return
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
      cb(newer)
    end)
  end)
end

local function resolve_target_ref(plug, cwd, cb)
  local version = plug.spec.version
  if version == nil then
    git_async({ 'rev-parse', '--abbrev-ref', 'origin/HEAD' }, cwd, function(ok, out)
      if not ok or out == '' then
        cb(false, 'Unable to determine default branch (origin/HEAD)')
        return
      end
      local branch = out:gsub('^origin/', '')
      cb(true, 'origin/' .. branch, branch, nil)
    end)
    return
  end

  if type(version) == 'string' then
    git_async({ 'rev-parse', '--verify', '--quiet', 'origin/' .. version }, cwd, function(ok_branch)
      if ok_branch then
        cb(true, 'origin/' .. version, version, nil)
      else
        cb(true, version, version, nil)
      end
    end)
    return
  end

  if is_version_range(version) then
    git_async({ 'tag', '--list', '--sort=-v:refname' }, cwd, function(ok_tags, out)
      if not ok_tags then
        cb(false, 'Failed to list git tags: ' .. out)
        return
      end
      local tags = out == '' and {} or vim.split(out, '\n', { trimempty = true })
      local matched = find_latest_matching_tag(tags, version)
      if not matched then
        cb(false, 'No semver tag satisfies version constraint ' .. tostring(version))
        return
      end
      cb(true, matched, matched, tags)
    end)
    return
  end

  cb(false, 'Unsupported version spec')
end

local function check_one_plugin(plug, cb)
  local name = plug.spec.name
  local cwd = plug.path
  local now = os.time()

  if vim.fn.isdirectory(cwd) == 0 then
    cb {
      name = name,
      status = 'error',
      err = 'Plugin directory missing on disk',
      checked_at = now,
    }
    return
  end

  git_async(
    { 'fetch', '--quiet', '--tags', '--force', '--recurse-submodules=yes', 'origin' },
    cwd,
    function(ok_fetch, fetch_err)
      if not ok_fetch then
        cb {
          name = name,
          status = 'error',
          err = fetch_err,
          checked_at = now,
        }
        return
      end

      git_async({ 'rev-list', '-1', 'HEAD' }, cwd, function(ok_head, sha_head)
        if not ok_head then
          cb {
            name = name,
            status = 'error',
            err = sha_head,
            checked_at = now,
          }
          return
        end

        resolve_target_ref(plug, cwd, function(ok_ref, target_ref_or_err, version_str, cached_tags)
          if not ok_ref then
            cb {
              name = name,
              status = 'error',
              sha_head = sha_head,
              err = target_ref_or_err,
              checked_at = now,
            }
            return
          end

          git_async({ 'rev-list', '-1', target_ref_or_err }, cwd, function(ok_target, sha_target)
            if not ok_target then
              cb {
                name = name,
                status = 'error',
                sha_head = sha_head,
                version_str = version_str,
                err = sha_target,
                checked_at = now,
              }
              return
            end

            if sha_head == sha_target then
              local finish_same = function(newer_tags)
                cb {
                  name = name,
                  status = 'up_to_date',
                  sha_head = sha_head,
                  sha_target = sha_target,
                  version_str = version_str,
                  behind = 0,
                  ahead = 0,
                  commits = {},
                  newer_tags = newer_tags or {},
                  checked_at = now,
                }
              end
              if cached_tags then
                collect_newer_semver_tags(cached_tags, cwd, sha_head, finish_same)
              else
                finish_same {}
              end
              return
            end

            local range_ahead = sha_head .. '..' .. sha_target
            local range_behind = sha_target .. '..' .. sha_head
            git_async({ 'rev-list', '--count', range_ahead }, cwd, function(ok_cnt, cnt_out)
              local behind = ok_cnt and (tonumber(cnt_out) or 0) or 0
              git_async({ 'rev-list', '--count', range_behind }, cwd, function(ok_ah, ah_out)
                local ahead = ok_ah and (tonumber(ah_out) or 0) or 0
                git_async(
                  { 'log', '--pretty=format:%h %s', '--max-count=20', range_ahead },
                  cwd,
                  function(ok_log, log_out)
                    local commits = (ok_log and log_out ~= '') and vim.split(log_out, '\n', { trimempty = true }) or {}
                    cb {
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
                )
              end)
            end)
          end)
        end)
      end)
    end
  )
end

--- Persist check results and timestamp to Neovim state directory.
function M.save_cache()
  local path = cache_path()
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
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
--- @param opts? table `{ startup?: boolean, force?: boolean, silent?: boolean, on_progress?: fun(p: table), on_done?: fun(results: table) }`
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
      return
    end
  end

  if opts.on_done then
    state.callbacks[#state.callbacks + 1] = opts.on_done
  end

  if state.running then
    return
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
    return
  end

  state.running = true
  state.progress = { done = 0, total = #installed, current = nil }

  local next_idx = 1
  local active_workers = 0
  local max_workers = math.max(1, math.min(cfg.updates.concurrency or 8, #installed))

  local function finish_all()
    state.running = false
    state.progress.current = nil
    state.last_checked = os.time()
    M.save_cache()
    vim.api.nvim_exec_autocmds('User', { pattern = 'PackHelperUpdateCheckDone' })

    if not opts.silent and cfg.updates.notify then
      local outdated = M.outdated_count()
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
  end

  local function spawn_next()
    while active_workers < max_workers and next_idx <= #installed do
      local plug = installed[next_idx]
      next_idx = next_idx + 1
      active_workers = active_workers + 1
      state.progress.current = plug.spec.name

      check_one_plugin(plug, function(result)
        state.results[result.name] = result
        state.progress.done = state.progress.done + 1
        active_workers = active_workers - 1

        if opts.on_progress then
          opts.on_progress(state.progress, result)
        end

        if state.progress.done >= state.progress.total then
          finish_all()
        else
          spawn_next()
        end
      end)
    end
  end

  spawn_next()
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
