-- Mermaid drawn as text in a split by mermaid-ascii: no image protocol, so it works in any
-- terminal and inside tmux.
local M = {}
local buf, win

local function notify(msg, level)
	vim.notify(msg, level or vim.log.levels.INFO, { title = "review" })
end

-- The ```mermaid block around the cursor, or the whole buffer for a .mmd file.
local function source()
	local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
	if vim.bo.filetype == "mermaid" or vim.fn.expand("%:e") == "mmd" then
		return lines
	end
	local row = vim.api.nvim_win_get_cursor(0)[1]
	for i = row, 1, -1 do
		if lines[i]:match("^%s*```mermaid") then
			for j = i + 1, #lines do
				if lines[j]:match("^%s*```") then
					return j >= row and vim.list_slice(lines, i + 1, j - 1) or nil
				end
			end
			return nil
		end
	end
end

function M.show(file)
	if vim.fn.executable("mermaid-ascii") == 0 then
		return notify("mermaid-ascii is not on PATH: https://github.com/AlexanderGrooff/mermaid-ascii", vim.log.levels.WARN)
	end
	local lines = file and file ~= "" and vim.fn.readfile(vim.fn.expand(file)) or source()
	if not lines then
		return notify("no ```mermaid block at the cursor", vim.log.levels.WARN)
	end
	local tmp = vim.fn.tempname()
	vim.fn.writefile(lines, tmp)
	local r = vim.system({ "mermaid-ascii", "-f", tmp }, { text = true }):wait()
	vim.fn.delete(tmp)
	if r.code ~= 0 then
		return notify(vim.trim(r.stderr ~= "" and r.stderr or r.stdout), vim.log.levels.ERROR)
	end

	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		buf = vim.api.nvim_create_buf(false, true)
		vim.bo[buf].bufhidden = "hide"
		vim.api.nvim_buf_set_name(buf, "review://diagram")
	end
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(r.stdout, "\n", { trimempty = true }))
	vim.bo[buf].modifiable = false
	if not (win and vim.api.nvim_win_is_valid(win)) then
		win = vim.api.nvim_open_win(buf, false, { split = "right" })
		vim.wo[win].wrap = false
		vim.wo[win].number = false
		vim.wo[win].relativenumber = false
		vim.wo[win].signcolumn = "no"
	end
	vim.api.nvim_win_set_buf(win, buf)
end

return M
