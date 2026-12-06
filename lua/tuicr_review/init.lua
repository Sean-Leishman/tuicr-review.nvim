-- Code review in nvim, for agent diffs. Comments go into a tuicr session, so the rest of the
-- tuicr loop is unchanged: tuicr-popup turns them into a prompt, agents reply with
-- `tuicr review add`, and the replies show up here as virtual lines.
--
--   :Review [base]   open a review tab: file panel | old (base, read-only) | new (working tree)
--   :ReviewComment   comment on the line or visual range (side = the window you are in)
--   :ReviewFile      comment on the whole file      :ReviewNote   comment on the review
--   :ReviewDelete    delete a comment on this line  :ReviewSend   hand the review to the agent
--   :ReviewMR [iid]  check out a GitLab MR (picker without iid) and review it; also :Review !iid
--   :ReviewPublish   post your comments to the MR as drafts and publish them as one review
--   :ReviewClose
local git = require("tuicr_review.git")
local session = require("tuicr_review.session")
local gitlab = require("tuicr_review.gitlab")

local M = {}
local ns = vim.api.nvim_create_namespace("tuicr_review")
local S -- the open review, or nil

local function notify(msg, level)
	vim.notify(msg, level or vim.log.levels.INFO, { title = "review" })
end

local function valid_win(win)
	return win and vim.api.nvim_win_is_valid(win)
end

-- Launched by tuicr-popup: it waits for nvim to exit, then sends the session's comments.
local function popup_mode()
	return vim.env.REVIEW_SESSION_OUT ~= nil and vim.env.REVIEW_SESSION_OUT ~= ""
end

local function popup_report(text)
	local f = io.open(vim.env.REVIEW_SESSION_OUT, "w")
	if f then
		f:write(text)
		f:close()
	end
end

local function rel(buf)
	local name = vim.api.nvim_buf_get_name(buf)
	if S and name:sub(1, #S.root + 1) == S.root .. "/" then
		return name:sub(#S.root + 2)
	end
end

local function file_index(path)
	for i, f in ipairs(S.files) do
		if f.path == path then
			return i
		end
	end
end

------------------------------------------------------------------------------- rendering

local function is_agent(c)
	local who = c.author or "user"
	return who:find("^agent") ~= nil or who:lower():find("claude") ~= nil
end

local function comment_lines(c)
	local who, hl, tags = c.author or "user", "ReviewComment", {}
	if c.remote then -- from GitLab: a discussion, or a draft made in gitlab.nvim / the web UI
		hl = c.draft and "ReviewComment" or "ReviewRemote"
		if c.draft then
			table.insert(tags, "gitlab draft")
		end
		if c.outdated then
			table.insert(tags, "outdated")
		end
	elseif is_agent(c) then
		who, hl = who:gsub("^agent:%s*", ""), "ReviewAgent"
	else
		who = who == "user" and "you" or who
		local posted = S.gl.posted[c.id]
		if S.delivered[c.id] then
			table.insert(tags, "sent")
		end
		if posted then
			table.insert(tags, posted.published and "gitlab" or "gitlab draft")
		elseif S.mr then
			table.insert(tags, "draft")
		end
		if S.delivered[c.id] and (posted and posted.published or not S.mr) then
			hl = "ReviewSent"
		end
	end
	local tag = #tags > 0 and (" (" .. table.concat(tags, ", ") .. ")") or ""
	local out = {}
	for i, line in ipairs(vim.split(c.content, "\n", { plain = true })) do
		local prefix = i == 1 and ("  ▎ %s%s: "):format(who, tag) or "  ▎   "
		table.insert(out, { { prefix .. line, hl } })
	end
	return out
end

local function render_buf(buf, comments)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	local n = vim.api.nvim_buf_line_count(buf)
	for _, c in ipairs(comments) do
		if c.start_line then
			local first = math.min(c.start_line, n) - 1
			local last = math.min(c.end_line or c.start_line, n) - 1
			for row = first, last do
				vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { sign_text = "▎", sign_hl_group = "ReviewSign" })
			end
			vim.api.nvim_buf_set_extmark(buf, ns, last, 0, { virt_lines = comment_lines(c) })
		else -- file comment
			vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_lines = comment_lines(c), virt_lines_above = true })
		end
	end
end

local function render_panel()
	if not (S.panel_buf and vim.api.nvim_buf_is_valid(S.panel_buf)) then
		return
	end
	local counts, review = {}, {}
	for _, list in ipairs({ S.comments, S.remote }) do
		for _, c in ipairs(list) do
			if c.path then
				counts[c.path] = (counts[c.path] or 0) + 1
			else
				table.insert(review, c)
			end
		end
	end
	local lines = {}
	if S.mr then
		table.insert(lines, ("MR !%d %s"):format(S.mr.iid, S.mr.title or ""))
		table.insert(lines, ("@%s  %s -> %s"):format(S.mr.author or "?", S.mr.source_branch or "?", S.mr.target_branch or "?"))
		if (S.resolved or 0) > 0 then
			table.insert(lines, ("%d resolved thread(s) hidden"):format(S.resolved))
		end
	else
		table.insert(lines, ("Review %s (%s)"):format(S.spec, S.base:sub(1, 8)))
	end
	table.insert(lines, "<CR> open  q close  R refresh")
	table.insert(lines, "")
	S.panel_first = #lines + 1
	for i, f in ipairs(S.files) do
		local mark = i == S.cur and ">" or " "
		local n = counts[f.path] and ("  [%d]"):format(counts[f.path]) or ""
		local name = f.status == "renamed" and (f.old_path .. " -> " .. f.path) or f.path
		table.insert(lines, ("%s %s %s%s"):format(mark, f.status:sub(1, 1):upper(), name, n))
	end
	if #review > 0 then
		table.insert(lines, "")
		table.insert(lines, "Review notes:")
		for _, c in ipairs(review) do
			for _, l in ipairs(comment_lines(c)) do
				table.insert(lines, l[1][1])
			end
		end
	end
	vim.bo[S.panel_buf].modifiable = true
	vim.api.nvim_buf_set_lines(S.panel_buf, 0, -1, false, lines)
	vim.bo[S.panel_buf].modifiable = false
end

-- Draw every comment: new-side ones in whatever buffer has that file loaded (so they follow
-- you through LSP jumps), old-side ones in the base buffer of the file on screen.
local function render()
	if not S then
		return
	end
	local by_path, old = {}, {}
	local cur = S.files[S.cur]
	local all = vim.list_extend(vim.list_slice(S.comments), S.remote)
	for _, c in ipairs(all) do
		if c.path then
			if c.side == "old" then
				if cur and c.path == cur.path then
					table.insert(old, c)
				end
			else
				by_path[c.path] = by_path[c.path] or {}
				table.insert(by_path[c.path], c)
			end
		end
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local path = vim.api.nvim_buf_is_loaded(buf) and rel(buf)
		if path then
			render_buf(buf, by_path[path] or {})
		end
	end
	if S.old_buf then
		render_buf(S.old_buf, old)
	end
	if S.new_buf and cur and cur.status == "deleted" then
		render_buf(S.new_buf, by_path[cur.path] or {})
	end
	render_panel()
end

-- GitLab threads and drafts for the MR under review (unresolved only; your own published
-- comments are shown once, as your local comment).
local function load_remote()
	if not (S and S.mr) then
		return
	end
	local mr, root = S.mr, S.root
	local remote, resolved = {}, 0
	local mine = {}
	for _, c in ipairs(S.comments) do
		local p = S.gl.posted[c.id]
		if p and p.published then
			mine[vim.trim(c.content)] = true
		end
	end
	local function anchor(pos)
		if not pos or not pos.new_path then
			return {}
		end
		local side = pos.new_line and "new" or (pos.old_line and "old" or nil)
		local line = pos.new_line or pos.old_line
		local first = line
		local lr = pos.line_range
		if lr and lr.start then
			first = (side == "new" and lr.start.new_line or lr.start.old_line) or line
		end
		return { path = pos.new_path, side = side, start_line = first, end_line = line, outdated = pos.head_sha ~= mr.diff_refs.head_sha }
	end
	local discussions, err = gitlab.discussions(root, mr)
	if not discussions then
		notify("GitLab: " .. err, vim.log.levels.WARN)
	end
	for _, d in ipairs(discussions or {}) do
		local notes = vim.tbl_filter(function(n)
			return not n.system
		end, d.notes or {})
		local first = notes[1]
		if first then
			local body = vim.trim(first.body or "")
			local is_mine = false
			for text in pairs(mine) do
				if body == text or vim.endswith(body, "\n\n" .. text) then
					is_mine = true
				end
			end
			if first.resolved then
				resolved = resolved + 1
			elseif not (is_mine and #notes == 1) then
				local parts = { body }
				for i = 2, #notes do
					table.insert(parts, ("↳ @%s: %s"):format(notes[i].author.username, notes[i].body))
				end
				local item = anchor(first.position)
				item.remote, item.author, item.content = true, "@" .. first.author.username, table.concat(parts, "\n")
				table.insert(remote, item)
			end
		end
	end
	local posted_ids = {}
	for _, p in pairs(S.gl.posted) do
		posted_ids[p.draft_id] = true
	end
	for _, dn in ipairs(gitlab.drafts(root, mr) or {}) do
		if not posted_ids[dn.id] then
			local item = anchor(dn.position)
			item.remote, item.draft, item.author, item.content = true, true, "you", dn.note or ""
			table.insert(remote, item)
		end
	end
	S.remote, S.resolved = remote, resolved
end

local function refresh(with_remote)
	if not S then
		return
	end
	local review = S
	session.comments(review.session, function(list, err)
		if S ~= review then
			return
		end
		if not list then
			if vim.uv.fs_stat(review.session) then
				notify("tuicr: " .. err, vim.log.levels.WARN)
			end
			list = {} -- tuicr drops a session file once its last comment is deleted
		end
		table.sort(list, function(a, b) -- replies after what they answer
			return (a.created_at or "") < (b.created_at or "")
		end)
		S.comments, S.delivered = list, session.delivered()
		S.gl = gitlab.load(S.session)
		if with_remote == true then
			load_remote()
		end
		render()
	end)
end

-- Agents write replies with `tuicr review add` while you read: poll the file's mtime.
local function watch()
	S.timer = vim.uv.new_timer()
	S.timer:start(1000, 1000, function()
		vim.schedule(function()
			if not S then
				return
			end
			local st = vim.uv.fs_stat(S.session)
			local m = st and (st.mtime.sec .. "." .. st.mtime.nsec) or "gone"
			if m ~= S.mtime then
				S.mtime = m
				refresh()
			end
		end)
	end)
end

------------------------------------------------------------------------------- layout

local function scratch(name, lines, ft)
	local buf = vim.fn.bufnr(name)
	if buf == -1 then
		buf = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_name(buf, name)
	end
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "hide"
	vim.bo[buf].swapfile = false
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	if ft and ft ~= "" then
		vim.bo[buf].filetype = ft
		local lang = vim.treesitter.language.get_lang(ft)
		if lang then
			pcall(vim.treesitter.start, buf, lang)
		end
	end
	return buf
end

function M.open_file(i)
	if not S or not S.files[i] then
		return
	end
	S.cur = i
	local f = S.files[i]
	local ft = vim.filetype.match({ filename = f.path }) or ""

	for _, win in ipairs({ S.old_win, S.new_win }) do
		if valid_win(win) then
			vim.api.nvim_win_call(win, function()
				vim.cmd("diffoff")
			end)
		end
	end

	S.old_buf = scratch(("review://%s/%s"):format(S.base:sub(1, 8), f.old_path or f.path), git.show(S.root, S.base, f.old_path), ft)
	vim.api.nvim_win_set_buf(S.old_win, S.old_buf)

	if f.status == "deleted" then
		S.new_buf = scratch("review://deleted/" .. f.path, {}, ft)
		vim.api.nvim_win_set_buf(S.new_win, S.new_buf)
	else
		vim.api.nvim_win_call(S.new_win, function()
			vim.cmd.edit(vim.fn.fnameescape(S.root .. "/" .. f.path))
		end)
		S.new_buf = vim.api.nvim_win_get_buf(S.new_win)
	end

	vim.wo[S.old_win].winbar = ("%%#Comment# old  %s:%s"):format(S.base:sub(1, 8), f.old_path or f.path)
	vim.wo[S.new_win].winbar = ("%%#Title# new  %s%s"):format(f.path, f.status == "deleted" and " (deleted)" or "")
	for _, win in ipairs({ S.old_win, S.new_win }) do
		vim.api.nvim_win_call(win, function()
			vim.cmd("diffthis")
		end)
	end
	vim.api.nvim_set_current_win(S.new_win)
	vim.api.nvim_win_call(S.new_win, function()
		vim.cmd("silent! normal! gg]c")
	end)
	render()
	if valid_win(S.panel_win) then
		pcall(vim.api.nvim_win_set_cursor, S.panel_win, { S.panel_first + i - 1, 0 })
	end
end

local function panel_open()
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local i = row - S.panel_first + 1
	if S.files[i] then
		M.open_file(i)
	end
end

local function setup_panel()
	S.panel_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[S.panel_buf].buftype = "nofile"
	vim.bo[S.panel_buf].bufhidden = "wipe"
	vim.bo[S.panel_buf].filetype = "reviewpanel"
	vim.api.nvim_win_set_buf(S.panel_win, S.panel_buf)
	local wo = vim.wo[S.panel_win]
	wo.number, wo.relativenumber, wo.signcolumn, wo.winfixwidth, wo.cursorline, wo.wrap = false, false, "no", true, true, false
	local function map(lhs, fn)
		vim.keymap.set("n", lhs, fn, { buffer = S.panel_buf, nowait = true })
	end
	map("<CR>", panel_open)
	map("q", function()
		M.close()
	end)
	map("R", function()
		refresh(true)
	end)
end

local function fail(msg)
	if popup_mode() then
		popup_report("error: " .. msg)
		vim.cmd("qa!")
	end
	notify(msg, vim.log.levels.ERROR)
end

local function find_root()
	local dir = vim.fn.expand("%:p:h")
	local root, err = git.root(vim.uv.fs_stat(dir) and dir or vim.fn.getcwd())
	if not root then
		root, err = git.root(vim.fn.getcwd())
	end
	return root, err
end

local start

function M.open(spec)
	spec = vim.trim(spec or "")
	local iid = spec:match("^!(%d+)$")
	if iid then
		return M.open_mr(iid)
	end
	local root, rerr = find_root()
	if not root then
		return fail(rerr)
	end
	local base, used = git.resolve_base(root, spec)
	if not base then
		return fail(used)
	end
	start(root, base, used)
end

-- Check out a GitLab MR and review it against the MR's own base, so line numbers match GitLab.
function M.open_mr(iid)
	local root, rerr = find_root()
	if not root then
		return fail(rerr)
	end
	if not iid or iid == "" then
		local list, err = gitlab.list(root)
		if not list then
			return fail("GitLab: " .. err)
		end
		if #list == 0 then
			return fail("No open merge requests")
		end
		return vim.ui.select(list, {
			prompt = "Review merge request",
			format_item = function(mr)
				return ("!%d %s (@%s) %s -> %s"):format(mr.iid, mr.title, mr.author.username, mr.source_branch, mr.target_branch)
			end,
		}, function(choice)
			if choice then
				M.open_mr(tostring(choice.iid))
			end
		end)
	end
	notify(("Fetching MR !%s ..."):format(iid))
	vim.cmd.redraw()
	local mr, err = gitlab.get(root, iid)
	if not mr then
		return fail("GitLab: " .. err)
	end
	local ok, cerr = gitlab.checkout(root, mr)
	if not ok then
		return fail(cerr)
	end
	vim.cmd("checktime") -- buffers open on files the checkout changed
	start(root, mr.diff_refs.base_sha, "!" .. mr.iid, mr)
end

start = function(root, base, used, mr)
	local files, err = git.changed_files(root, base)
	if not files then
		return fail(err)
	end
	if #files == 0 then
		return fail("No changes to review")
	end
	local path = session.path(root, base)
	local ok, serr = session.ensure(path, root, base, files)
	if not ok then
		return fail(serr)
	end

	local gl = gitlab.load(path)
	if mr then
		gl.mr = mr
		gitlab.save(path, gl)
	elseif gl.mr and git.head(root) == gl.mr.diff_refs.head_sha then
		mr = gl.mr -- reviewed as an MR before and still at its head
	end

	if S then
		M.close()
	end
	S = {
		root = root,
		base = base,
		spec = used,
		files = files,
		session = path,
		comments = {},
		remote = {},
		delivered = {},
		gl = gl,
		mr = mr,
		cur = 1,
	}
	if popup_mode() then
		popup_report(path)
	end

	-- Reuse an empty start screen (e.g. `nvim +Review` from tuicr-popup) instead of a new tab.
	local empty = #vim.api.nvim_tabpage_list_wins(0) == 1
		and vim.api.nvim_buf_get_name(0) == ""
		and not vim.bo.modified
		and vim.api.nvim_buf_line_count(0) == 1
		and vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == ""
	if not empty then
		vim.cmd("tabnew")
	end
	S.tab = vim.api.nvim_get_current_tabpage()
	S.new_win = vim.api.nvim_get_current_win()
	vim.cmd("leftabove vsplit")
	S.old_win = vim.api.nvim_get_current_win()
	vim.cmd("topleft 34vsplit")
	S.panel_win = vim.api.nvim_get_current_win()
	setup_panel()
	render_panel()
	M.open_file(1)
	watch()
	refresh(true)
end

-- keep_nvim: only clean up (the tab is already gone), even in popup mode.
function M.close(keep_nvim)
	if not S then
		return
	end
	if popup_mode() and not keep_nvim then
		return vim.cmd("confirm qa")
	end
	local review = S
	S = nil
	if review.timer then
		review.timer:stop()
		review.timer:close()
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_valid(buf) then
			vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
			if vim.api.nvim_buf_get_name(buf):find("^review://") then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
	end
	if review.tab and vim.api.nvim_tabpage_is_valid(review.tab) then
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(review.tab)) do
			vim.api.nvim_win_call(win, function()
				vim.cmd("diffoff")
				vim.wo.winbar = ""
			end)
		end
		if #vim.api.nvim_list_tabpages() > 1 then
			vim.cmd.tabclose(vim.api.nvim_tabpage_get_number(review.tab))
		else -- the only tab: keep the file you were on, drop the panel and old side
			if valid_win(review.new_win) then
				vim.api.nvim_set_current_win(review.new_win)
			end
			vim.cmd("silent! only")
		end
	end
end

------------------------------------------------------------------------------- comments

local function input(title, on_submit)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "acwrite"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].filetype = "markdown"
	vim.api.nvim_buf_set_name(buf, "review-comment://" .. buf)
	local width = math.min(90, vim.o.columns - 6)
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "cursor",
		row = 1,
		col = 0,
		width = width,
		height = 6,
		border = "rounded",
		title = " " .. title .. " ",
		footer = " :w / <C-s> submit · q cancel ",
		footer_pos = "right",
	})
	vim.wo[win].wrap = true
	local function submit()
		local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
		vim.bo[buf].modified = false
		vim.api.nvim_win_close(win, true)
		if text ~= "" then
			on_submit(text)
		end
	end
	vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = submit })
	vim.keymap.set({ "n", "i" }, "<C-s>", function()
		vim.cmd("stopinsert")
		submit()
	end, { buffer = buf })
	vim.keymap.set("n", "q", function()
		vim.bo[buf].modified = false
		vim.api.nvim_win_close(win, true)
	end, { buffer = buf, nowait = true })
	vim.cmd("startinsert")
end

-- Where a comment typed in the current window goes: old side in the base buffer, new side
-- in any working-tree file of the repo (also ones reached by go-to-definition).
local function here()
	if not S then
		notify("No review open (:Review)", vim.log.levels.WARN)
		return
	end
	local buf = vim.api.nvim_get_current_buf()
	local cur = S.files[S.cur]
	if buf == S.old_buf then
		return { file = cur.path, side = "old" }
	end
	if buf == S.new_buf and cur.status == "deleted" then
		return { file = cur.path, side = "new" }
	end
	local path = rel(buf)
	if not path then
		notify("Not a file in the reviewed repo", vim.log.levels.WARN)
		return
	end
	return { file = path, side = "new" }
end

local function add(target, text)
	local f = target.file and (S.files[file_index(target.file) or 0] or { path = target.file, status = "modified" })
	local ok, err = session.ensure(S.session, S.root, S.base, f and { f } or {})
	if not ok then
		return notify(err, vim.log.levels.ERROR)
	end
	session.add(S.session, target, text, function(out, aerr)
		if not out then
			return notify("tuicr: " .. aerr, vim.log.levels.ERROR)
		end
		refresh()
	end)
end

function M.comment(line1, line2)
	local t = here()
	if not t then
		return
	end
	t.line, t.end_line = math.min(line1, line2), math.max(line1, line2)
	local where = t.line == t.end_line and tostring(t.line) or (t.line .. "-" .. t.end_line)
	input(("%s:%s%s"):format(t.file, where, t.side == "old" and " [old]" or ""), function(text)
		add(t, text)
	end)
end

function M.file_comment()
	local t = here()
	if t then
		input(t.file, function(text)
			add({ file = t.file }, text)
		end)
	end
end

function M.note()
	if not S then
		return notify("No review open (:Review)", vim.log.levels.WARN)
	end
	input("review note", function(text)
		add({}, text)
	end)
end

function M.delete()
	local t = here()
	if not t then
		return
	end
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local hits = vim.tbl_filter(function(c)
		return c.path == t.file
			and not (S.gl.posted[c.id] or {}).published
			and (c.side or "new") == t.side
			and c.start_line
			and row >= c.start_line
			and row <= (c.end_line or c.start_line)
	end, S.comments)
	if #hits == 0 then
		return notify("No comment on this line")
	end
	vim.ui.select(hits, {
		prompt = "Delete comment",
		format_item = function(c)
			return ("%s: %s"):format(c.author or "you", (c.content:gsub("\n", " ")))
		end,
	}, function(c)
		if c then
			session.delete(S.session, c.id, function(_, err)
				if err then
					notify("tuicr: " .. err, vim.log.levels.ERROR)
				end
				refresh()
			end)
		end
	end)
end

-- Popup mode: quitting is sending (tuicr-popup builds the prompt when nvim exits).
-- Otherwise build the same prompt via `tuicr-popup --deliver`, paste it into the Claude
-- pane of this tmux session (no Enter), or copy it when there is no single such pane.
function M.send()
	if not S then
		return notify("No review open (:Review)", vim.log.levels.WARN)
	end
	if popup_mode() then
		return vim.cmd("confirm qa")
	end
	local launcher = vim.fn.exepath("tuicr-popup")
	if launcher == "" then
		launcher = vim.fn.expand("~/.local/scripts/tuicr-popup")
	end
	vim.system({ launcher, "--deliver", S.session }, { text = true }, function(r)
		vim.schedule(function()
			local out = vim.trim(r.stdout or "")
			if r.code ~= 0 or out == "" or out:find("^tuicr:") then
				return notify(out ~= "" and out or vim.trim(r.stderr or "send failed"), vim.log.levels.WARN)
			end
			vim.fn.setreg("+", out)
			refresh()
			if not vim.env.TMUX then
				return notify("Review copied to the clipboard")
			end
			local panes = vim.system({ "tmux", "list-panes", "-s", "-F", "#{pane_id} #{pane_current_command}" }, { text = true }):wait()
			local claude = {}
			for id, cmd in (panes.stdout or ""):gmatch("(%%%d+) (%S+)") do
				if cmd == "claude" then
					table.insert(claude, id)
				end
			end
			if #claude ~= 1 then
				return notify(("Review copied to the clipboard (%d Claude panes in this tmux session)"):format(#claude))
			end
			vim.system({ "tmux", "load-buffer", "-b", "review", "-" }, { stdin = out }):wait()
			vim.system({ "tmux", "paste-buffer", "-p", "-d", "-b", "review", "-t", claude[1] }):wait()
			notify("Review pasted into Claude (" .. claude[1] .. "); press Enter there to send")
		end)
	end)
end

-- Post your unposted comments to the MR as drafts, then publish every draft you have on it
-- (also ones made in gitlab.nvim or the web UI) as one review. Agent replies stay local.
function M.publish()
	if not S then
		return notify("No review open (:Review)", vim.log.levels.WARN)
	end
	local root = S.root
	if not S.mr then
		local mr, err = gitlab.for_head(root)
		if not mr then
			return notify("GitLab: " .. err .. " (use :ReviewMR)", vim.log.levels.WARN)
		end
		S.mr, S.gl.mr = mr, mr
		gitlab.save(S.session, S.gl)
	else
		local fresh = gitlab.get(root, S.mr.iid) -- the MR may have moved on since you opened it
		if fresh then
			S.mr, S.gl.mr = fresh, fresh
			gitlab.save(S.session, S.gl)
		end
	end
	local mr = S.mr
	if git.head(root) ~= mr.diff_refs.head_sha then
		return notify(
			("MR !%d head is %s but you have %s checked out: run :ReviewMR %d to update"):format(
				mr.iid,
				mr.diff_refs.head_sha:sub(1, 8),
				(git.head(root) or "?"):sub(1, 8),
				mr.iid
			),
			vim.log.levels.ERROR
		)
	end
	if git.dirty(root) then
		return notify("Uncommitted changes would shift line numbers; commit or stash them first", vim.log.levels.ERROR)
	end
	local pending = vim.tbl_filter(function(c)
		return not is_agent(c) and not S.gl.posted[c.id]
	end, S.comments)
	local base_ok = S.base == mr.diff_refs.base_sha
	for _, c in ipairs(pending) do
		if c.side == "old" and not base_ok then
			c.start_line = nil -- old-side lines are from a different base: post as a quoted note
		end
	end
	local others = #vim.tbl_filter(function(c)
		return c.remote and c.draft
	end, S.remote)
	if #pending == 0 and others == 0 then
		return notify("Nothing to publish")
	end
	local msg = ("Publish to MR !%d: %d comment(s)%s?"):format(
		mr.iid,
		#pending,
		others > 0 and (" plus %d draft(s) already on GitLab"):format(others) or ""
	)
	if vim.fn.confirm(msg, "&Publish\n&Cancel", 2) ~= 1 then
		return
	end
	local files = {}
	for _, f in ipairs(S.files) do
		files[f.path] = f
	end
	local failures = gitlab.post(root, mr, pending, files, function(c, draft_id)
		S.gl.posted[c.id] = { draft_id = draft_id, published = false }
		gitlab.save(S.session, S.gl)
	end)
	local _, perr = gitlab.publish_all(root, mr)
	if perr then
		table.insert(failures, "publish: " .. perr)
	else
		for _, p in pairs(S.gl.posted) do
			p.published = true
		end
		gitlab.save(S.session, S.gl)
	end
	if #failures > 0 then
		notify("Some comments did not publish:\n" .. table.concat(failures, "\n"), vim.log.levels.ERROR)
	else
		notify(("Published to MR !%d: %s"):format(mr.iid, mr.web_url or ""))
	end
	refresh(true)
end

function M.step(d)
	if S then
		M.open_file((S.cur - 1 + d) % #S.files + 1)
	end
end

------------------------------------------------------------------------------- setup

function M.setup()
	vim.api.nvim_set_hl(0, "ReviewComment", { link = "DiagnosticVirtualTextWarn", default = true })
	vim.api.nvim_set_hl(0, "ReviewAgent", { link = "DiagnosticVirtualTextInfo", default = true })
	vim.api.nvim_set_hl(0, "ReviewSent", { link = "Comment", default = true })
	vim.api.nvim_set_hl(0, "ReviewSign", { link = "DiagnosticWarn", default = true })
	vim.api.nvim_set_hl(0, "ReviewRemote", { link = "DiagnosticVirtualTextHint", default = true })

	local cmd = vim.api.nvim_create_user_command
	cmd("Review", function(o)
		M.open(o.args)
	end, { nargs = "?", desc = "Review working tree against HEAD / HEAD~1 / merge-base with [base]" })
	cmd("ReviewComment", function(o)
		M.comment(o.line1, o.line2)
	end, { range = true, desc = "Comment on line or range" })
	cmd("ReviewFile", M.file_comment, { desc = "Comment on the whole file" })
	cmd("ReviewNote", M.note, { desc = "Comment on the whole review" })
	cmd("ReviewDelete", M.delete, { desc = "Delete a comment on this line" })
	cmd("ReviewSend", M.send, { desc = "Send the review to the agent" })
	cmd("ReviewRefresh", function()
		refresh(true)
	end, { desc = "Reload comments (and GitLab threads)" })
	cmd("ReviewMR", function(o)
		M.open_mr(o.args)
	end, { nargs = "?", desc = "Check out and review a GitLab MR" })
	cmd("ReviewPublish", M.publish, { desc = "Publish your comments to the GitLab MR" })
	cmd("ReviewClose", function()
		M.close()
	end, { desc = "Close the review" })

	local map = vim.keymap.set
	map("n", "<leader>co", "<cmd>Review<CR>", { desc = "Open review" })
	map("n", "<leader>cc", "<cmd>ReviewComment<CR>", { desc = "Comment line" })
	map("x", "<leader>cc", ":ReviewComment<CR>", { desc = "Comment range" })
	map("n", "<leader>cf", M.file_comment, { desc = "Comment file" })
	map("n", "<leader>cg", M.note, { desc = "Comment review (general)" })
	map("n", "<leader>cd", M.delete, { desc = "Delete comment" })
	map("n", "<leader>cs", M.send, { desc = "Send review to agent" })
	map("n", "<leader>cm", "<cmd>ReviewMR<CR>", { desc = "Review a GitLab MR" })
	map("n", "<leader>cP", M.publish, { desc = "Publish review to GitLab MR" })
	map("n", "<leader>cn", function()
		M.step(1)
	end, { desc = "Next file" })
	map("n", "<leader>cp", function()
		M.step(-1)
	end, { desc = "Prev file" })
	map("n", "<leader>cq", function()
		M.close()
	end, { desc = "Close review" })

	vim.api.nvim_create_autocmd("TabClosed", {
		callback = function()
			if S and not vim.api.nvim_tabpage_is_valid(S.tab) then
				S.tab = nil
				M.close(true)
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWinEnter", {
		callback = function()
			if S then
				render()
			end
		end,
	})
end

return M
