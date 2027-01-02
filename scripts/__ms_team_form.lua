-- The ms team form: Tab and Shift-Tab walk its fields, as in any old form, and Ctrl+V pastes text or a screenshot.
-- Loaded by __ms_team.py.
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

-- A line that __ms_team.py would read as the start of a field, or as one that was escaped.
local function starts(line)
  return names[line:match("^\\*(%l+):") or ""]
end

local function warn(text)
  vim.notify("ms team: " .. text, vim.log.levels.WARN)
end

-- Where a paste goes: row and byte column, both from 0. A selection makes room for it.
local function place()
  local mode, row, col = vim.fn.mode(), vim.fn.line("."), vim.fn.col(".")
  if mode:match("^[vV\22]") then
    local from = vim.fn.getpos("v")
    if from[2] < row or from[2] == row and from[3] < col then
      row, col = from[2], from[3]
    end
    vim.cmd('normal! "_c')
    return row - 1, mode == "V" and 0 or math.min(col - 1, #vim.fn.getline(row))
  end
  local under = mode:match("^i") and "" or vim.fn.matchstr(vim.fn.getline(row), ".", col - 1)
  return row - 1, col - 1 + #under
end

-- Put lines into the field at the cursor. A line that now starts like a field gets a backslash, which __ms_team.py
-- takes off again. Above the fields and in start a paste would never reach the request, so there it is refused.
local function put(lines)
  local row, col = place()
  local line, name = vim.fn.getline(row + 1), nil
  for _, n in ipairs(fields()) do
    name = n <= row + 1 and vim.fn.getline(n):match("^%l+") or name
  end
  if not name or name == "start" then
    return warn("paste into a field above start")
  end
  local label = names[line:match("^(%l+):") or ""] and line:match("^%l+: ?")
  if label then
    line = label:match(" $") and line or label .. " " .. line:sub(#label + 1)
    col = math.max(col, #line:match("^%l+: "))
  end
  local head, tail, out = line:sub(1, col), line:sub(col + 1), vim.list_extend({}, lines)
  out[1] = head .. out[1]
  out[#out] = out[#out] .. tail
  for n, new in ipairs(out) do
    if starts(new) and new ~= line and not (n == 1 and starts(head)) then
      out[n] = "\\" .. new
    end
  end
  vim.api.nvim_buf_set_lines(buf, row, row + 1, false, out)
  vim.api.nvim_win_set_cursor(0, { row + #out, #out[#out] - #tail })
end

-- What the clipboard holds as this type, or nil.
local function clipboard(kind)
  local ok, done = pcall(function()
    return vim.system({ "xclip", "-selection", "clipboard", "-o", "-t", kind }, { timeout = 2000 }):wait()
  end)
  return ok and done.code == 0 and done.stdout ~= "" and done.stdout or nil
end

-- True when the clipboard says that it holds this type. xclip as its owner answers any request with what it has.
local function offers(kind)
  return vim.list_contains(vim.split(clipboard("TARGETS") or "", "\n"), kind)
end

-- Save the screenshot on the clipboard and put its path on a line of its own. False when there is none.
local function picture()
  local png = offers("image/png") and clipboard("image/png")
  if not png then
    return false
  end
  local dir = vim.env.MS_TEAM_IMAGES
  vim.fn.mkdir(dir, "p", "0700")
  local file = ("%s/%s-%03d.png"):format(dir, os.date("%Y%m%d-%H%M%S"), vim.uv.hrtime() / 1e6 % 1000)
  local out = assert(io.open(file, "wb"))
  assert(out:write(png))
  assert(out:close())
  local line = "Image (open it to see it): " .. file
  put({ "", line, "" })
  return true
end

-- Ctrl+V. Text wins over a picture: a copied table cell offers both.
local function paste()
  local text = offers("UTF8_STRING") and clipboard("UTF8_STRING")
  if text then
    put(vim.split(text:gsub("\r\n?", "\n"), "\n"))
  elseif not picture() then
    warn("no text and no screenshot on the clipboard")
  end
end

-- The terminal's own paste keys end here too. Long text comes in chunks, and a screenshot as an empty paste
-- or as the bytes of the PNG.
local insert, chunks = vim.paste, {}
vim.paste = function(lines, phase)
  if vim.api.nvim_get_current_buf() ~= buf or vim.fn.mode():match("^[ct]") then
    return insert(lines, phase)
  end
  if phase < 2 then
    chunks = { "" }
  end
  chunks[#chunks] = chunks[#chunks] .. (lines[1] or "")
  vim.list_extend(chunks, lines, 2)
  if phase == -1 or phase == 3 then
    local odd = #chunks == 1 and chunks[1] == "" or chunks[1]:match("^%W*PNG\r?$")
    if not (odd and picture()) then
      put(chunks)
    end
  end
  return true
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
  vim.keymap.set({ "i", "n", "x" }, "<C-v>", paste, { buffer = buf, desc = "ms team: paste text or a screenshot" })
end

map()
-- Completion plugins map keys for the buffer when insert mode starts, so the form takes its own back after them.
vim.api.nvim_create_autocmd("InsertEnter", {
  buffer = buf,
  callback = function()
    vim.schedule(map)
  end,
})
