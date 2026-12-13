-- Driven by github.sh. The GitHub side as a user meets it: PR #1 opened, its threads drawn,
-- replies, reactions and a review published, checked against the requests sent to (fake) gh.
local function run()
local review = require("tuicr_review")
review.setup({ layout = "side" })
local ns = vim.api.nvim_get_namespaces().tuicr_review
local repo = vim.fn.getcwd()
local failures = 0

local function say(line)
	io.stdout:write(line .. "\n")
end

local function check(ok, what)
	if not ok then
		failures = failures + 1
	end
	say((ok and "ok   " or "FAIL ") .. what)
end

local function wait(cond, what)
	check(vim.wait(5000, cond, 50), what)
end

local function wins()
	local list = vim.api.nvim_tabpage_list_wins(0)
	list = vim.tbl_filter(function(w)
		return vim.api.nvim_win_get_config(w).relative == ""
	end, list)
	table.sort(list, function(a, b)
		return vim.api.nvim_win_get_position(a)[2] < vim.api.nvim_win_get_position(b)[2]
	end)
	return { panel = list[1], old = list[2], new = list[3] }
end

local function panel_text()
	return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(wins().panel), 0, -1, false), "\n")
end

local function virt_text(buf)
	local out = {}
	for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
		for _, l in ipairs(m[4].virt_lines or {}) do
			local s = ""
			for _, ch in ipairs(l) do
				s = s .. ch[1]
			end
			table.insert(out, s)
		end
	end
	return table.concat(out, "\n")
end

-- Type a comment into the comment box that the last action opened.
local function type_comment(text)
	vim.api.nvim_buf_set_lines(0, 0, -1, false, { text })
	vim.cmd("stopinsert")
	vim.cmd("write")
end

-- ;a on the review note's row in the panel: it is for the PR then, not the agent.
local function for_github(text)
	vim.api.nvim_set_current_win(wins().panel)
	for r, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
		if l:find("(you): " .. text:sub(1, 4), 1, true) then
			vim.api.nvim_win_set_cursor(0, { r, 0 })
		end
	end
	vim.api.nvim_feedkeys(";a", "x", false)
	vim.api.nvim_set_current_win(wins().new)
end

local function log()
	return table.concat(vim.fn.readfile(vim.env.GH_LOG), "\n")
end

local function count(needle)
	return select(2, log():gsub(needle, ""))
end

-- The last logged call containing `needle`.
local function last(needle)
	local found
	for _, l in ipairs(vim.fn.readfile(vim.env.GH_LOG)) do
		if l:find(needle, 1, true) then
			found = l
		end
	end
	return found or ""
end

local held_path = vim.fn.stdpath("data") .. "/review/github-held.json"
local function held()
	return table.concat(vim.fn.readfile(held_path), "\n")
end

-- Pickers choose the entry containing `pick`.
local pick
local function choose(items, opts, cb)
	for _, item in ipairs(items) do
		if (opts.format_item or tostring)(item):find(pick, 1, true) then
			return cb(item)
		end
	end
	cb(nil)
end
vim.ui.select = choose
vim.fn.confirm = function()
	return 1
end

local function open_pr()
	vim.cmd("Review #1")
	local w = wins()
	vim.api.nvim_set_current_win(w.new)
	local buf = vim.api.nvim_win_get_buf(w.new)
	wait(function()
		return virt_text(buf):find("Why 5?", 1, true) ~= nil
	end, "the review thread is drawn")
	return w, buf
end

------------------------------------------------------------------------------ open, threads

local w, fbuf = open_pr()
local head = vim.trim(vim.system({ "git", "-C", repo, "rev-parse", "HEAD" }):wait().stdout)
check(head == vim.env.PR_HEAD and vim.api.nvim_buf_get_name(fbuf) == repo .. "/f.lua", ":Review #1 opens on the PR head")
check(panel_text():find("MR #1", 1, true) and panel_text():find("open #1 in GitHub", 1, true), "the panel names PR #1 and links to it")
local row
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(fbuf, ns, 0, -1, { details = true })) do
	for _, l in ipairs(m[4].virt_lines or {}) do
		for _, ch in ipairs(l) do
			if tostring(ch[1]):find("Why 5?", 1, true) then
				row = m[2] + 1
			end
		end
	end
end
check(row == 6, "the thread sits on line 6")
check(panel_text():find("General.-Looks good overall") ~= nil, "the conversation comment is in the panel's General section")

------------------------------------------------------------------------------ reply, resolve, react

vim.api.nvim_win_set_cursor(0, { 6, 0 })
vim.api.nvim_feedkeys("a", "x", false)
type_comment("Because.")
wait(function()
	local l = last("addPullRequestReviewThreadReply")
	return l:find('"t":"T1"', 1, true) and l:find("Because.", 1, true)
end, "a replies in thread T1")
vim.api.nvim_feedkeys("x", "x", false)
wait(function()
	return last("resolveReviewThread"):find('"t":"T1"', 1, true) ~= nil
end, "x resolves it")
pick = "tada"
vim.api.nvim_feedkeys(";r", "x", false)
wait(function()
	return log():find('POST repos/o/r/pulls/comments/201/reactions {"content":"hooray"}', 1, true) ~= nil
end, ";r tada posts hooray on comment 201")

------------------------------------------------------------------------------ publish

vim.api.nvim_win_set_cursor(0, { 5, 0 })
vim.api.nvim_feedkeys("gc", "x", false)
type_comment("x5 on GitHub")
wait(function()
	return virt_text(fbuf):find("x5 on GitHub", 1, true) ~= nil
end, "a line comment")
vim.api.nvim_feedkeys(";c", "x", false)
type_comment("overall note")
wait(function()
	return panel_text():find("overall note", 1, true) ~= nil
end, "a review note")
for_github("overall note")
review.publish()
local thread = last("addPullRequestReviewThread(")
check(thread:find("x5 on GitHub", 1, true) and thread:find('"side":"RIGHT"', 1, true) and thread:find('"line":5', 1, true),
	"publish adds a review thread on RIGHT line 5")
check(last("submitPullRequestReview"):find("overall note", 1, true) ~= nil, "and submits the review with the note as its body")
local threads_n, submits = count("addPullRequestReviewThread%("), count("submitPullRequestReview")
review.publish()
check(count("addPullRequestReviewThread%(") == threads_n and count("submitPullRequestReview") == submits, "publishing again posts nothing new")

------------------------------------------------------------------------------ held review body

vim.fn.writefile({}, vim.env.GH_STATE .. "/fail-submit")
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_feedkeys(";c", "x", false)
type_comment("held note")
wait(function()
	return panel_text():find("held note", 1, true) ~= nil
end, "another review note")
for_github("held note")
submits = count("submitPullRequestReview")
review.publish()
check(count("submitPullRequestReview") == submits + 1 and held():find("held note", 1, true) ~= nil, "a failed submit keeps the note held on disk")
-- A fresh plugin, as after restarting nvim: only the disk remembers the held note.
review.close()
for name in pairs(package.loaded) do
	if name:find("^tuicr_review") then
		package.loaded[name] = nil
	end
end
review = require("tuicr_review")
review.setup({ layout = "side" })
w, fbuf = open_pr()
vim.api.nvim_set_current_win(w.panel)
vim.fn.search("held note")
vim.api.nvim_feedkeys("\r", "x", false)
vim.api.nvim_feedkeys("i", "x", false)
check(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") == "held note", "i opens the held note for editing")
type_comment("held note, edited")
wait(function()
	return held():find("held note, edited", 1, true) ~= nil
end, "the edit changes the held text")
vim.api.nvim_feedkeys("q", "x", false)
os.remove(vim.env.GH_STATE .. "/fail-submit")
review.publish()
check(count("submitPullRequestReview") == submits + 2 and last("submitPullRequestReview"):find("held note, edited", 1, true) ~= nil,
	"publishing again submits the edited note")
check(not held():find("held note", 1, true), "and it is no longer held")

------------------------------------------------------------------------------ versions, send

vim.api.nvim_set_current_win(wins().new)
local listed = {}
vim.ui.select = function(items, opts, cb)
	for _, item in ipairs(items) do
		table.insert(listed, (opts.format_item or tostring)(item))
	end
	cb(nil)
end
vim.api.nvim_feedkeys(";v", "x", false)
vim.ui.select = choose
check(vim.iter(listed):any(function(s)
	return s:find("MR v", 1, true) and s:find(vim.env.PR_FIRST:sub(1, 8), 1, true)
end), ";v lists a PR version")
vim.env.TMUX = nil -- so sending copies instead of pasting into a tmux pane
local clip = {}
vim.g.clipboard = {
	name = "test",
	copy = { ["+"] = function(lines) clip = lines end, ["*"] = function(lines) clip = lines end },
	paste = { ["+"] = function() return clip end, ["*"] = function() return clip end },
}
vim.api.nvim_win_set_cursor(0, { 6, 0 })
vim.api.nvim_feedkeys(";s", "x", false)
local sent = vim.fn.getreg("+")
check(sent:find("A thread on GitHub #1", 1, true) and sent:find("Why 5?", 1, true), ";s on the GitHub thread sends it as context")

review.close()
say(failures == 0 and "all passed" or (failures .. " failed"))
return failures
end

local ok, failures = xpcall(run, debug.traceback)
if not ok then
	io.stdout:write("ERROR " .. failures .. "\n")
end
vim.cmd((ok and failures == 0) and "qa!" or "cq!")
