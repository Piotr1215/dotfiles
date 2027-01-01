-- Tab and Shift-Tab walk the fields of the ms team form, as in any old form. Loaded by __ms_team.py.
local buf = vim.api.nvim_get_current_buf()
local names = { task = true, where = true, goal = true, team = true, start = true, answer = true }

-- Lines that start a field.
local function fields()
  local found = {}
  for n, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if names[line:match("^(%l+):") or ""] then
      found[#found + 1] = n
    end
  end
  return found
end

-- Put the cursor behind the value of the next (1) or previous (-1) field and type on.
local function jump(step)
  local found, row, at = fields(), vim.api.nvim_win_get_cursor(0)[1], 0
  if #found == 0 then
    return
  end
  for i, n in ipairs(found) do
    if n <= row then
      at = i
    end
  end
  local to = at == 0 and (step > 0 and 1 or #found) or (at - 1 + step) % #found + 1
  local last = (found[to + 1] or vim.api.nvim_buf_line_count(buf) + 1) - 1
  while last > found[to] and vim.fn.getline(last):match("^%s*$") do
    last = last - 1
  end
  local line = vim.fn.getline(last)
  if line:match("^%l+:$") then
    vim.fn.setline(last, line .. " ")
  end
  vim.api.nvim_win_set_cursor(0, { last, 0 })
  vim.cmd("startinsert!")
end

local function map()
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  for key, step in pairs({ ["<Tab>"] = 1, ["<S-Tab>"] = -1 }) do
    vim.keymap.set({ "i", "n", "s" }, key, function()
      jump(step)
    end, { buffer = buf, desc = "ms team: next or previous field" })
  end
end

map()
-- Completion plugins map Tab for the buffer when insert mode starts, so the form takes it back after them.
vim.api.nvim_create_autocmd("InsertEnter", {
  buffer = buf,
  callback = function()
    vim.schedule(map)
  end,
})
