# pack-helper.nvim

A simple, native-only companion UI and config helper for Neovim 0.12+'s built-in `vim.pack` package manager.

> **Note:** This plugin (code and documentation) was AI-generated based on interactive design requirements. Use and modify freely—see [LICENSE](LICENSE).

## Features

- **Floating dashboard**: Browse installed, outdated, disabled, and orphaned plugins with tabs, search, expandable details, and a responsive layout for narrow terminals.
- **Async update checks**: Fetch remotes in the background via `git` (using native `vim.async` + `Progress` events on Neovim 0.13+, with a built-in coroutine fallback on 0.12), respect semver ranges (`vim.version.range`), preview pending commits, and apply updates with native `vim.pack.update()`.
- **Add plugins by prompt**: Enter `owner/repo`, `owner/repo@version` (e.g. `saghen/blink.cmp@1.*`), or a full Git URL. Checks for duplicates first, installs immediately, resolves missing `pkg.json` (packspec) dependencies, and updates your config.
- **Packspec (`pkg.json`) aware**: Shows plugin descriptions, dependencies, reverse dependencies (`Required by`), and Neovim engine compatibility in the dashboard, lets you install missing dependencies with `i`, and warns before disabling or deleting a plugin that active plugins depend on.
- **Flexible config layout**: Works with either one file per plugin (`plugin/*.lua`, default) or a single file (`lua/plugins.lua`) in `append`, `prepend`, or `alphabetical` order.
- **Disable, delete, and clean**: Rename single-plugin files (`foo.lua` ↔ `foo.lua.disabled`), comment/uncomment shared entries, choose what happens to config on delete, and clean up orphaned plugins.

## Requirements

- Neovim >= 0.12 (with `vim.pack` and bundled Lua treesitter parser)
- `git`

## Installation

### Using `vim.pack`

```lua
vim.pack.add { 'https://github.com/bwot/pack-helper.nvim' }

require('pack_helper').setup()
```

## Keymaps

`pack-helper.nvim` does not set any global keymaps for you. Add whichever mappings you like in your config (for example inside `plugin/pack-helper.lua` or `lua/keymaps.lua`):

```lua
local pack_helper = require 'pack_helper'
local map = vim.keymap.set

map('n', '<leader>pp', pack_helper.open, { desc = 'Open PackHelper dashboard' })
map('n', '<leader>pa', function()
  pack_helper.add()
end, { desc = 'Add plugin' })
map('n', '<leader>pc', function()
  pack_helper.check { force = true }
end, { desc = 'Check plugin updates' })
map('n', '<leader>pu', function()
  pack_helper.update()
end, { desc = 'Update plugins' })
map('n', '<leader>pd', function()
  pack_helper.delete()
end, { desc = 'Delete plugin' })
map('n', '<leader>px', function()
  pack_helper.toggle_disabled()
end, { desc = 'Disable/enable plugin' })
map('n', '<leader>pC', pack_helper.clean, { desc = 'Clean orphaned plugins' })
```

> **Tip:** Wrapping calls like `pack_helper.add()` or `pack_helper.delete()` in `function() ... end` keeps them interactive (with no arguments, they open a floating prompt).

If you use `which-key.nvim`, you can label the `<leader>p` prefix:

```lua
require('which-key').add {
  { '<leader>p', group = 'Packages' },
}
```

## Commands

| Command | Action |
| :--- | :--- |
| `:PackHelper` or `:PackHelper ui` | Open the floating dashboard |
| `:PackHelper add [repo]` | Prompt for (or immediately add) a plugin |
| `:PackHelper check[!]` | Run async update check (`!` bypasses check interval) |
| `:PackHelper update[!] [names...]` | Update specified or all plugins via `vim.pack.update()` (applies immediately by default via `updates.confirm = false`; skips confirmed up-to-date plugins unless `!` is passed to bypass the up-to-date guard) |
| `:PackHelper delete [name]` | Delete a plugin (and optionally its config) |
| `:PackHelper disable [name]` | Disable a plugin's config |
| `:PackHelper enable [name]` | Re-enable a disabled plugin's config |
| `:PackHelper toggle [name]` | Toggle a plugin between enabled and disabled |
| `:PackHelper clean` | Remove orphaned plugins from disk |

## Dashboard Keys

| Key | Action |
| :--- | :--- |
| `a` | Add a plugin |
| `i` | Install/enable missing `pkg.json` dependencies for plugin under cursor |
| `c` | Check for updates asynchronously |
| `u` | Update plugin under cursor (skips confirmed up-to-date plugins) |
| `U` | Update all outdated plugins (or unchecked plugins if none are outdated) |
| `x` | Disable / enable plugin under cursor |
| `d` | Delete plugin under cursor |
| `C` | Clean orphaned plugins |
| `<Tab>` / `K` | Expand / collapse details and pending commits |
| `e` / `<CR>` | Open plugin's config file at its `vim.pack.add` line |
| `gx` | Open plugin repository URL in browser |
| `/` | Filter plugins by name, URL, or config file |
| `1`–`4` / `[` `]` | Switch filter tabs (`All`, `Outdated`, `Disabled`, `Orphaned`) |
| `r` | Refresh list |
| `?` | Toggle extended key hint footer |
| `q` / `<Esc>` | Clear search filter or close dashboard |

## Configuration

### Option 1: One file per plugin (default)

Creates files like `plugin/gitsigns.lua` (strips `.nvim` / `.lua` from the filename automatically):

```lua
require('pack_helper').setup {
  config = {
    mode = 'dir',
    dir = vim.fn.stdpath 'config' .. '/plugin',
  },
}
```

### Option 2: Single plugins file

Manages all specs in one file (for example `lua/plugins.lua`) in `append`, `prepend`, or `alphabetical` order:

```lua
require('pack_helper').setup {
  config = {
    mode = 'file',
    file = vim.fn.stdpath 'config' .. '/lua/plugins.lua',
    order = 'alphabetical', -- 'append' | 'prepend' | 'alphabetical'
  },
}
```

<details>
<summary>All default options</summary>

```lua
require('pack_helper').setup {
  config = {
    mode = 'dir', -- 'dir' | 'file'
    dir = vim.fn.stdpath 'config' .. '/plugin',
    file = vim.fn.stdpath 'config' .. '/lua/plugins.lua',
    order = 'append', -- for mode = 'file': 'append' | 'prepend' | 'alphabetical'
    single_file_style = 'auto', -- 'auto' | 'table' | 'blocks'
    extra_scan_paths = {}, -- extra files or dirs to scan for vim.pack.add calls
    filename = nil, -- optional fun(spec): string
    template = nil, -- optional fun(spec): string
  },
  default_host = 'https://github.com/', -- used for `owner/repo` shorthand
  install_on_add = true, -- install immediately via vim.pack.add()
  install_dependencies = 'ask', -- 'ask' | 'auto' | 'ignore' for pkg.json dependencies
  open_config_on_add = true, -- open the config file after adding
  delete_action = 'ask', -- 'ask' | 'delete' | 'disable'
  updates = {
    confirm = false, -- apply updates immediately (set true to use vim.pack's :w confirmation buffer)
    check_on_startup = false, -- set true to check async on VimEnter
    check_interval = 86400, -- throttle seconds for startup checks (24h)
    notify = true, -- show notification when checks finish
    concurrency = 8, -- parallel git fetch jobs
    timeout = 30000, -- per-plugin check timeout in ms (0 to disable)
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
```

</details>

## Lualine Integration (Optional)

Show a statusline badge (`⟳ pack` while checking, `↑ N` when updates are available, and hidden when up to date):

```lua
local function pack_updates()
  local ok, ph = pcall(require, 'pack_helper')
  return ok and ph.status() or ''
end

-- Refresh lualine automatically when a background check finishes
vim.api.nvim_create_autocmd('User', {
  group = vim.api.nvim_create_augroup('UserLualinePackHelper', { clear = true }),
  pattern = 'PackHelperUpdateCheckDone',
  callback = function()
    vim.schedule(function()
      require('lualine').refresh { place = { 'statusline' } }
    end)
  end,
})

require('lualine').setup {
  sections = {
    lualine_x = { pack_updates, 'filetype' },
  },
}
```

## Health Check & Help

- Run `:checkhealth pack_helper` to verify Neovim version, `git`, Lua treesitter, and config paths.
- Run `:help pack-helper` for the built-in Vim help page.

## License

Released into the public domain under [The Unlicense](LICENSE).
