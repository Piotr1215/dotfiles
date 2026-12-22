-- Check if file is in Obsidian/docs repos
local function is_docs_repo()
  local path = vim.fn.expand "%:p:h"
  local norm_path = vim.fn.substitute(path, "/$", "", "")
  return vim.fn.match(norm_path, "^/home/decoder/dev/obsidian") ~= -1
    or vim.fn.match(norm_path, "^/home/decoder/loft/vcluster-docs") ~= -1
end

vim.keymap.set(
  "v",
  "<C-k>",
  ':lua require("user_functions.utils").bracket_link()<CR>',
  { noremap = true, silent = true, buffer = true }
)

-- Image paste target for <leader>pi. mdip writes the PNG under g:mdip_imgdir but
-- builds the inserted link from the separate g:mdip_imgdir_intext, and reads both
-- at call time, so choose them per buffer. Inside a git repo the image belongs
-- next to the doc: it travels with the repo and the relative link resolves. Loose
-- markdown outside a repo still goes to ~/Pictures/Screenshots, linked absolutely
-- so it resolves from wherever the file lives.
local screenshots_dir = vim.fn.expand "~/Pictures/Screenshots"

local function paste_image()
  local dir = vim.fn.expand "%:p:h"
  if dir == "" then
    dir = vim.fn.getcwd()
  end

  if vim.fs.find(".git", { path = dir, upward = true })[1] then
    -- mdip takes its relative branch only when g:mdip_imgdir_absolute does not
    -- exist at all (it tests exists(), not the value), so unlet it.
    vim.g.mdip_imgdir_absolute = nil
    vim.g.mdip_imgdir = "img"
    vim.g.mdip_imgdir_intext = "img"
  else
    vim.g.mdip_imgdir_absolute = 1
    vim.g.mdip_imgdir = screenshots_dir
    vim.g.mdip_imgdir_intext = screenshots_dir
  end

  vim.fn["mdip#MarkdownClipboardImage"]()
end

-- Jump to the next or previous ATX heading ("#" lines), skipping "#" lines
-- inside fenced code blocks. Replaces nvim-markdown's header motion, whose
-- setext regex stalled on plain paragraphs. flags: "W" forward, "bW" back.
local function jump_header(flags)
  local in_fence = function(lnum)
    local fences = 0
    for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, lnum - 1, false)) do
      if l:match "^%s*```" or l:match "^%s*~~~" then
        fences = fences + 1
      end
    end
    return fences % 2 == 1
  end
  local start = vim.api.nvim_win_get_cursor(0)
  while true do
    local lnum = vim.fn.search([[^#\{1,6}\s]], flags)
    if lnum == 0 then
      vim.api.nvim_win_set_cursor(0, start)
      return
    end
    if not in_fence(lnum) then
      return
    end
  end
end

-- markdown.nvim settings
local markdown_settings = {
  no_default_key_mappings = 1,
  folding_disabled = 0,
  folding_style_pythonic = 1,
  folding_level = 2,
  toc_autofit = 1,
  conceal = 0,
  conceal_code_blocks = 0,
  no_extensions_in_markdown = 1,
  autowrite = 1,
  follow_anchor = 1,
  auto_insert_bullets = 0,
  new_list_item_indent = 0,
}

for key, value in pairs(markdown_settings) do
  vim.g["vim_markdown_" .. key] = value
end

-- markdown-preview settings
vim.g.mkdp_browser = "/usr/local/bin/librewolf"
vim.g.mkdp_echo_preview_url = 0

-- Setup completion
local cmp = require "cmp"
cmp.setup.buffer {
  sources = {
    { name = "luasnip", priority = 90 },
    { name = "projects" },
    { name = "spell" },
    {
      name = "buffer",
      option = {
        get_bufnrs = function()
          local bufs = {}
          for _, win in ipairs(vim.api.nvim_list_wins()) do
            bufs[vim.api.nvim_win_get_buf(win)] = true
          end
          return vim.tbl_keys(bufs)
        end,
      },
    },
    { name = "path" },
  },
  experimental = { ghost_text = false },
}

-- FileType autocmd for markdown files
vim.api.nvim_create_autocmd("FileType", {
  pattern = { "markdown", "mdx", "mdown", "mkd", "mkdn", "mdwn" },
  callback = function()
    -- Local settings
    vim.opt_local.conceallevel = 0
    vim.bo.textwidth = is_docs_repo() and 80 or 175
    -- Keep textwidth for manual `gq` reflow, but never auto-insert hard line
    -- breaks while typing (drop 't' = auto-wrap text, 'a' = auto-format paras).
    vim.opt_local.formatoptions:remove { "t", "a" }
    -- Long lines wrap on word boundaries, and a wrapped list item hangs under its text.
    vim.opt_local.linebreak = true
    vim.opt_local.breakindent = true
    vim.opt_local.breakindentopt = "list:-1"
    vim.opt_local.spell = true
    vim.opt_local.spelllang = "en_us"
    vim.opt_local.expandtab = true
    vim.opt_local.shiftwidth = 4
    vim.opt_local.softtabstop = 4
    vim.opt_local.autoindent = true

    -- Arrow abbreviations
    local arrows = { [">>"] = "→", ["<<"] = "←", ["^^"] = "↑", ["VV"] = "↓" }
    for key, val in pairs(arrows) do
      vim.cmd(string.format("iabbrev %s %s", key, val))
    end

    -- Handle code blocks

    -- BoldMe function for making selected text bold
    local function BoldMe()
      -- Get visual selection coordinates
      local start_pos = vim.fn.getpos "'<"
      local end_pos = vim.fn.getpos "'>"

      -- Get selected text
      local lines = vim.fn.getline(start_pos[2], end_pos[2])
      if #lines == 0 then
        return
      end

      if #lines == 1 then
        -- Single line selection
        local line = lines[1]
        local selected_text = string.sub(line, start_pos[3], end_pos[3])
        local new_text = "**" .. selected_text .. "**"
        local new_line = string.sub(line, 1, start_pos[3] - 1) .. new_text .. string.sub(line, end_pos[3] + 1)
        vim.fn.setline(start_pos[2], new_line)
      else
        -- Multi-line selection
        lines[1] = string.sub(lines[1], start_pos[3])
        lines[#lines] = string.sub(lines[#lines], 1, end_pos[3])
        local selected_text = table.concat(lines, "\n")
        local new_text = "**" .. selected_text .. "**"

        -- Replace the selection
        vim.cmd("normal! `<v`>c" .. new_text)
      end
    end

    -- Set keymaps
    local function set_keymaps()
      local maps = {
        {
          "n",
          "]]",
          function()
            jump_header "W"
          end,
        },
        {
          "n",
          "[[",
          function()
            jump_header "bW"
          end,
        },
        { "n", "]c", "]c", { noremap = true } },
        { "n", "<leader>mp", ":MarkdownPreview<CR>:silent !bash -c 'wmctrl -a Librewolf'<CR>" },
        { "n", "<leader>mr", require("markdown_reader").toggle },
        { "n", "<leader>mo", require("markdown_reader").pick_links },
        { "n", "<leader>mh", require("markdown_reader").pick_headings },
        { "n", "<leader>pi", paste_image },
        { "n", "ctd", "4wvg$y" },
        { "v", "<leader>hi", ":HeaderIncrease<CR>" },
        { "v", "<Leader>b", BoldMe, {} },
        { "x", "<Leader>b", BoldMe, {} },
        { "v", ",wl", [[c[<c-r>"]()<esc>]], { noremap = false } },
      }

      for _, map in ipairs(maps) do
        vim.keymap.set(map[1], map[2], map[3], vim.tbl_extend("force", { buffer = 0, silent = true }, map[4] or {}))
      end

      -- Code block text objects are now defined globally in codeblock_textobj.lua
      -- No need for markdown-specific version
    end

    pcall(function()
      vim.keymap.del("n", "]c", { buffer = 0 })
    end)
    set_keymaps()

    -- Obsidian keymaps are now handled by obsidian.nvim plugin config
    -- gf - follow note links (configured in plugins-setup.lua)
    -- <CR> - smart action: follow link or toggle checkbox (obsidian.nvim default, normal mode only)
    -- Visual <CR> toggles every checkbox in the selection, e.g. vip<CR>
    vim.keymap.set("x", "<CR>", function()
      return vim.b.obsidian_buffer and ":Obsidian toggle_checkbox<CR>" or "<CR>"
    end, { buffer = true, expr = true, silent = true, desc = "Toggle checkboxes in selection" })

    -- cx{motion} - checkbox operator: cxip toggles the paragraph, cxx the line, . repeats
    local function checkbox_operator(motion)
      return function()
        vim.o.operatorfunc = "v:lua.require'user_functions.checkbox_operator'.toggle"
        return "g@" .. motion
      end
    end
    vim.keymap.set(
      "n",
      "cx",
      checkbox_operator "",
      { buffer = true, expr = true, desc = "Toggle checkboxes over motion" }
    )
    vim.keymap.set("n", "cxx", checkbox_operator "_", { buffer = true, expr = true, desc = "Toggle checkbox on line" })

    -- GitHub gist creation from visual selection
    vim.keymap.set("v", "<leader>cg", ":CreateGist<CR>", { buffer = true, desc = "Create GitHub gist from selection" })
  end,
})
