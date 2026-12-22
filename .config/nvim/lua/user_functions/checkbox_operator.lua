local M = {}

-- True when the line is a list item that already carries a checkbox
local function has_checkbox(line)
  return line:match "^%s*[-*+]%s+%[.%]" or line:match "^%s*%d+[.)]%s+%[.%]"
end

-- operatorfunc: toggle existing Obsidian checkboxes on the lines the motion covered.
-- Other lines are skipped, because the plugin would turn them into new checkboxes.
function M.toggle()
  if not vim.b.obsidian_buffer then
    return
  end
  local first = vim.api.nvim_buf_get_mark(0, "[")[1]
  local last = vim.api.nvim_buf_get_mark(0, "]")[1]
  for i, line in ipairs(vim.api.nvim_buf_get_lines(0, first - 1, last, false)) do
    if has_checkbox(line) then
      local lnum = first + i - 1
      vim.cmd(("%d,%dObsidian toggle_checkbox"):format(lnum, lnum))
    end
  end
end

return M
