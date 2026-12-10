--- Internal async adapter.
--- Delegates directly to Neovim 0.13's native `vim.async` when available, and
--- falls back to a minimal coroutine-based shim on Neovim 0.12.
local M = {}

local native = type(vim.async) == 'table' and vim.async or nil

--- Return whether native Neovim 0.13 `vim.async` is active.
--- @return boolean
function M.is_native()
  return native ~= nil
end

local function close_handle(handle)
  if type(handle) ~= 'table' and type(handle) ~= 'userdata' then
    return
  end
  if type(handle.stop) == 'function' then
    pcall(handle.stop, handle)
  end
  if type(handle.close) == 'function' then
    pcall(handle.close, handle)
  elseif type(handle.kill) == 'function' then
    pcall(handle.kill, handle, 15)
  end
end

if native then
  M.run = native.run
  M.await = native.await
  M.pawait = native.pawait
  M.wrap = native.wrap
  M.sleep = native.sleep
  M.timeout = native.timeout
  M.semaphore = native.semaphore
  M.iter = native.iter

  --- Await `vim.system()` and resume on the main event loop.
  --- On 0.13, `SystemObj:close()` stops the subprocess when the task is closed.
  --- @async
  --- @param cmd string[]
  --- @param opts? vim.SystemOpts
  --- @return vim.SystemCompleted
  function M.system(cmd, opts)
    local res = native.await(3, vim.system, cmd, opts or {})
    native.await(vim.schedule)
    return res
  end

  return M
end

-- ============================================================================
-- Neovim 0.12 minimal coroutine fallback
-- ============================================================================

local F = vim.F
local CANCELLED = setmetatable({}, {
  __tostring = function()
    return 'cancelled'
  end,
})

local current_task = nil

local Task = {}
Task.__index = Task

local function notify_listeners(task)
  local listeners = task._listeners
  task._listeners = {}
  for _, cb in ipairs(listeners) do
    pcall(cb, task)
  end
end

function Task:on_complete(cb)
  if self._done then
    cb(self)
    return function() end
  end
  local listeners = self._listeners
  listeners[#listeners + 1] = cb
  return function()
    for i = #listeners, 1, -1 do
      if listeners[i] == cb then
        table.remove(listeners, i)
        break
      end
    end
  end
end

function Task:close()
  if self._done or self._closing then
    return
  end
  self._closing = true

  for _, child in ipairs(self._children) do
    child:close()
  end

  local closable = self._closable
  self._closable = nil
  if closable then
    close_handle(closable)
  end

  if self._cancel_wait then
    local cancel_fn = self._cancel_wait
    self._cancel_wait = nil
    cancel_fn()
  end
end

function Task:wait(timeout)
  if not self._done then
    vim.wait(timeout or 1e9, function()
      return self._done
    end, 10)
  end
  if not self._done then
    error('timeout', 0)
  end
  if not self._ok then
    error(self._result[1], 0)
  end
  return unpack(self._result, 1, self._result.n)
end

function Task:pwait(timeout)
  return pcall(self.wait, self, timeout)
end

local function step(task, ...)
  if task._done then
    return
  end

  local prev = current_task
  current_task = task
  local ok, yielded = coroutine.resume(task._co, ...)
  current_task = prev

  if not ok then
    task._done = true
    task._ok = false
    task._result = F.pack_len(yielded == CANCELLED and 'cancelled' or yielded)
    for _, child in ipairs(task._children) do
      child:close()
    end
    notify_listeners(task)
    return
  end

  if coroutine.status(task._co) == 'dead' then
    task._done = true
    task._ok = true
    task._result = yielded -- packed by wrapper
    notify_listeners(task)
  end
end

function M.run(name_or_fn, ...)
  local fn, args
  if type(name_or_fn) == 'string' then
    fn = select(1, ...)
    args = F.pack_len(select(2, ...))
  else
    fn = name_or_fn
    args = F.pack_len(...)
  end

  local task = setmetatable({
    _co = nil,
    _done = false,
    _closing = false,
    _ok = false,
    _result = nil,
    _closable = nil,
    _cancel_wait = nil,
    _children = {},
    _listeners = {},
  }, Task)

  if current_task then
    current_task._children[#current_task._children + 1] = task
  end

  task._co = coroutine.create(function()
    return F.pack_len(fn(unpack(args, 1, args.n)))
  end)

  step(task)
  return task
end

local function await_task(target)
  local task = assert(current_task, 'pack_helper.async.await must be called inside a task')
  if task._closing then
    error(CANCELLED, 0)
  end
  if not target._done then
    local resumed = false
    local unsub
    local function resume_wait(cancelled)
      if resumed then
        return
      end
      resumed = true
      task._cancel_wait = nil
      if unsub then
        unsub()
      end
      step(task, cancelled and CANCELLED or nil)
    end
    unsub = target:on_complete(function()
      resume_wait(false)
    end)
    task._cancel_wait = function()
      resume_wait(true)
    end
    local signal = coroutine.yield()
    if signal == CANCELLED or task._closing then
      error(CANCELLED, 0)
    end
  end

  if not target._ok then
    error(target._result[1], 0)
  end
  return unpack(target._result, 1, target._result.n)
end

local function await_callback(argc, fn, ...)
  local task = assert(current_task, 'pack_helper.async.await must be called inside a task')
  if task._closing then
    error(CANCELLED, 0)
  end

  local sync_done = false
  local sync_res
  local resumed = false

  local function cb(...)
    if resumed then
      return
    end
    resumed = true
    task._closable = nil
    task._cancel_wait = nil
    if not sync_done then
      sync_done = true
      sync_res = F.pack_len(...)
      return
    end
    step(task, F.pack_len(...))
  end

  local handle
  if argc == nil then
    handle = fn(cb)
  else
    local call_args = F.pack_len(...)
    local full = {}
    for i = 1, argc - 1 do
      full[i] = call_args[i]
    end
    full[argc] = cb
    for i = argc, call_args.n do
      full[i + 1] = call_args[i]
    end
    handle = fn(unpack(full, 1, math.max(argc, call_args.n + 1)))
  end

  if sync_done then
    return unpack(sync_res, 1, sync_res.n)
  end

  sync_done = true
  task._closable = handle
  task._cancel_wait = function()
    if resumed then
      return
    end
    resumed = true
    step(task, CANCELLED)
  end

  local res = coroutine.yield()
  if res == CANCELLED or task._closing then
    error(CANCELLED, 0)
  end
  return unpack(res, 1, res.n)
end

function M.await(a, b, ...)
  if type(a) == 'table' then
    return await_task(a)
  elseif type(a) == 'function' then
    return await_callback(nil, a)
  elseif type(a) == 'number' then
    return await_callback(a, b, ...)
  end
  error('pack_helper.async.await: invalid arguments', 2)
end

function M.pawait(...)
  local task = assert(current_task, 'pack_helper.async.pawait must be called inside a task')
  local res = F.pack_len(pcall(M.await, ...))
  if not res[1] and (res[2] == CANCELLED or task._closing) then
    error(CANCELLED, 0)
  end
  return unpack(res, 1, res.n)
end

function M.wrap(argc, fn)
  return function(...)
    return M.await(argc, fn, ...)
  end
end

function M.sleep(duration)
  M.await(function(cb)
    local timer = vim.uv.new_timer()
    if not timer then
      vim.schedule(cb)
      return nil
    end
    timer:start(duration, 0, function()
      close_handle(timer)
      cb()
    end)
    return timer
  end)
  M.await(vim.schedule)
end

function M.timeout(duration, task)
  local timed_out = false
  local timer = vim.uv.new_timer()
  if timer then
    timer:start(duration, 0, function()
      timed_out = true
      close_handle(timer)
      vim.schedule(function()
        task:close()
      end)
    end)
  end

  local res = F.pack_len(M.pawait(task))
  close_handle(timer)

  if timed_out then
    error('timeout', 0)
  end
  if not res[1] then
    error(res[2], 0)
  end
  return unpack(res, 2, res.n)
end

function M.semaphore(permits)
  permits = permits or 1
  local sem = {
    _permits = permits,
    _waiters = {},
  }

  function sem:acquire()
    if self._permits > 0 then
      self._permits = self._permits - 1
      return
    end
    M.await(function(cb)
      self._waiters[#self._waiters + 1] = cb
      return {
        close = function()
          for i = #self._waiters, 1, -1 do
            if self._waiters[i] == cb then
              table.remove(self._waiters, i)
              break
            end
          end
        end,
      }
    end)
  end

  function sem:release()
    local next_waiter = table.remove(self._waiters, 1)
    if next_waiter then
      next_waiter()
    else
      self._permits = self._permits + 1
    end
  end

  function sem:with(fn)
    self:acquire()
    local r = F.pack_len(pcall(fn))
    self:release()
    if not r[1] then
      error(r[2], 0)
    end
    return unpack(r, 2, r.n)
  end

  return sem
end

function M.iter(tasks)
  local remaining = #tasks
  local ready = {}
  local waiter = nil

  local function push(val)
    if waiter then
      local cb = waiter
      waiter = nil
      cb(val)
    else
      ready[#ready + 1] = val
    end
  end

  if remaining == 0 then
    ready[#ready + 1] = false
  else
    for _, t in ipairs(tasks) do
      t:on_complete(function()
        remaining = remaining - 1
        push(t)
        if remaining == 0 then
          push(false)
        end
      end)
    end
  end

  return function()
    if #ready > 0 then
      local val = table.remove(ready, 1)
      return val or nil
    end
    local val = M.await(function(cb)
      waiter = cb
      return {
        close = function()
          if waiter == cb then
            waiter = nil
          end
        end,
      }
    end)
    return val or nil
  end
end

function M.system(cmd, opts)
  local res = M.await(function(cb)
    local obj = vim.system(cmd, opts or {}, cb)
    return {
      close = function()
        pcall(obj.kill, obj, 15)
      end,
    }
  end)
  M.await(vim.schedule)
  return res
end

return M
