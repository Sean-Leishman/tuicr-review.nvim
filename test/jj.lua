-- Driven by jj.sh, once per repo kind.
local review = require("tuicr_review")
review.setup({ layout = "side" })
vim.notify = function() end
local failures = 0
local function check(ok, what)
	failures = failures + (ok and 0 or 1)
	io.stdout:write((ok and "ok   " or "FAIL ") .. what .. "\n")
end
local function wins()
	local l = vim.tbl_filter(function(w)
		return vim.api.nvim_win_get_config(w).relative == ""
	end, vim.api.nvim_tabpage_list_wins(0))
	table.sort(l, function(a, b)
		return vim.api.nvim_win_get_position(a)[2] < vim.api.nvim_win_get_position(b)[2]
	end)
	return l
end
local function winbar()
	local w = wins()
	return w[3] and vim.wo[w[3]].winbar or ""
end
local root = vim.fn.getcwd()

local ok, err = pcall(function()
	vim.cmd("Review main")
	check(winbar():find("all 2 commits", 1, true) ~= nil, ":Review main shows the two jj commits")
	review.close()
	local git = require("tuicr_review.git")
	local head = git.head(root)
	check(git.rev(root, "HEAD") == head and git.rev(root, "HEAD~1") ~= nil, "git's HEAD names resolve")
	check(git.rev(root, "origin/main") == git.rev(root, "main@origin"), "origin/main resolves as jj's main@origin")
	vim.fn.writefile({ "x1", "x2", "x30", "x4", "x5", "x6", "x70", "x8", "x9", "x10", "x11" }, root .. "/f.txt")
	vim.cmd("Review")
	check(winbar():find("uncommitted changes", 1, true) ~= nil, "edits in @ review as uncommitted changes")
	review.close()
	vim.cmd("Review main")
	check(winbar():find("2 commits + uncommitted", 1, true) ~= nil, "commits and uncommitted work together")
	vim.api.nvim_set_current_win(wins()[3])
	vim.api.nvim_feedkeys(")", "x", false)
	check(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(wins()[3])):find("/review/worktrees/", 1, true) ~= nil, ") shows one commit from a worktree")
	vim.api.nvim_feedkeys("(", "x", false)
	vim.fn.writefile({ "new" }, root .. "/g.txt")
	check(vim.wait(8000, function()
		return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(wins()[1]), 0, -1, false), "\n"):find("g.txt", 1, true) ~= nil
	end, 200), "a new file shows up by itself")
	review.close()
	vim.system({ "jj", "restore" }, { cwd = root }):wait()
	vim.fn.delete(root .. "/g.txt")
	vim.cmd("Review !7")
	check(require("tuicr_review.git").head(root) == vim.env.MR_HEAD and #wins() == 3, ":Review !7 checks the MR out with jj and opens it")
	review.close()
end)
if not ok then
	failures = failures + 1
	io.stdout:write("ERROR " .. tostring(err) .. "\n")
end
vim.cmd(failures == 0 and "qa!" or "cq!")
