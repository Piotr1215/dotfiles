local M = {}

-- operatorfunc: toggle Obsidian checkboxes on every line the motion covered
function M.toggle()
  if not vim.b.obsidian_buffer then
    return
  end
  local first = vim.api.nvim_buf_get_mark(0, "[")[1]
  local last = vim.api.nvim_buf_get_mark(0, "]")[1]
  vim.cmd(("%d,%dObsidian toggle_checkbox"):format(first, last))
end

return M
