-- Driven by smoke.sh. Checks what a user would see: windows, panel text, virtual lines,
-- the session file tuicr reads, and the requests sent to (fake) GitLab.
local function run()
local review = require("tuicr_review")
review.setup({ layout = "side" }) -- the stacked view has its own checks at the end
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

local function virt_rows(buf)
	local n = 0
	for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
		n = n + #(m[4].virt_lines or {})
	end
	return n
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

local function session_file()
	local dir = vim.fn.stdpath("data") .. "/review/sessions"
	return vim.tbl_filter(function(p)
		return not p:find("%.gitlab%.json$")
	end, vim.fn.glob(dir .. "/*.json", false, true))[1]
end

local function session_json()
	local f = io.open(session_file())
	local s = vim.json.decode(f:read("*a"), { luanil = { object = true, array = true } })
	f:close()
	return s
end

-- Type a comment into the comment box that the last action opened.
local function type_comment(text)
	vim.api.nvim_buf_set_lines(0, 0, -1, false, { text })
	vim.cmd("stopinsert")
	vim.cmd("write")
end

local function tuicr(args)
	local r = vim.system(vim.list_extend({ "tuicr", "review" }, args), { text = true }):wait()
	return r.code == 0, r.stdout .. r.stderr
end

-- Rows the windows take from the top down to the end of the file, virtual lines included.
local function height(win)
	local buf = vim.api.nvim_win_get_buf(win)
	return vim.api.nvim_win_text_height(win, { start_row = 0, end_row = vim.api.nvim_buf_line_count(buf) - 1 }).all
end

------------------------------------------------------------------------------ open

vim.cmd("Review main")
local w = wins()
check(w.panel and w.old and w.new, "review opens three windows")
check(panel_text():find("Commits 2", 1, true) ~= nil, "panel lists the two commits")
check(panel_text():find("Files 0/2 reviewed", 1, true) ~= nil, "panel lists the files")
local width_old, width_new = vim.api.nvim_win_get_width(w.old), vim.api.nvim_win_get_width(w.new)
check(math.abs(width_old - width_new) <= 1 and vim.api.nvim_win_get_width(w.panel) == 30, "even columns, 30-wide panel")
for _, win in ipairs({ w.old, w.new }) do
	vim.wo[win].foldenable = false
end

------------------------------------------------------------------------------ read-only, keys

vim.api.nvim_set_current_win(w.new)
local fbuf = vim.api.nvim_win_get_buf(w.new)
check(vim.api.nvim_buf_get_name(fbuf) == repo .. "/f.lua", "new side is the real file")
check(vim.bo[fbuf].modifiable == false, "new side is read-only in the review window")
check(vim.fn.maparg("c", "n", false, true).buffer == 1, "c is a review key there")
local renamed = false
vim.keymap.set("n", "grn", function()
	renamed = true
end)
vim.api.nvim_feedkeys("grn", "x", false)
check(not renamed, "grn does not start a rename, which would change only the other files")
vim.keymap.del("n", "grn")
vim.cmd("tabnew " .. repo .. "/f.lua")
check(vim.bo[fbuf].modifiable == true, "same file is editable in another tab")
check(vim.fn.maparg("c", "n", false, true).buffer ~= 1, "and c is plain c there")
vim.cmd("tabclose")
vim.api.nvim_set_current_win(w.new)

------------------------------------------------------------------------------ comment, agent reply, alignment

vim.api.nvim_win_set_cursor(w.new, { 5, 0 })
vim.api.nvim_feedkeys("c", "x", false)
check(vim.api.nvim_win_get_config(0).relative ~= "" and not vim.wo.cursorline, "the comment box has no cursor-line bar")
type_comment("why 50?")
wait(function()
	return virt_text(fbuf):find("why 50?", 1, true) ~= nil
end, "c comments on the line, shown under it")
local path = session_file()
local ok, out = tuicr({ "add", "--session", path, "--target-file", "f.lua", "--line", "5", "--username", "agent: Claude", "--", "Fixed." })
check(ok, "agent reply through tuicr: " .. (ok and "" or out))
wait(function()
	local text = virt_text(fbuf)
	return text:find("Claude", 1, true) and text:find("ai-generated", 1, true) and text:find("new reply", 1, true)
		and panel_text():find("1 new reply", 1, true)
end, "agent reply appears in the thread, marked ai-generated and new")
-- Pickers (several threads or comments on a line) choose the entry containing `pick`.
local pick
vim.ui.select = function(items, opts, cb)
	for _, item in ipairs(items) do
		if (opts.format_item or tostring)(item):find(pick, 1, true) then
			return cb(item)
		end
	end
	cb(nil)
end
local function count(text, needle)
	return select(2, text:gsub(needle, ""))
end
vim.api.nvim_win_set_cursor(w.new, { 5, 0 })
vim.api.nvim_feedkeys("c", "x", false)
type_comment("second point on line 5")
wait(function()
	return count(virt_text(fbuf), "╰") == 2
end, "a second c on the line starts its own thread")
pick = "second point"
vim.api.nvim_feedkeys("a", "x", false)
local shown = false
for _, win in ipairs(vim.api.nvim_list_wins()) do
	if win ~= vim.api.nvim_get_current_win() and vim.api.nvim_win_get_config(win).relative ~= "" then
		shown = shown or table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), "\n"):find("second point on line 5", 1, true) ~= nil
	end
end
check(shown, "the reply box shows the thread above it")
type_comment("reply to the second")
wait(function()
	local text = virt_text(fbuf)
	return count(text, "╰") == 2 and text:find("second point on line 5.-reply to the second") ~= nil
end, "a picks the thread and replies inside it")
pick = "reply to the second"
vim.api.nvim_feedkeys("i", "x", false)
check(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") == "reply to the second", "i opens your comment for editing")
type_comment("reply, edited")
wait(function()
	local text = virt_text(fbuf)
	return text:find("reply, edited", 1, true) and not text:find("reply to the second", 1, true)
end, "the edit replaces the comment")
pick = "second point"
vim.api.nvim_feedkeys("x", "x", false)
wait(function()
	local text = virt_text(fbuf)
	return text:find("▸ [you → agent resolved] L5  second", 1, true) ~= nil
end, "x resolves a local thread, which folds")
vim.api.nvim_feedkeys("x", "x", false)
wait(function()
	return not virt_text(fbuf):find("resolved", 1, true)
end, "x again reopens it")
vim.env.TMUX = nil -- so sending copies instead of pasting into a tmux pane
local clip = {}
vim.g.clipboard = {
	name = "test",
	copy = { ["+"] = function(lines) clip = lines end, ["*"] = function(lines) clip = lines end },
	paste = { ["+"] = function() return clip end, ["*"] = function() return clip end },
}
pick = "second point"
vim.api.nvim_feedkeys(";s", "x", false)
wait(function()
	return vim.fn.getreg("+") == "prompt"
end, ";s sends the thread at the cursor")
local _, listed = tuicr({ "comments", "--session", session_file() })
local first_id = vim.iter(vim.json.decode(listed)):find(function(c)
	return c.content == "second point on line 5"
end).id
check((vim.fn.readfile(vim.env.POPUP_ARGS)[1] or ""):find("--only " .. first_id, 1, true) ~= nil, ";s asks tuicr-popup for that thread only")
pick = "second point"
vim.api.nvim_feedkeys("\r", "x", false)
check(vim.bo.filetype == "reviewthreads", "<CR> opens the thread in the threads pane")
local pane_lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
local reply_row
for r, l in ipairs(pane_lines) do
	if l:find("reply, edited", 1, true) and not l:find("^ %u ") then
		reply_row = r
	end
end
vim.api.nvim_win_set_cursor(0, { reply_row or 1, 0 })
vim.api.nvim_feedkeys("i", "x", false)
check(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") == "reply, edited", "i in the pane edits the comment under the cursor")
type_comment("reply, edited twice")
wait(function()
	return virt_text(fbuf):find("reply, edited twice", 1, true) ~= nil
end, "the edit shows")
vim.api.nvim_feedkeys("q", "x", false)
vim.api.nvim_set_current_win(w.new)
vim.api.nvim_feedkeys("?", "x", false)
local help = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
check(help:find("Navigation", 1, true) and help:find("GitLab", 1, true) and help:find(":ReviewClose", 1, true), "? shows the help in sections")
vim.api.nvim_feedkeys("q", "x", false)
ok = tuicr({ "add", "--session", path, "--target-file", "f.lua", "--line", "3", "--username", "agent: Claude", "--",
	"Try this:\n```lua\nlocal x = 1\n```\nthen `x`, see ![shot](https://example.com/s.png)" })
local chunks
wait(function()
	for _, m in ipairs(vim.api.nvim_buf_get_extmarks(fbuf, ns, 0, -1, { details = true })) do
		for _, l in ipairs(m[4].virt_lines or {}) do
			for _, ch in ipairs(l) do
				if ch[1] == "local" then
					chunks = l
				end
			end
		end
	end
	return chunks ~= nil
end, "a code block in a comment is drawn")
local keyword = false
for _, ch in ipairs(chunks or {}) do
	if ch[1] == "local" and type(ch[2]) == "table" and vim.tbl_contains(ch[2], "@keyword.lua") then
		keyword = true
	end
end
check(keyword, "with treesitter highlighting")
check(virt_text(fbuf):find("🖼 shot", 1, true) ~= nil, "an image shows as a marker")
local opened
vim.ui.open = function(url)
	opened = url
end
vim.api.nvim_win_set_cursor(w.new, { 3, 0 })
vim.api.nvim_feedkeys(";o", "x", false)
check(opened == "https://example.com/s.png", ";o opens it")
vim.api.nvim_win_set_cursor(w.new, { 5, 0 })
check(height(w.old) == height(w.new), ("both sides the same height (%d / %d)"):format(height(w.old), height(w.new)))
check(virt_text(vim.api.nvim_win_get_buf(w.old)):find("@@ -5,1 +5,1 @@", 1, true) ~= nil, "hunk headers on the old side")

------------------------------------------------------------------------------ reviewed, files, delete

vim.api.nvim_feedkeys("r", "x", false)
wait(function()
	return session_json().files["f.lua"].reviewed == true and panel_text():find("Files 1/2 reviewed", 1, true)
end, "r marks the file reviewed in the session and the panel")
vim.api.nvim_feedkeys("}", "x", false)
check(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(wins().new)) == repo .. "/g.lua", "} goes to the next file")
vim.api.nvim_feedkeys("{", "x", false)
vim.api.nvim_set_current_win(wins().panel)
vim.api.nvim_feedkeys("}", "x", false)
vim.api.nvim_feedkeys("\t\t\t\t", "x", false) -- new -> panel -> old -> new -> panel
local row = vim.api.nvim_win_get_cursor(0)[1]
check(vim.api.nvim_buf_get_lines(0, row - 1, row, false)[1]:find("g.lua", 1, true) ~= nil, "Tab back to the panel lands on the file on screen")
vim.api.nvim_feedkeys("{", "x", false)
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys("]", "x", false)
local first_hunk = vim.api.nvim_win_get_cursor(0)[1]
vim.api.nvim_feedkeys("]]]", "x", false)
check(first_hunk == 5 and vim.api.nvim_buf_get_name(0) == repo .. "/g.lua", "] walks the hunks, then into the next file")
vim.api.nvim_feedkeys("[", "x", false)
check(vim.api.nvim_buf_get_name(0) == repo .. "/f.lua" and vim.api.nvim_win_get_cursor(0)[1] == 17, "[ goes back to the last hunk of the previous file")
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_win_set_cursor(0, { 5, 0 })
pick = "why 50?"
vim.api.nvim_feedkeys("dd", "x", false)
wait(function()
	return not virt_text(fbuf):find("why 50?", 1, true)
end, "dd deletes your comment, not the agent's")
check(virt_text(fbuf):find("Fixed.", 1, true) ~= nil, "agent reply stays")
local _, before = tuicr({ "comments", "--session", session_file() })
local root_id = vim.iter(vim.json.decode(before)):find(function(c)
	return c.content == "second point on line 5"
end).id
pick = "second point"
vim.api.nvim_feedkeys("dd", "x", false)
wait(function()
	local text = virt_text(fbuf)
	return not text:find("second point", 1, true) and text:find("reply, edited twice", 1, true) ~= nil
end, "dd on a thread's first comment keeps its reply")
local side = vim.json.decode(table.concat(vim.fn.readfile((session_file():gsub("%.json$", ".threads.json"))), "\n"))
check(not vim.tbl_contains(vim.tbl_values(side.parents), root_id) and side.anchors[root_id] == nil, "the reply takes over the thread (no parent left pointing at the deleted comment)")

------------------------------------------------------------------------------ one commit

vim.api.nvim_feedkeys(")", "x", false)
w = wins()
local cbuf = vim.api.nvim_win_get_buf(w.new)
local wt = vim.api.nvim_buf_get_name(cbuf)
check(wt:find("/review/worktrees/", 1, true) ~= nil and wt:find("/f.lua$") ~= nil, ") shows the first commit from a worktree")
check(vim.api.nvim_buf_get_lines(cbuf, 16, 17, false)[1] == "local x15 = 15", "the commit's content, not the working tree's")
check(vim.wo[w.new].winbar:find("commit", 1, true) ~= nil, "winbar names the commit")
check(not virt_text(cbuf):find("Fixed.", 1, true), "range comments stay with the range view")
vim.api.nvim_set_current_win(w.new)
vim.api.nvim_win_set_cursor(0, { 12, 0 })
vim.api.nvim_feedkeys("gc", "x", false)
type_comment("y on its own commit")
wait(function()
	for _, f in pairs(session_json().files) do
		for _, list in pairs(f.line_comments) do
			for _, c in ipairs(list) do
				if c.content == "y on its own commit" and c.commit_id then
					return true
				end
			end
		end
	end
end, "a comment on one commit records commit_id")
vim.api.nvim_feedkeys(")", "x", false)
check(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(wins().new)):find(repo, 1, true) == 1, "the last commit, clean in your checkout, is reviewed there")
vim.api.nvim_feedkeys("(", "x", false)
vim.api.nvim_feedkeys("(", "x", false)
check(not virt_text(vim.api.nvim_win_get_buf(wins().new)):find("own commit", 1, true), "and is not drawn in the range view")

------------------------------------------------------------------------------ GitLab: MR, replies, resolve, publish

review.close()
check(#vim.api.nvim_list_tabpages() == 1 and vim.bo[fbuf].modifiable, "close restores the file")
check(vim.fn.isdirectory((wt:gsub("/f.lua$", ""))) == 0, "close removes the worktree")
check(require("tuicr_review.session").thread_state(path).seen ~= nil, "close marks the agent's replies read")
vim.cmd("Review !7")
w = wins()
fbuf = vim.api.nvim_win_get_buf(w.new)
wait(function()
	return virt_text(fbuf):find("Why 5?", 1, true) ~= nil
end, "GitLab thread drawn on its line")
check(panel_text():find("Looks good overall", 1, true) ~= nil, "general GitLab thread listed in the panel")
local opened_mr
vim.ui.open = function(url)
	opened_mr = url
end
vim.api.nvim_set_current_win(w.panel)
vim.fn.search("open !7 in GitLab")
vim.api.nvim_feedkeys("\r", "x", false)
check(opened_mr == "https://gitlab.example/g/p/-/merge_requests/7", "the panel links to the MR")
vim.api.nvim_set_current_win(w.new)
vim.api.nvim_win_set_cursor(0, { 6, 0 })
vim.api.nvim_feedkeys("a", "x", false)
type_comment("Because.")
local log = function()
	return table.concat(vim.fn.readfile(vim.env.GLAB_LOG), "\n")
end
wait(function()
	return log():find("POST projects/1/merge_requests/7/discussions/d1/notes", 1, true) ~= nil
end, "a replies to the GitLab thread")
vim.api.nvim_feedkeys("x", "x", false)
wait(function()
	return log():find('PUT projects/1/merge_requests/7/discussions/d1 {"resolved":true}', 1, true) ~= nil
end, "x resolves it")
pick = "tada"
vim.api.nvim_feedkeys(";r", "x", false)
wait(function()
	return log():find('POST projects/1/merge_requests/7/notes/101/award_emoji {"name":"tada"}', 1, true) ~= nil
end, ";r reacts to the thread")
vim.api.nvim_feedkeys(";+", "x", false)
wait(function()
	return log():find('POST projects/1/merge_requests/7/award_emoji {"name":"thumbsup"}', 1, true) ~= nil
end, ";+ upvotes the MR")
vim.api.nvim_feedkeys(";s", "x", false)
check(vim.fn.getreg("+"):find("A thread on GitLab !7.-Why 5%?") ~= nil, ";s on a GitLab thread sends it as context")
vim.api.nvim_win_set_cursor(0, { 3, 0 })
vim.api.nvim_feedkeys("gc", "x", false)
type_comment("x3 too")
wait(function()
	return virt_text(fbuf):find("x3 too", 1, true) ~= nil
end, "comment on the MR")
check(virt_text(fbuf):find("→ GitLab%] L3[^\n]*\n[^\n]*x3 too") ~= nil, "gc marks its thread for GitLab")
vim.api.nvim_win_set_cursor(0, { 9, 0 })
vim.api.nvim_feedkeys("c", "x", false)
type_comment("only for the agent")
wait(function()
	return virt_text(fbuf):find("→ agent%] L9[^\n]*\n[^\n]*only for the agent") ~= nil
end, "c marks its thread for the agent")
vim.api.nvim_feedkeys(";a", "x", false)
wait(function()
	return virt_text(fbuf):find("→ GitLab%] L9[^\n]*\n[^\n]*only for the agent") ~= nil
end, ";a switches it to GitLab")
vim.api.nvim_feedkeys(";a", "x", false)
wait(function()
	return virt_text(fbuf):find("→ agent%] L9[^\n]*\n[^\n]*only for the agent") ~= nil
end, "and back to the agent")
vim.api.nvim_feedkeys(";S", "x", false)
wait(function()
	return (vim.fn.readfile(vim.env.POPUP_ARGS)[1] or ""):find("--deliver " .. session_file(), 1, true) ~= nil
end, ";S hands the session to tuicr-popup")
vim.fn.confirm = function()
	return 1
end
vim.fn.writefile({ "dirty" }, repo .. "/g.lua")
review.publish()
check(not log():find("draft_notes ", 1, true), "publish refuses with uncommitted changes")
vim.system({ "git", "-C", repo, "checkout", "g.lua" }):wait()
review.publish()
check(log():find('"new_line":3', 1, true) and log():find("bulk_publish", 1, true), "publish posts a draft at the line and publishes")
local commit_b = vim.trim(vim.system({ "git", "-C", repo, "rev-parse", "HEAD~1" }):wait().stdout)
check(log():find('"head_sha":"' .. commit_b .. '"', 1, true) ~= nil, "a comment made on one commit goes up against that commit")
check(not log():find("only for the agent", 1, true), "a comment for the agent is not published")
local posts = select(2, log():gsub("POST projects/1/merge_requests/7/draft_notes {", ""))
review.publish()
check(select(2, log():gsub("POST projects/1/merge_requests/7/draft_notes {", "")) == posts, "publishing again posts nothing twice")

review.close()

-- Getting out of a broken review: windows closed by hand, then the plugin losing its state.
vim.cmd("Review main")
vim.cmd("only")
vim.cmd("ReviewClose")
check(#vim.api.nvim_list_tabpages() == 1 and vim.bo[fbuf].modifiable and vim.fn.maparg("c", "n", false, true).buffer ~= 1, ":ReviewClose after :only")
vim.keymap.set("n", "r", ":echo 'mine'<CR>", { buffer = fbuf }) -- a map of the file's own, which r replaces
vim.cmd("Review main")
vim.api.nvim_set_current_win(wins().new)
package.loaded.tuicr_review = nil
require("tuicr_review").setup({ layout = "side" })
vim.cmd("ReviewClose")
check(#vim.api.nvim_list_tabpages() == 1 and vim.bo[fbuf].modifiable and vim.fn.maparg("c", "n", false, true).buffer ~= 1
	and #vim.tbl_filter(function(b) return vim.api.nvim_buf_get_name(b):find("^review://") end, vim.api.nvim_list_bufs()) == 0,
	":ReviewClose when the plugin has lost the review")
check((vim.fn.maparg("r", "n", false, true).rhs or ""):find("mine", 1, true) ~= nil, "and puts the file's own maps back")
vim.keymap.del("n", "r", { buffer = fbuf })
-- The code changing under the review: Claude edits, a new file, a commit, a rebase.
local function sh(cmd)
	return vim.system({ "sh", "-c", cmd }, { cwd = repo, text = true }):wait()
end
local function thread_row(text)
	local b = vim.api.nvim_win_get_buf(wins().new)
	for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, ns, 0, -1, { details = true })) do
		for _, l in ipairs(m[4].virt_lines or {}) do
			for _, ch in ipairs(l) do
				if tostring(ch[1]):find(text, 1, true) then
					return m[2] + 1
				end
			end
		end
	end
end
os.remove((session_file():gsub("%.json$", ".gitlab.json"))) -- a local branch from here on, not MR !7
vim.cmd("Review main")
w = wins()
vim.api.nvim_set_current_win(w.new)
vim.api.nvim_win_set_cursor(0, { 7, 0 })
vim.api.nvim_feedkeys("c", "x", false)
type_comment("about x7")
wait(function()
	return thread_row("about x7") == 7
end, "comment on line 7")
sh("printf -- '-- one\\n-- two\\n' | cat - f.lua > f.tmp && mv f.tmp f.lua")
wait(function()
	return thread_row("about x7") == 9
end, "an edit on disk shows, and the comment moves with its line")
sh("echo 'return 2' > h.lua")
wait(function()
	return panel_text():find("h.lua", 1, true) ~= nil
end, "a new file joins the list")
sh("sed -i 's/^local x7 = 7$/local x7 = 70/' f.lua")
wait(function()
	return virt_text(vim.api.nvim_win_get_buf(wins().new)):find("outdated made on", 1, true) ~= nil
end, "changing the commented line makes the thread outdated, folded with where it was made")
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_win_set_cursor(0, { 7, 0 })
pick = "about x7"
vim.api.nvim_feedkeys(";m", "x", false)
w = wins()
check(vim.wo[w.new].winbar:find("as commented on", 1, true) ~= nil
	and vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w.new), 6, 7, false)[1] == "local x7 = 7"
	and thread_row("about x7") == 7, ";m shows the code as it was, the comment on its line")
vim.api.nvim_feedkeys("(", "x", false)
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys("c", "x", false)
type_comment("on uncommitted work")
wait(function()
	return thread_row("on uncommitted work") == 1
end, "comment on an uncommitted line")
sh("sed -i 's/^-- one$/-- uno/' f.lua")
wait(function()
	return virt_text(vim.api.nvim_win_get_buf(wins().new)):find("outdated made on", 1, true) ~= nil
		and not virt_text(vim.api.nvim_win_get_buf(wins().new)):find("on uncommitted work", 1, true)
end, "and the line changing outdates it")
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
pick = "on uncommitted work"
vim.api.nvim_feedkeys(";m", "x", false)
w = wins()
check(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w.new), 0, 1, false)[1] == "-- one", ";m shows uncommitted work as it was")
vim.api.nvim_feedkeys("(", "x", false)
sh("git add -A && git commit -qm 'D: edits'")
wait(function()
	return panel_text():find("Commits 3", 1, true) ~= nil
end, "a commit shows up in the review")
pick = "v1"
vim.api.nvim_feedkeys(";v", "x", false)
check(vim.wo[wins().new].winbar:find("since v1", 1, true) ~= nil and panel_text():find("h.lua", 1, true) ~= nil, ";v shows what changed since an earlier version")
vim.api.nvim_feedkeys("(", "x", false)
sh("git checkout -q main && echo 'more' > m.txt && git add m.txt && git commit -qm 'main moves' && git checkout -q feature && git rebase -q main")
local new_base = vim.trim(sh("git merge-base main HEAD").stdout or ""):sub(1, 8)
wait(function()
	return panel_text():find("base " .. new_base, 1, true) ~= nil
end, "a rebase onto main moves the review's base")
check(virt_text(vim.api.nvim_win_get_buf(wins().new)):find("about x7", 1, true) ~= nil, "and the comments are still there")
review.close()

-- Several commits as one diff: V over their rows in the panel, then <CR>.
vim.cmd("Review main")
vim.api.nvim_set_current_win(wins().panel)
local first_commit = 1
for r, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
	if l:find("all commits", 1, true) then
		first_commit = r + 1
	end
end
vim.api.nvim_win_set_cursor(0, { first_commit, 0 })
vim.api.nvim_feedkeys("Vj\r", "x", false)
check(vim.wo[wins().new].winbar:find("commits 1-2 of", 1, true) ~= nil, "V over commits then <CR> reviews them as one diff")
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_win_set_cursor(0, { 5, 0 })
vim.api.nvim_feedkeys("c", "x", false)
type_comment("across both commits")
local rbuf = vim.api.nvim_win_get_buf(wins().new)
wait(function()
	return virt_text(rbuf):find("across both commits", 1, true) ~= nil
end, "a comment in the range view shows there")
vim.api.nvim_set_current_win(wins().panel)
vim.api.nvim_win_set_cursor(0, { first_commit + 1, 0 })
vim.api.nvim_feedkeys("\r", "x", false)
check(not virt_text(vim.api.nvim_win_get_buf(wins().new)):find("across both commits", 1, true), "and not on the newest commit alone")
review.close()

-- Stacked: one diff window, removed lines above their place, added lines marked.
vim.cmd("Review main")
vim.api.nvim_feedkeys(";d", "x", false)
w = wins()
check(w.new == nil and w.old ~= nil, ";d stacks the diff into one window")
local sbuf = vim.api.nvim_win_get_buf(w.old) -- the only diff window sorts second
local removed, added = false, false
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(sbuf, ns, 0, -1, { details = true })) do
	for _, l in ipairs(m[4].virt_lines or {}) do
		if l[2] and l[2][1] == "▌" and l[2][2] == "ReviewDelSign" then
			removed = true
		end
	end
	if m[4].hl_group == "ReviewAdd" then
		added = true
	end
end
check(removed and added, "removed lines drawn above their place, added lines marked")
vim.api.nvim_set_current_win(w.old)
vim.cmd("normal! zR")
vim.fn.search("^local x5 = 50$", "w")
vim.o.termguicolors = true -- the review's colours are gui ones
vim.cmd("redraw!")
local attrs -- of the 5 and the 0, found by their text: with no UI attached nvim knows no cursor position
for r = 1, vim.o.lines do
	local cells = vim.tbl_map(function(c)
		return vim.fn.screenstring(r, c)
	end, vim.fn.range(1, vim.o.columns))
	local before = table.concat(cells):match("^(.*)local x5 = 50")
	local col = before and vim.fn.strchars(before) + #"local x5 = 5"
	attrs = col and { vim.fn.screenattr(r, col), vim.fn.screenattr(r, col + 1) } or attrs
end
check(attrs and attrs[1] ~= attrs[2], "on an added line, the changed characters stand out (5 -> 50)")
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys("]", "x", false)
local row = vim.api.nvim_win_get_cursor(0)[1]
check(row > 1 and vim.api.nvim_buf_get_extmarks(sbuf, ns, { row - 1, 0 }, { row - 1, -1 }, { details = true })[1] ~= nil, "] goes to a hunk")
vim.cmd("1,2fold") -- the file is too short for the review to fold any of it
local folded_row = vim.fn.foldclosed(1) ~= -1 and 1 or nil
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys("za", "x", false)
check(folded_row and vim.fn.foldclosed(folded_row) == -1, "za on code without a thread opens the fold")
vim.cmd("normal! zR")
vim.api.nvim_feedkeys("G", "x", false)
vim.api.nvim_feedkeys("j", "x", false)
check(vim.api.nvim_buf_get_name(0):find("f.lua$") ~= nil, "j at the last line stops there first")
vim.api.nvim_feedkeys("j", "x", false)
check(vim.api.nvim_buf_get_name(0):find("g.lua$") ~= nil and vim.fn.line(".") == 1, "j again walks on to the next file's top")
vim.api.nvim_feedkeys("kk", "x", false)
check(vim.api.nvim_buf_get_name(0):find("f.lua$") ~= nil, "k twice at the top goes back to the previous file")
vim.api.nvim_feedkeys(";d", "x", false)
check(wins().new ~= nil, ";d again: side by side")
review.close()

-- Every file in one buffer, and out of it to the file itself.
vim.fn.mkdir(repo .. "/some/quite/long/directory", "p")
vim.fn.writefile({ "return 0" }, repo .. "/some/quite/long/directory/first_name.lua")
vim.fn.writefile({ "return 2" }, repo .. "/some/quite/long/directory/second_name.lua")
vim.cmd("Review main")
check(panel_text():find("‹first_name.lua", 1, true) and panel_text():find("‹second_name.lua", 1, true), "the panel cuts a long path from the left, so its files' names show")
check(vim.fn.match(vim.split(panel_text(), "\n"), "[…▸→✓●]\\S") == -1, "no symbol that fonts draw two cells wide is up against a name")
local panel = vim.api.nvim_win_get_buf(wins().panel)
local added_row = vim.fn.match(vim.api.nvim_buf_get_lines(panel, 0, -1, false), "^ A .*first_name")
check(added_row > 0 and vim.iter(vim.api.nvim_buf_get_extmarks(panel, ns, { added_row, 0 }, { added_row, -1 }, { details = true })):any(function(m)
	return m[3] == 1 and m[4].hl_group == "ReviewStatusAdded"
end), "the status letter is coloured on every row, not just the current file's")
vim.api.nvim_set_current_win(wins().new)
local at_x5 = vim.fn.search("^local x5 = 50$")
vim.lsp.config("fake", {
	filetypes = { "lua" },
	cmd = function()
		return {
			request = function(_, _, cb)
				cb(nil, { capabilities = {} })
				return true, 1
			end,
			notify = function() return true end,
			is_closing = function() return false end,
			terminate = function() end,
		}
	end,
})
vim.lsp.enable("fake")
local servers = #vim.lsp.get_clients()
vim.api.nvim_feedkeys(";f", "x", false)
wait(function()
	return servers == 0 and #vim.lsp.get_clients() == 1
end, "the all-files buffer starts the language server, before any LSP key")
vim.lsp.enable("fake", false)
local abuf = vim.api.nvim_get_current_buf()
local function all_text()
	return table.concat(vim.api.nvim_buf_get_lines(abuf, 0, -1, false), "\n")
end
check(all_text():find("f.lua\n.*local x5 = 5\nlocal x5 = 50\n.*\ng.lua\nreturn 1\n") ~= nil and wins().new == nil, ";f puts every file in one buffer, removed lines included")
check(vim.api.nvim_get_current_line() == "local x5 = 50", "on the line you were on")
local x5_row, gd_at = vim.fn.line("."), nil
vim.keymap.set("n", "gd", function()
	gd_at = { vim.api.nvim_buf_get_name(0), vim.fn.line("."), vim.fn.col(".") }
end)
vim.fn.cursor(x5_row, 7)
vim.api.nvim_feedkeys("gd", "x", false)
check(vim.deep_equal(gd_at, { repo .. "/f.lua", at_x5, 7 }), "gd is pressed in the file itself, at the same place")
vim.api.nvim_feedkeys(vim.keycode("<C-o>"), "x", false)
check(vim.api.nvim_get_current_buf() == abuf and vim.fn.line(".") == x5_row and wins().new == nil, "<C-o> comes back to it")
vim.api.nvim_feedkeys("gd", "x", false)
wait(function()
	return vim.api.nvim_get_current_buf() == abuf and vim.fn.line(".") == x5_row
end, "a key that finds nothing goes back by itself")
vim.keymap.set("n", "K", function() end)
vim.api.nvim_feedkeys("K", "x", false)
vim.api.nvim_exec_autocmds("CursorMoved", {})
local peeked = vim.api.nvim_buf_get_name(0) == repo .. "/f.lua"
vim.api.nvim_feedkeys("k", "x", false)
vim.api.nvim_exec_autocmds("CursorMoved", {})
check(peeked and vim.api.nvim_get_current_buf() == abuf and vim.api.nvim_get_current_line() == "local x4 = 4", "K shows the file until you move, then goes back")
vim.keymap.del("n", "K")
vim.fn.cursor(x5_row, 7)
vim.keymap.set("n", "gd", function()
	vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, { relative = "editor", row = 1, col = 1, width = 9, height = 1 })
end)
vim.api.nvim_feedkeys("gd", "x", false)
local under_popup = vim.api.nvim_win_get_buf(wins().new)
vim.api.nvim_win_close(0, true)
wait(function()
	return vim.api.nvim_buf_get_name(under_popup) == repo .. "/f.lua" and vim.api.nvim_get_current_buf() == abuf and vim.fn.line(".") == x5_row
end, "a popup closed without a pick goes back to the all-files buffer")
vim.fn.cursor(x5_row - 1, 1)
vim.api.nvim_feedkeys("gd", "x", false)
check(vim.api.nvim_get_current_buf() == abuf and vim.fn.line(".") == x5_row - 1, "gd on a removed line stays where you are")
vim.keymap.del("n", "gd")
vim.api.nvim_feedkeys("c", "x", false)
type_comment("on the removed line")
wait(function()
	local text = virt_text(abuf)
	return text:find("on the removed line", 1, true) and vim.iter(session_json().files["f.lua"].line_comments["5"] or {}):any(function(c)
		return c.content == "on the removed line" and c.side == "old"
	end)
end, "c on a removed line comments on the old side")
local g_header = vim.fn.search("^g.lua$", "w")
vim.api.nvim_feedkeys("[", "x", false)
local before_g = vim.fn.line(".")
vim.api.nvim_feedkeys("]", "x", false)
check(before_g < g_header and vim.fn.line(".") == g_header + 1, "[ and ] walk the hunks across files")
vim.fn.cursor(vim.fn.search("^return 1$", "w"), 1)
sh("printf -- '-- zero\\n' | cat - f.lua > f.tmp && mv f.tmp f.lua")
wait(function()
	return all_text():find("-- zero", 1, true) ~= nil
end, "an edit on disk shows there too")
check(vim.api.nvim_get_current_line() == "return 1", "and the cursor stays on its line")
vim.api.nvim_feedkeys(";f", "x", false)
check(vim.api.nvim_buf_get_name(0) == repo .. "/g.lua" and wins().new ~= nil, ";f again opens the file at the cursor, side by side as before")
vim.cmd.edit(repo .. "/f.lua") -- as gd does
check(vim.wo[wins().new].diff and panel_text():find("▌M ✓ f.lua", 1, true) and vim.wo[wins().new].winbar:find("f.lua", 1, true), "a jump to another file of the review shows its diff and marks it in the panel")
vim.cmd("ReviewClose")
sh("git checkout -q f.lua && rm -r some")

-- Keys no other check presses: thread jumps, file and review comments, folds, the threads
-- pane, refresh, the call graph and a mermaid drawing.
local M = require("tuicr_review") -- `review` is the copy from before the reload test above
vim.cmd("Review main")
w = wins()
vim.api.nvim_set_current_win(w.new)
local kbuf = vim.api.nvim_get_current_buf()
local function thread_at(row)
	return #vim.api.nvim_buf_get_extmarks(kbuf, ns, { row - 1, 0 }, { row - 1, -1 }, { details = true, type = "virt_lines" }) > 0
end
for _, row in ipairs({ 2, 4 }) do
	vim.api.nvim_win_set_cursor(0, { row, 0 })
	vim.api.nvim_feedkeys("c", "x", false)
	type_comment("mark " .. row)
	wait(function()
		return virt_text(kbuf):find("mark " .. row, 1, true) ~= nil
	end, "a thread on line " .. row)
	vim.api.nvim_set_current_win(w.new)
end
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys("m", "x", false)
local first_thread = vim.fn.line(".")
check(first_thread > 1 and thread_at(first_thread), "m jumps to the next thread")
vim.api.nvim_feedkeys("m", "x", false)
local second_thread = vim.fn.line(".")
vim.api.nvim_feedkeys("M", "x", false)
check(second_thread > first_thread and vim.fn.line(".") == first_thread, "M jumps back")
local bottoms = count(virt_text(kbuf), "╰")
vim.api.nvim_feedkeys("o", "x", false)
check(count(virt_text(kbuf), "╰") == bottoms - 1, "o folds the thread here")
vim.api.nvim_feedkeys("o", "x", false)
check(count(virt_text(kbuf), "╰") == bottoms, "o again unfolds it")
vim.api.nvim_feedkeys("O", "x", false)
check(count(virt_text(kbuf), "╰") == 0, "O folds every thread")
vim.api.nvim_feedkeys("O", "x", false)
check(count(virt_text(kbuf), "╰") >= bottoms, "O again unfolds them (outdated ones too)")
vim.api.nvim_feedkeys("C", "x", false)
type_comment("about the whole file")
wait(function()
	return virt_text(kbuf):find("about the whole file", 1, true) ~= nil
end, "C comments on the file, drawn above its first line")
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_feedkeys(";c", "x", false)
type_comment("about the whole review")
wait(function()
	local _, out = tuicr({ "comments", "--session", session_file() })
	return out:find("about the whole review", 1, true) ~= nil and panel_text():find("General", 1, true) ~= nil
end, ";c comments on the review, listed in the panel")
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_feedkeys("R", "x", false)
check(virt_text(kbuf):find("about the whole file", 1, true) ~= nil, "R reloads and keeps the threads")
vim.api.nvim_feedkeys(";t", "x", false)
check(vim.bo.filetype == "reviewthreads" and table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("about the whole review", 1, true) ~= nil, ";t opens every thread in the threads pane")
M.close()
-- ;g: two changed functions, one calling the other (no LSP: matched by name in the file)
vim.fn.writefile({ "local function leaf()", "\treturn 1", "end", "", "local function root()", "\treturn leaf()", "end", "", "return root" }, repo .. "/k.lua")
vim.system({ "git", "-C", repo, "add", "k.lua" }):wait()
vim.system({ "git", "-C", repo, "commit", "-qm", "E: k" }):wait()
vim.cmd("Review main")
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_feedkeys(";g", "x", false)
wait(function()
	local graph_text = ""
	for _, gw in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		graph_text = graph_text .. table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(gw), 0, -1, false), "\n")
	end
	return graph_text:find("review order", 1, true) and graph_text:find("leaf", 1, true) and graph_text:find("root", 1, true)
end, ";g draws the changed functions and a review order")
M.close()
-- :ReviewDiagram on a ```mermaid block: drawn, or (no mermaid-ascii) its source shown
vim.cmd("enew")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "```mermaid", "graph TD", "  A --> B", "```" })
vim.api.nvim_win_set_cursor(0, { 2, 0 })
vim.cmd("ReviewDiagram")
local drawn
for _, dw in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
	local b = vim.api.nvim_win_get_buf(dw)
	if vim.api.nvim_buf_get_name(b):find("diagram", 1, true) then
		drawn = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
	end
end
check(drawn and drawn:find("A", 1, true) and drawn:find("B", 1, true), ":ReviewDiagram shows the diagram (or its source without mermaid-ascii)")
vim.cmd("only | enew!")

-- Publishing where the code is now: a comment for GitLab, then the code moves under it.
-- Last, since it commits and moves the MR.
local function git_in_repo(args)
	return vim.system(vim.list_extend({ "git", "-C", repo }, args), { text = true }):wait()
end
vim.env.MR_HEAD = vim.trim(git_in_repo({ "rev-parse", "HEAD" }).stdout)
vim.cmd("Review !7")
vim.api.nvim_set_current_win(wins().new)
local mbuf = vim.api.nvim_get_current_buf()
local x15 = vim.fn.index(vim.api.nvim_buf_get_lines(mbuf, 0, -1, false), "local x15 = 150") + 1
vim.api.nvim_win_set_cursor(0, { x15, 0 })
vim.api.nvim_feedkeys("gc", "x", false)
type_comment("about x15")
wait(function()
	return virt_text(mbuf):find("about x15", 1, true) ~= nil
end, "a comment for GitLab on x15")
vim.fn.writefile(vim.list_extend({ "-- a", "-- b" }, vim.fn.readfile(repo .. "/f.lua")), repo .. "/f.lua")
git_in_repo({ "commit", "-qam", "moved" })
vim.env.MR_HEAD = vim.trim(git_in_repo({ "rev-parse", "HEAD" }).stdout)
wait(function()
	return vim.api.nvim_buf_get_lines(mbuf, 0, 1, false)[1] == "-- a"
end, "the code moves under it")
require("tuicr_review").publish() -- `review` is the copy from before the reload test above
local posted = vim.iter(vim.fn.readfile(vim.env.GLAB_LOG)):find(function(l)
	return l:find("about x15", 1, true) ~= nil
end) or ""
check(posted:find('"new_line":' .. (x15 + 2), 1, true) ~= nil, "it is published where its code is now")
vim.cmd("ReviewClose")

vim.env.MR_FOR_HEAD = "1"
vim.cmd("Review main")
wait(function()
	return panel_text():find("MR !7", 1, true) ~= nil and virt_text(vim.api.nvim_win_get_buf(wins().new)):find("Why 5?", 1, true) ~= nil
end, ":Review on an MR's head finds the MR and draws its threads")
local rbuf = vim.api.nvim_win_get_buf(wins().new)
vim.api.nvim_set_current_win(wins().new)
vim.api.nvim_win_set_cursor(0, { vim.fn.index(vim.api.nvim_buf_get_lines(rbuf, 0, -1, false), "local x5 = 50") + 1, 0 })
vim.api.nvim_feedkeys("c", "x", false)
type_comment("on the whole range")
wait(function()
	return virt_text(rbuf):find("on the whole range", 1, true) ~= nil
end, "a comment on the whole range")
vim.api.nvim_feedkeys(")", "x", false)
wait(function()
	local text = virt_text(vim.api.nvim_win_get_buf(wins().new))
	return vim.api.nvim_win_get_buf(wins().new) ~= rbuf and text:find("Why 5?", 1, true) ~= nil and text:find("on the whole range", 1, true) ~= nil
end, "it and the MR's threads show in a commit's view, on the code they are about")

pick = "B: change x5"
vim.api.nvim_feedkeys(";l", "x", false)
check(panel_text():find("● %x+ B: change x5") ~= nil, ";l picks a commit from a list")

-- Claude panes: one in another repo, one in a git worktree of this one, and a shell here.
local other_wt = vim.fn.tempname()
git_in_repo({ "worktree", "add", "-q", "--detach", other_wt })
vim.fn.writefile({
	"%1\tclaude\t$0\tmain:1.1\t" .. vim.fn.fnamemodify(repo, ":h") .. "\tother",
	"%2\tclaude\t$1\twork:1.1\t" .. other_wt .. "\tfixing",
	"%3\tzsh\t$0\tmain:1.2\t" .. repo .. "\tshell",
}, vim.env.TMUX_PANES)
vim.env.TMUX = "fake"
local offered
vim.ui.select = function(items, opts, cb)
	offered = vim.tbl_map(opts.format_item, items)
	cb(items[1])
end
vim.api.nvim_feedkeys(";S", "x", false)
wait(function()
	return vim.fn.filereadable(vim.env.TMUX_LOG) == 1
end, ";S with several Claude panes asks which")
check(offered[1]:find("this repo, another checkout", 1, true) and offered[2]:find("another repo", 1, true) and #offered == 3, "this repo's worktree first, the clipboard last")
check(vim.fn.readfile(vim.env.TMUX_LOG)[1]:find("-t %2", 1, true) ~= nil, "and pastes into the one picked")
vim.env.TMUX = nil
vim.cmd("ReviewClose")

say(failures == 0 and "all passed" or (failures .. " failed"))
return failures
end

local ok, failures = xpcall(run, debug.traceback)
if not ok then
	io.stdout:write("ERROR " .. failures .. "\n")
end
vim.cmd((ok and failures == 0) and "qa!" or "cq!")
