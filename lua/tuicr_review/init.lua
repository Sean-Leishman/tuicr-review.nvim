-- Code review in nvim, for agent diffs and GitLab MRs. Comments go into a tuicr session, so
-- the rest of the tuicr loop is unchanged: tuicr-popup turns them into a prompt, agents reply
-- with `tuicr review add`, and the replies show up here under your comments.
--
-- A review is a tab: file panel | old (base, read-only) | new (real file: LSP, treesitter).
-- Inside it the diff windows are read-only and take tuicr's single keys (`?` lists them).
local git = require("tuicr_review.git")
local session = require("tuicr_review.session")
local gitlab = require("tuicr_review.gitlab")
local github = require("tuicr_review.github")
local threads = require("tuicr_review.threads")
local picker = require("tuicr_review.picker")
local markdown = require("tuicr_review.markdown")
local all = require("tuicr_review.all")

-- A repo's forge, from its remote's configured host (before url.insteadOf): GitHub for github.com, else GitLab.
local function forge_for(root)
	local url = git.git(root, { "config", "--get", "remote." .. gitlab.remote .. ".url" }, true) or ""
	return url:find("github%.com[:/]") and github or gitlab
end
local forge = gitlab -- the open review's, set only once a review opens

local M = {}
local ns = vim.api.nvim_create_namespace("tuicr_review")
local all_ns = vim.api.nvim_create_namespace("tuicr_review_all") -- the all-files buffer's diff
local group = vim.api.nvim_create_augroup("tuicr_review", { clear = true })
local S -- the open review, or nil
local PANEL_WIDTH = 30

M.config = {
	-- "stacked": one window, removed lines shown above their place (like tuicr's unified view);
	-- "side": old and new side by side. ;d switches.
	-- "all": every file in one buffer. ;f switches.
	layout = "stacked",
	-- Buffer-local keys in the review's windows, taken from tuicr where it has one (`;` is
	-- tuicr's leader). false turns one off.
	keys = {
		comment = "c", -- line, or the visual range; for the agent (;S sends it)
		forge_comment = "gc", -- the same, for the MR/PR (;P publishes it)
		audience = ";a", -- the thread at the cursor: for the agent, or for the MR/PR
		file_comment = "C",
		note = ";c", -- comment on the whole review
		delete = "dd",
		reply = "a",
		edit = "i",
		resolve = "x",
		react = ";r", -- GitLab threads
		upvote = ";+", -- the MR
		fold = "o", -- the thread here, or the code fold when there is none
		fold_all = "O",
		next_comment = "m",
		prev_comment = "M",
		next_file = "}",
		prev_file = "{",
		next_hunk = "]",
		prev_hunk = "[",
		next_commit = ")",
		prev_commit = "(",
		commits = ";l", -- pick a commit from a list
		reviewed = "r",
		refresh = "R",
		focus_next = "<Tab>",
		focus_prev = "<S-Tab>",
		thread = "<CR>", -- the thread at the cursor, comment by comment
		layout = ";d", -- stacked / side by side, like tuicr's :diff
		all_files = ";f", -- every file in one buffer / the file at the cursor
		versions = ";v", -- changes since an earlier version (after a rebase, the next round)
		made = ";m", -- the code as the thread at the cursor was made on
		threads = ";t",
		graph = ";g",
		open_links = ";o", -- images and links in the thread, in the browser
		send = ";S",
		send_thread = ";s", -- just the thread at the cursor
		publish = ";P",
		close = "q",
		help = "?",
	},
	-- Global maps, the older <leader> set. `leader = false` drops all of them.
	leader = {
		open = "<leader>co",
		mr = "<leader>cm",
		comment = "<leader>cc",
		forge_comment = "<leader>cr",
		audience = "<leader>ca",
		file_comment = "<leader>cf",
		note = "<leader>cg",
		delete = "<leader>cd",
		send = "<leader>cs",
		send_thread = "<leader>cS",
		publish = "<leader>cP",
		next_file = "<leader>cn",
		prev_file = "<leader>cp",
		close = "<leader>cq",
	},
}

local function notify(msg, level)
	vim.notify(msg, level or vim.log.levels.INFO, { title = "review" })
end

local function valid_win(win)
	return win and vim.api.nvim_win_is_valid(win)
end

local function valid_buf(buf)
	return buf and vim.api.nvim_buf_is_valid(buf)
end

-- Launched by tuicr-popup: it waits for nvim to exit, then sends the session's comments.
local function popup_mode()
	return vim.env.REVIEW_SESSION_OUT ~= nil and vim.env.REVIEW_SESSION_OUT ~= ""
end

-- One line per review opened (tuicr-popup sends them all when nvim exits).
local function popup_report(text)
	local f = io.open(vim.env.REVIEW_SESSION_OUT, "a")
	if f then
		f:write(text .. "\n")
		f:close()
	end
end

-- Path of a buffer's file in the tree under review: the checkout, or the commit's worktree.
local function rel(buf)
	local name = vim.api.nvim_buf_get_name(buf)
	local root = S and S.view.root
	if root and name:sub(1, #root + 1) == root .. "/" then
		return name:sub(#root + 2)
	end
end

-- One window with removed lines above their place, or old and new side by side.
local function stacked()
	return S.layout == "stacked"
end

-- Every file in one buffer (S.all, see all.lua) is what the diff window shows. Asked of the
-- window, so <C-o> back from a definition is enough to be in it again.
local function in_all()
	return S and S.all and valid_win(S.new_win) and vim.api.nvim_win_get_buf(S.new_win) == S.all.buf
end

-- Is the status column drawing a file's header in the all-files buffer? Its band spans the gutter.
local function on_header()
	local row = in_all() and vim.api.nvim_get_current_buf() == S.all.buf and vim.v.virtnum == 0 and S.all.rows[vim.v.lnum]
	return row and not row.line
end

function M.fold_column()
	return on_header() and "%#ReviewFile# " or "%C%*"
end

-- The diff bar and comment marker for the line the status column is drawing.
local function column(which)
	if vim.v.virtnum ~= 0 or not S or not S[which] then
		return " "
	end
	-- the status column is drawn with its window current
	local rows = S[which][vim.api.nvim_win_get_buf(vim.g.statusline_winid or vim.api.nvim_get_current_win())]
	local mark = rows and rows[vim.v.lnum]
	local hl = type(mark and mark[2]) == "table" and mark[2][1] or (mark and mark[2])
	return mark and ("%#" .. hl .. "#" .. mark[1] .. (on_header() and "%#ReviewFile#" or "%*")) or " "
end

function M.bar()
	return column("bars")
end

-- The line's number: in the all-files buffer, the one it has in its file.
function M.number()
	if vim.v.virtnum ~= 0 then
		return ""
	end
	if S and S.all and vim.api.nvim_get_current_buf() == S.all.buf then
		return tostring((S.all.rows[vim.v.lnum] or {}).line or "")
	end
	return tostring(vim.v.lnum)
end

-- The line's highest-priority sign (diagnostics and the like), 2 cells; not gitsigns'.
local skip_ns = {}
function M.signs()
	if vim.v.virtnum ~= 0 then
		return "  "
	end
	local buf = vim.api.nvim_win_get_buf(vim.g.statusline_winid or vim.api.nvim_get_current_win())
	local row = vim.v.lnum - 1
	local best
	for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, { row, 0 }, { row, -1 }, { type = "sign", details = true })) do
		local d = m[4]
		if d.sign_text and skip_ns[d.ns_id] == nil then
			local name = ""
			for n, id in pairs(vim.api.nvim_get_namespaces()) do
				if id == d.ns_id then
					name = n
				end
			end
			skip_ns[d.ns_id] = name:find("gitsigns") ~= nil
		end
		if d.sign_text and not skip_ns[d.ns_id] and (not best or (d.priority or 0) > (best.priority or 0)) then
			best = d
		end
	end
	if not best then
		return "  "
	end
	local text = vim.fn.strcharpart(best.sign_text, 0, 2)
	text = text .. (" "):rep(math.max(0, 2 - vim.fn.strdisplaywidth(text)))
	return best.sign_hl_group and ("%#" .. best.sign_hl_group .. "#" .. text .. "%*") or text
end

function M.marker()
	return column("markers")
end

-- An author's initial for the marker column ("@Sean-Leishman (you)" -> S).
local function initial(name)
	return ((name or "?"):gsub("^@", ""):match("[%w]") or "?"):upper()
end

local function set_bar(buf, row, glyph, hl)
	S.bars[buf] = S.bars[buf] or {}
	S.bars[buf][row] = S.bars[buf][row] or { glyph, hl }
end

-- Mark the line a thread hangs from; a second thread there shows as a count.
local function set_marker(buf, row, t)
	S.markers[buf] = S.markers[buf] or {}
	local m = S.markers[buf][row]
	if m then
		S.markers[buf][row] = { tostring(math.min(9, (tonumber(m[1]) or 1) + 1)), "ReviewMeta" }
	else
		S.markers[buf][row] = { initial(t.notes[1].author), { threads.author_hl(t.notes[1]), "ReviewBold" } }
	end
end

local function cur_file()
	return S and S.view.files[S.cur]
end

-- The file, side and line a row of a review window shows. No line: a file's header in the
-- all-files buffer. No path: not a file of the tree under review.
local function at_row(buf, row)
	local cur = cur_file()
	if S.all and buf == S.all.buf then
		local r = S.all.rows[row]
		return S.all.files[r.file].path, r.side or "new", r.line
	elseif buf == S.old_buf then
		return cur.path, "old", row
	elseif buf == S.new_buf and cur.status == "deleted" then
		return cur.path, "new", row
	end
	return rel(buf), "new", row
end

-- The row of the all-files buffer showing a line of a file, its header without one; nil when
-- the file is not in it.
local function all_row(path, side, line)
	local a = S.all.at[path]
	local rows = a and a[side or "new"]
	return a and (line and rows[math.max(1, math.min(line, #rows))] or a.head)
end

-- 1-based position of the commit on screen in S.commits; 0 for the whole range.
local function commit_index()
	for i, c in ipairs(S.commits) do
		if c == S.view.commit then
			return i
		end
	end
	return 0
end

------------------------------------------------------------------------------- highlights

local function blend(a, b, pct)
	local function ch(c, shift)
		return math.floor(c / 2 ^ shift) % 256
	end
	local out = 0
	for _, shift in ipairs({ 16, 8, 0 }) do
		local v = ch(a, shift) + (ch(b, shift) - ch(a, shift)) * pct / 100
		out = out + math.floor(v + 0.5) * 2 ^ shift
	end
	return out
end

-- tuicr's catppuccin colours, blended into this colorscheme's background as tuicr does.
local function set_highlights()
	local bg = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg or 0x1e1e2e
	local green, red, yellow, blue, pink, overlay = 0xa6e3a1, 0xf38ba8, 0xf9e2af, 0x89b4fa, 0xf5c2e7, 0x6c7086
	local function hl(name, v)
		v.default = true
		vim.api.nvim_set_hl(0, name, v)
	end
	hl("ReviewAdd", { bg = blend(bg, green, 16) })
	hl("ReviewAddText", { bg = blend(bg, green, 38) })
	hl("ReviewDel", { bg = blend(bg, red, 16) })
	hl("ReviewDelText", { bg = blend(bg, red, 38) })
	hl("ReviewFiller", { fg = blend(bg, overlay, 45) })
	hl("ReviewHunk", { fg = blue, italic = true })
	hl("ReviewFile", { bg = blend(bg, blue, 30), bold = true })
	hl("ReviewFileEdge", { fg = vim.api.nvim_get_hl(0, { name = "ReviewFile", link = false }).bg })
	hl("ReviewOldLabel", { fg = red, bg = blend(bg, red, 22), bold = true })
	hl("ReviewNewLabel", { fg = green, bg = blend(bg, green, 22), bold = true })
	hl("ReviewAddSign", { fg = green })
	hl("ReviewDelSign", { fg = red })
	hl("ReviewStatusAdded", { fg = green })
	hl("ReviewStatusModified", { fg = yellow })
	hl("ReviewStatusDeleted", { fg = red })
	hl("ReviewStatusRenamed", { fg = pink })
	hl("ReviewReviewed", { fg = green })
	hl("ReviewCurrent", { link = "CursorLine" })
	hl("ReviewHeader", { link = "Title" })
	-- tuicr's author palette (cyan, yellow, magenta, blue, light magenta, light cyan) in
	-- catppuccin's shades; you in the colour of your own comments.
	local palette = { 0x89dceb, 0xf9e2af, 0xcba6f7, 0x89b4fa, 0xf5c2e7, 0x94e2d5 }
	for i, colour in ipairs(palette) do
		hl("ReviewAuthor" .. i, { fg = colour })
	end
	hl("ReviewYou", { fg = vim.api.nvim_get_hl(0, { name = "DiagnosticWarn", link = false }).fg or yellow })
	hl("ReviewBody", { link = "Normal" })
	hl("ReviewBold", { bold = true })
	hl("ReviewItalic", { italic = true })
	hl("ReviewLink", { underline = true })
	hl("ReviewInlineCode", { fg = 0xfab387, bg = blend(bg, overlay, 25) })
	hl("ReviewCode", { bg = blend(bg, overlay, 14) })
	hl("ReviewSent", { link = "Comment" })
	hl("ReviewSign", { link = "DiagnosticWarn" })
	hl("ReviewMeta", { link = "Comment" })
	hl("ReviewNew", { fg = yellow, bold = true })
	-- Float titles sit on the border: give them its background, not the editor's.
	local function get(name)
		return vim.api.nvim_get_hl(0, { name = name, link = false })
	end
	local border_bg = get("FloatBorder").bg or get("NormalFloat").bg
	hl("ReviewFloatTitle", { fg = get("FloatTitle").fg, bg = border_bg, bold = get("FloatTitle").bold })
	hl("ReviewFloatFooter", { fg = get("FloatFooter").fg or get("FloatTitle").fg, bg = border_bg })
end

local FLOAT_WINHL = "FloatTitle:ReviewFloatTitle,FloatFooter:ReviewFloatFooter"

local WINHL = {
	old = "DiffAdd:ReviewDel,DiffChange:ReviewDel,DiffText:ReviewDelText,DiffTextAdd:ReviewDelText,DiffDelete:ReviewFiller",
	new = "DiffAdd:ReviewAdd,DiffChange:ReviewAdd,DiffText:ReviewAddText,DiffTextAdd:ReviewAddText,DiffDelete:ReviewFiller",
}

------------------------------------------------------------------------------- threads

-- A thread is drawn in the view it was written in: a comment made on one commit only with
-- that commit, one made on the whole range (and GitLab's, which are on the MR) only there.
-- File and review comments do not depend on line numbers and show everywhere.
local function in_view(t)
	if not t.start_line then
		return true
	end
	if S.view.at then -- the code as a comment was made: the threads made on it
		return t.made ~= nil and t.made.head == S.view.at
	end
	if S.view.commit and (t.remote or not t.commit) then
		-- a thread on the whole range (yours, or the MR's) with one commit on screen: shown
		-- where that commit has the code it is about
		return t.anchor ~= nil and not t.outdated
	end
	if t.remote then
		return true
	end
	if t.commit ~= (S.view.commit and S.view.commit.sha) then
		return false
	end
	-- a range of commits ends at its newest one: the base it was made against tells them apart
	local base = t.commit and t.anchor and t.anchor.base
	return not base or base == S.view.commit.parent
end

local function folded(t)
	if S.folded[t.key] ~= nil then
		return S.folded[t.key]
	end
	if t.unread then
		return false -- an answer you have not read yet: shown, whatever else it is
	end
	return t.resolved == true or t.outdated == true -- as GitLab collapses outdated threads
end

-- Hunks of the file on screen, as vim.diff indices { start_old, count_old, start_new, count_new }.
local function hunks()
	if not (valid_buf(S.old_buf) and valid_buf(S.new_buf)) then
		return {}
	end
	return all.hunks(vim.api.nvim_buf_get_lines(S.old_buf, 0, -1, false), vim.api.nvim_buf_get_lines(S.new_buf, 0, -1, false))
end

-- The line on the other side that rows below `line` on side `from` should line up with.
-- Inside a hunk that is the other side's last line of the hunk (filler follows it).
local function other_line(hs, from, line)
	local fs, fc, ts, tc = 3, 4, 1, 2
	if from == "old" then
		fs, fc, ts, tc = 1, 2, 3, 4
	end
	local delta = 0
	for _, h in ipairs(hs) do
		if h[fc] > 0 and line >= h[fs] and line < h[fs] + h[fc] then
			return h[tc] > 0 and (h[ts] + h[tc] - 1) or h[ts]
		end
		local above = (h[fc] > 0 and h[fs] + h[fc] - 1 < line) or (h[fc] == 0 and h[fs] < line)
		if not above then
			break
		end
		delta = delta + (h[tc] - h[fc])
	end
	return line + delta
end

-- Blank rows below `line` (0: above the first line) so both sides keep scrolling in step.
local function pad(buf, line, n)
	if n <= 0 or not valid_buf(buf) then
		return
	end
	local blank = {}
	for i = 1, n do
		blank[i] = { { "", "Normal" } }
	end
	local last = vim.api.nvim_buf_line_count(buf)
	if line <= 0 then
		vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_lines = blank, virt_lines_above = true })
	else
		vim.api.nvim_buf_set_extmark(buf, ns, math.min(line, last) - 1, 0, { virt_lines = blank })
	end
end

-- The MR's project page, which GitLab's relative upload links hang off.
local function project_url()
	return S.mr and (S.mr.web_url or ""):match("^(.-)/%-/merge_requests/") or nil
end

-- Draw threads into a buffer. Returns { line, n } per block, for padding the other side.
local function draw(buf, list, width)
	local blocks = {}
	if not valid_buf(buf) then
		return blocks
	end
	local n = vim.api.nvim_buf_line_count(buf)
	for _, t in ipairs(list) do
		local lines = threads.lines(t, width, folded(t), { base = project_url(), forge = forge.name })
		if t.start_line then
			local first = math.min(t.start_line, n) - 1
			local last = math.min(t.end_line or t.start_line, n) - 1
			set_marker(buf, last + 1, t)
			vim.api.nvim_buf_set_extmark(buf, ns, last, 0, { virt_lines = lines })
			table.insert(blocks, { line = last + 1, n = #lines })
		else
			vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_lines = lines, virt_lines_above = true })
			table.insert(blocks, { line = 0, n = #lines })
		end
	end
	return blocks
end

-- "@@ -a,b +c,d @@" above each hunk on both sides. Above the first line after a gap, so it
-- sits before the filler and both sides get the same row.
local function draw_hunk_headers(hs)
	for _, h in ipairs(hs) do
		local label = { { { ("@@ -%d,%d +%d,%d @@"):format(h[1], h[2], h[3], h[4]), "ReviewHunk" } } }
		for _, side in ipairs({ { S.old_buf, h[1], h[2] }, { S.new_buf, h[3], h[4] } }) do
			local buf, start, count = side[1], side[2], side[3]
			local n = vim.api.nvim_buf_line_count(buf)
			local row = count > 0 and start - 1 or start
			if row < n then
				vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { virt_lines = label, virt_lines_above = true })
			else
				vim.api.nvim_buf_set_extmark(buf, ns, n - 1, 0, { virt_lines = label })
			end
		end
	end
end

------------------------------------------------------------------------------- panel, winbars

local STATUS_HL = { a = "ReviewStatusAdded", m = "ReviewStatusModified", d = "ReviewStatusDeleted", r = "ReviewStatusRenamed", c = "ReviewStatusAdded" }

-- Threads per file in the view on screen, and the review-level ones.
local function counts()
	local per_file, general = {}, {}
	for _, t in ipairs(S.threads) do
		if t.path and in_view(t) then
			per_file[t.path] = (per_file[t.path] or 0) + 1
		elseif not t.path then
			table.insert(general, t)
		end
	end
	return per_file, general
end

-- Your comments still to go: to the agent (;S) and to the MR/PR (;P, drafts made elsewhere too).
local function outbox()
	local unsent, unpublished = 0, 0
	for _, t in ipairs(S.threads) do
		if t.draft then
			unpublished = unpublished + 1
		end
		for _, n in ipairs(t.notes) do
			if n.mine and n.id and not n.done then
				if t.forge then
					unpublished = unpublished + 1
				elseif not t.resolved then -- a resolved thread is not sent
					unsent = unsent + 1
				end
			end
		end
	end
	return unsent, unpublished
end

-- " 2" for a commit with two threads made on it, else "".
local function commit_threads(c)
	local n = 0
	for _, t in ipairs(S.threads) do
		n = n + (t.commit == c.sha and 1 or 0)
	end
	return n > 0 and (" " .. n) or ""
end

local function clip(text, width)
	if vim.fn.strdisplaywidth(text) <= width then
		return text
	end
	return vim.fn.strcharpart(text, 0, width - 1) .. "…"
end

-- A path cut from the left, whole directories first: files deep in one directory differ in
-- their names, not where they start. Marked with ‹, not …: many fonts (Iosevka) draw … two cells
-- wide, over the character after it. So do ▸ → ✓ ●: keep a space after those.
local function clip_path(path, width)
	local out = path
	while vim.fn.strdisplaywidth(out) > width and path:find("/") do
		path = path:gsub("^[^/]*/", "", 1)
		out = "‹" .. path
	end
	local text, cut = out, 0
	while vim.fn.strdisplaywidth(text) > math.max(width, 1) do -- one at a time: some characters are two cells wide
		cut = cut + 1
		text = "‹" .. vim.fn.strcharpart(out, cut)
	end
	return text
end

local function render_panel()
	if not valid_buf(S.panel_buf) then
		return
	end
	local width = (valid_win(S.panel_win) and vim.api.nvim_win_get_width(S.panel_win) or PANEL_WIDTH) - 1 -- a gap before the divider
	local lines, marks, rows = {}, {}, {}
	local function add(text, hl, row_info)
		table.insert(lines, clip(text, width))
		if hl then
			table.insert(marks, { #lines - 1, 0, -1, hl })
		end
		rows[#lines] = row_info
	end
	if S.mr then
		add(("MR %s%d %s"):format(forge.mark, S.mr.iid, S.mr.title or ""), "ReviewHeader")
		add(("@%s %s → %s"):format(S.mr.author or "?", S.mr.source_branch or "?", S.mr.target_branch or "?"), "ReviewMeta")
		add(("↗ open %s%d in %s"):format(forge.mark, S.mr.iid, forge.name), "ReviewLink", { url = S.mr.web_url })
		local reactions = threads.reaction_text(S.mr_reactions)
		if reactions ~= "" then
			add(reactions)
		end
	else
		add("Review " .. (S.spec ~= "" and S.spec or "working tree"), "ReviewHeader")
		add("base " .. S.base:sub(1, 8), "ReviewMeta")
	end
	local unread = 0
	for _, t in ipairs(S.threads) do
		unread = unread + (t.unread or 0)
	end
	if unread > 0 then
		add(("%d new %s  m next"):format(unread, unread == 1 and "reply" or "replies"), "ReviewNew")
	end
	local unsent, unpublished = outbox()
	if unsent > 0 then
		add(("%d for the agent  %s sends"):format(unsent, M.config.keys.send or ":ReviewSend"), "ReviewSign")
	end
	if unpublished > 0 then
		add(("%d for %s  %s publishes"):format(unpublished, forge.name, M.config.keys.publish or ":ReviewPublish"), "ReviewSign")
	end
	if S.loading then
		add(("loading %s threads …"):format(forge.name), "ReviewMeta")
	end
	if S.view.since or S.view.at then
		add("")
		add(S.view.since and ("● since %s %s"):format(S.view.since.label, S.view.since.sha:sub(1, 8)) or ("● as commented on " .. S.view.at:sub(1, 8)), "ReviewCurrent")
		add("  ( / ) back to the commits", "ReviewMeta")
	end
	if #S.commits > 1 then
		add("")
		add(("Commits %d  ( ) %s V+<CR>"):format(#S.commits, M.config.keys.commits or ""), "ReviewHeader")
		add((S.view.commit and "  " or "● ") .. "all commits", S.view.commit == nil and "ReviewCurrent" or nil, { commit = 0 })
		local range = S.view.commit and S.view.commit.range
		for i, c in ipairs(S.commits) do
			local current = S.view.commit == c or (range and i >= range[1] and i <= range[2])
			local n = commit_threads(c) -- kept in sight: the subject gives way
			add(clip(("%s%s %s"):format(current and "● " or "  ", c.change or c.sha:sub(1, 8), c.subject), width - #n) .. n, current and "ReviewCurrent" or nil, { commit = i })
			if n ~= "" then
				local len = #lines[#lines]
				table.insert(marks, { #lines - 1, len - #n, len, "ReviewSign" })
			end
		end
	end
	local per_file, general = counts()
	local reviewed = 0
	for _, f in ipairs(S.view.files) do
		if S.meta.reviewed[f.path] then
			reviewed = reviewed + 1
		end
	end
	add("")
	add(("Files %d/%d reviewed"):format(reviewed, #S.view.files), "ReviewHeader")
	for i, f in ipairs(S.view.files) do
		local letter = f.status:sub(1, 1)
		local name = f.status == "renamed" and (f.old_path .. " → " .. f.path) or f.path
		local n = per_file[f.path] and (" " .. per_file[f.path]) or ""
		local check = S.meta.reviewed[f.path] and "✓" or " "
		local lead = i == S.cur and "▌" or " "
		local text = ("%s%s %s %s%s"):format(lead, letter:upper(), check, clip_path(name, width - 5 - #n), n)
		add(text, i == S.cur and "ReviewCurrent" or nil, { file = i })
		table.insert(marks, { #lines - 1, #lead, #lead + 1, STATUS_HL[letter] })
		if check ~= " " then
			table.insert(marks, { #lines - 1, #lead + 2, #lead + 2 + #check, "ReviewReviewed" })
		end
		if n ~= "" then
			local len = #lines[#lines]
			table.insert(marks, { #lines - 1, len - #n, len, "ReviewSign" })
		end
	end
	if #general > 0 then
		add("")
		add(("General %d  ;t"):format(#general), "ReviewHeader")
		for _, t in ipairs(general) do
			local first = t.notes[1]
			add(("  %s: %s"):format(first.author, (first.body:gsub("%s+", " "))), nil, { thread = t })
		end
	end
	add("")
	add("? keys", "ReviewMeta")
	S.panel_rows = rows
	local in_panel = vim.api.nvim_get_current_win() == S.panel_win
	local cursor = valid_win(S.panel_win) and vim.api.nvim_win_get_cursor(S.panel_win)
	vim.bo[S.panel_buf].modifiable = true
	vim.api.nvim_buf_set_lines(S.panel_buf, 0, -1, false, lines)
	vim.bo[S.panel_buf].modifiable = false
	-- Rewriting the lines moves the panel's cursor: keep it where you left it while you are in
	-- the panel, else on the file on screen, so <Tab> back lands there.
	if cursor then
		local row = math.min(cursor[1], #lines)
		if not in_panel then
			for r, info in pairs(rows) do
				if info.file == S.cur then
					row = r
				end
			end
		end
		vim.api.nvim_win_set_cursor(S.panel_win, { row, 0 })
	end
	vim.api.nvim_buf_clear_namespace(S.panel_buf, ns, 0, -1)
	for _, m in ipairs(marks) do
		local row, from, to, hl = m[1], m[2], m[3], m[4]
		if to == -1 then
			vim.api.nvim_buf_set_extmark(S.panel_buf, ns, row, 0, { line_hl_group = hl })
		else
			pcall(vim.api.nvim_buf_set_extmark, S.panel_buf, ns, row, from, { end_col = to, hl_group = hl })
		end
	end
end

local function esc(s)
	return (s:gsub("%%", "%%%%"))
end

local function set_winbars()
	local f = cur_file()
	if not f then
		return
	end
	local per_file = counts()
	local label
	if S.view.commit and S.view.commit.range then
		local r = S.view.commit.range
		label = ("commits %d-%d of %d"):format(r[1], r[2], #S.commits)
	elseif S.view.commit then
		local i = commit_index()
		label = ("commit %s %d/%d"):format(S.view.commit.change or S.view.commit.sha:sub(1, 8), i, #S.commits)
	else
		local n = #S.commits
		label = S.mr and ("MR %s%d"):format(forge.mark, S.mr.iid)
			or (n == 0 and "uncommitted changes")
			or ("all %s%s"):format(n == 1 and "1 commit" or (n .. " commits"), S.dirty and " + uncommitted" or "")
	end
	if S.view.since then
		label = ("since %s %s"):format(S.view.since.label, S.view.since.sha:sub(1, 8))
	elseif S.view.at then
		label = "as commented on " .. S.view.at:sub(1, 8)
	end
	local info = ("[%d/%d]%s%s · %s"):format(
		S.cur,
		#S.view.files,
		S.meta.reviewed[f.path] and " ✓" or "",
		per_file[f.path] and (" · " .. per_file[f.path] .. " thread" .. (per_file[f.path] == 1 and "" or "s")) or "",
		label
	)
	if valid_win(S.old_win) then
		local base = S.view.base:sub(1, 8)
		local name = clip_path(f.old_path or f.path, vim.api.nvim_win_get_width(S.old_win) - #(" old  " .. base .. ": "))
		vim.wo[S.old_win].winbar = ("%%#ReviewOldLabel# old %%* %%#Comment#%s:%%*%s"):format(base, esc(name))
	end
	if valid_win(S.new_win) then
		local sides = in_all() and "%%#ReviewNewLabel# all files %%*"
			or (stacked() and "%%#ReviewOldLabel# old %%*%%#ReviewNewLabel# new %%*" or "%%#ReviewNewLabel# new %%*")
		local buf, name = vim.api.nvim_win_get_buf(S.new_win), f.path .. (f.status == "deleted" and " (deleted)" or "")
		if buf ~= S.new_buf then -- gd left the review's files
			name, info = rel(buf) or vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":~"), "not in this review"
		end
		-- The path gives way to the rest, but never its last part; then the rest is cut (%<).
		local room = vim.api.nvim_win_get_width(S.new_win) - #(in_all() and " all files   " or stacked() and " old  new   " or " new   ")
		local least = math.min(room, vim.fn.strdisplaywidth("‹" .. vim.fs.basename(name)))
		name = clip_path(name, math.max(least, room - vim.fn.strdisplaywidth(info) - 1))
		vim.wo[S.new_win].winbar = (sides .. " %s %%=%%#Comment#%s %%<"):format(esc(name), esc(info))
	end
	if valid_win(S.panel_win) then
		vim.wo[S.panel_win].winbar = "%#Comment# files%*"
	end
end

------------------------------------------------------------------------------- render

-- Draw every thread: new-side ones in whatever buffer has that file of the tree under review
-- loaded (so they follow you through LSP jumps), old-side ones in the base buffer on screen.
-- The stacked diff, drawn into the real file: each hunk's removed lines above where they
-- were, as code on red with their old numbers in the gutter, and its added lines on green
-- with a bar, the changed part of a changed line stronger, as in tuicr's unified view.
-- Virtual text gives a tab one cell, or the width to the window's next tab stop, gutter
-- included: expand tabs as the buffer would. Returns the width drawn.
local function untab(chunks, ts)
	local col = 0
	for _, c in ipairs(chunks) do
		local parts = vim.split(c[1], "\t", { plain = true })
		local out = parts[1]
		col = col + vim.fn.strdisplaywidth(parts[1])
		for i = 2, #parts do
			local pad = ts - col % ts
			out = out .. (" "):rep(pad) .. parts[i]
			col = col + pad + vim.fn.strdisplaywidth(parts[i])
		end
		c[1] = out
	end
	return col
end

-- The part of a changed line that differs: common start and end trimmed.
local function changed(a, b)
	local p = 0
	while p < #a and p < #b and a:byte(p + 1) == b:byte(p + 1) do
		p = p + 1
	end
	local q = 0
	while q < #a - p and q < #b - p and a:byte(#a - q) == b:byte(#b - q) do
		q = q + 1
	end
	return p + 1, #a - q, p + 1, #b - q -- old from, to; new from, to
end

-- Colour a whole line. Not line_hl_group: that covers the changed part's stronger colour.
local function mark_changed(buf, space, row, hl)
	vim.api.nvim_buf_set_extmark(buf, space, row - 1, 0, { end_row = row, hl_group = hl, hl_eol = true, priority = 50, strict = false })
end

local function draw_stacked(hs)
	local buf, win = S.new_buf, S.new_win
	if not (valid_buf(buf) and valid_buf(S.old_buf) and valid_win(win)) then
		return
	end
	local old = vim.api.nvim_buf_get_lines(S.old_buf, 0, -1, false)
	local new = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local n = #new
	local lang = markdown.language("", vim.bo[S.old_buf].filetype)
	-- textoff is as of the last redraw: after a file switch the status column (numbers,
	-- signs) may not have been laid out for this buffer yet.
	vim.cmd("redraw")
	local info = vim.fn.getwininfo(win)[1]
	local gutter, width = info.textoff, info.width - info.textoff
	for _, h in ipairs(hs) do
		local os_, oc, ns_, nc = h[1], h[2], h[3], h[4]
		local removed, strong = {}, {}
		for k = 1, oc do
			removed[k] = old[os_ + k - 1] or ""
			local partner = k <= nc and new[ns_ + k - 1]
			if partner then
				local of, ot, nf, nt = changed(removed[k], partner)
				strong[k] = { of, ot }
				if nt >= nf then
					vim.api.nvim_buf_set_extmark(buf, ns, ns_ + k - 2, nf - 1, { end_col = nt, hl_group = "ReviewAddText", priority = 120 })
				end
			end
		end
		local code = markdown.highlight(removed, lang, function(i, c)
			local st = strong[i]
			return (st and c >= st[1] and c <= st[2]) and "ReviewDelText" or "ReviewDel"
		end, function(i)
			-- no treesitter highlights for this language here: the old file's regex syntax
			return vim.api.nvim_buf_call(S.old_buf, function()
				local row, groups = os_ + i - 1, {}
				for c = 1, #removed[i] do
					local id = vim.fn.synIDtrans(vim.fn.synID(row, c, 1))
					groups[c] = id > 0 and vim.fn.synIDattr(id, "name") or false
				end
				return groups
			end)
		end)
		local blank = (" "):rep(gutter)
		local virt = { { { blank, "Normal" }, { ("@@ -%d,%d +%d,%d @@"):format(os_, oc, ns_, nc), "ReviewHunk" } } }
		for k, chunks in ipairs(code) do
			local num = tostring(os_ + k - 1)
			-- as the status column lays out a line: number, space, a sign slot (2), marker,
			-- space, bar
			local line = { { (" "):rep(math.max(0, gutter - 6 - #num)) .. num .. "     ", "LineNr" }, { "▌", "ReviewDelSign" } }
			local drawn = untab(chunks, vim.bo[buf].tabstop)
			vim.list_extend(line, chunks)
			table.insert(line, { (" "):rep(math.max(0, width - drawn)), "ReviewDel" })
			table.insert(virt, line)
		end
		local row = nc > 0 and ns_ - 1 or ns_ -- above a hunk's first new line, or the line after a deletion
		if row < n then
			vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { virt_lines = virt, virt_lines_above = true, virt_lines_leftcol = true })
		else
			vim.api.nvim_buf_set_extmark(buf, ns, math.max(0, n - 1), 0, { virt_lines = virt, virt_lines_leftcol = true })
		end
		for k = ns_, ns_ + nc - 1 do
			mark_changed(buf, ns, k, "ReviewAdd")
			set_bar(buf, k, "▌", "ReviewAddSign")
		end
	end
end

-- The all-files buffer's own marks, which only change with the code: file headers, hunk
-- headers, removed and added lines.
local function draw_all_diff(a)
	a.bars = {}
	local function mark(row, col, opts)
		vim.api.nvim_buf_set_extmark(a.buf, all_ns, row - 1, col, opts)
	end
	for _, f in ipairs(a.files) do
		local file = a.at[f.path]
		local note = (f.status == "renamed" and "renamed from " .. f.old_path) or (f.status ~= "modified" and f.status) or ""
		mark(file.head, 0, { line_hl_group = "ReviewFile", virt_text = { { note .. (file.binary and " binary" or ""), STATUS_HL[f.status:sub(1, 1)] } }, hl_mode = "combine" })
		-- Half a line more above and below, after a blank one: files stand apart when scrolling.
		local function edge(half)
			return { { half:rep(500), "ReviewFileEdge" } } -- cut at the window's edge
		end
		if file.head > 1 then
			mark(file.head, 0, { virt_lines = { { { "" } }, edge("▄") }, virt_lines_above = true, virt_lines_leftcol = true })
		end
		mark(file.head, 0, { virt_lines = { edge("▀") }, virt_lines_leftcol = true, right_gravity = false }) -- so it comes before a thread there
		for _, hunk in ipairs(file.hunks) do
			local h = hunk.h
			mark(hunk.from, 0, { virt_lines = { { { ("@@ -%d,%d +%d,%d @@"):format(h[1], h[2], h[3], h[4]), "ReviewHunk" } } }, virt_lines_above = true })
			for row = hunk.from, hunk.to do
				local removed = a.rows[row].side == "old"
				mark_changed(a.buf, all_ns, row, removed and "ReviewDel" or "ReviewAdd")
				a.bars[row] = { "▌", removed and "ReviewDelSign" or "ReviewAddSign" }
			end
			for row = hunk.from, hunk.from + math.min(h[2], h[4]) - 1 do
				local of, ot, nf, nt = changed(a.lines[row], a.lines[row + h[2]])
				mark(row, of - 1, { end_col = ot, hl_group = "ReviewDelText", priority = 120 })
				mark(row + h[2], nf - 1, { end_col = nt, hl_group = "ReviewAddText", priority = 120 })
			end
		end
	end
end

-- Where each hunk starts in the new file (a deletion: the line after it).
local function hunk_rows()
	if in_all() then
		local rows = {}
		for _, f in ipairs(S.all.files) do
			for _, hunk in ipairs(S.all.at[f.path].hunks) do
				table.insert(rows, hunk.from)
			end
		end
		return rows
	end
	local rows, n = {}, valid_buf(S.new_buf) and vim.api.nvim_buf_line_count(S.new_buf) or 1
	for _, h in ipairs(hunks()) do
		table.insert(rows, math.max(1, math.min(n, h[4] > 0 and h[3] or h[3] + 1)))
	end
	return rows
end

-- Fold the unchanged code more than a few lines from any hunk, as diff mode does.
local function fold_unchanged()
	local n = vim.api.nvim_buf_line_count(S.new_buf)
	local context = tonumber(vim.o.diffopt:match("context:(%d+)")) or 6
	local keep = {}
	local function near(from, to, first, last)
		for r = math.max(first, from - context), math.min(last, to + context) do
			keep[r] = true
		end
	end
	if in_all() then
		for _, a in pairs(S.all.at) do
			keep[a.head] = true
			for _, hunk in ipairs(a.hunks) do
				near(hunk.from, hunk.to, a.head, a.last)
			end
		end
	else
		for _, h in ipairs(hunks()) do
			near(h[4] > 0 and h[3] or h[3] + 1, h[4] > 0 and (h[3] + h[4] - 1) or h[3], 1, n)
		end
	end
	vim.api.nvim_win_call(S.new_win, function()
		vim.wo.foldmethod, vim.wo.foldenable = "manual", true
		vim.cmd("silent! normal! zE")
		local start
		for r = 1, n + 1 do
			if r <= n and not keep[r] then
				start = start or r
			elseif start then
				if r - start > 1 then
					vim.cmd(("silent! %d,%dfold"):format(start, r - 1))
				end
				start = nil
			end
		end
	end)
end

local pane -- the threads pane, when open (see M.pane)
local draw_pane -- redrawn with everything else (defined with the pane below)
local graph_pane -- the call graph, in the threads pane's place (see M.graph)
local draw_graph -- redrawn with everything else (defined with M.graph)

-- While the graph is open, files go in its order (callees first), also when the list is
-- reloaded; the rest keep theirs, after.
local function graph_order(files)
	local rank = graph_pane and graph_pane.rank
	if not rank then
		return files
	end
	local was = {}
	for i, f in ipairs(files) do
		was[f] = i
	end
	table.sort(files, function(a, b)
		local ra, rb = rank[a.path] or math.huge, rank[b.path] or math.huge
		if ra ~= rb then
			return ra < rb
		end
		return was[a] < was[b]
	end)
	return files
end
local goto_thread -- defined with the thread list

-- The lines of one side of a file under review; nil when they are not at hand (the old side
-- of a file not on screen, a file not in the tree).
local function code_of(path, side)
	if side == "old" then
		if in_all() then
			return S.all.at[path] and S.all.at[path].text.old
		end
		local cur = cur_file()
		return cur and cur.path == path and valid_buf(S.old_buf) and vim.api.nvim_buf_get_lines(S.old_buf, 0, -1, false) or nil
	end
	local file = S.view.root .. "/" .. path
	local buf = vim.fn.bufnr(file)
	if buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) then
		return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	elseif vim.fn.filereadable(file) == 1 then -- not open: from disk, so publishing sees moves too
		return vim.tbl_map(function(l)
			return (l:gsub("\r$", "")) -- as a buffer has it
		end, vim.fn.readfile(file))
	end
end

-- Comments follow the code they were made on, as GitLab's do: when the lines at a comment
-- no longer hold what it was made on, it moves to the nearest place that does; when they
-- are nowhere, the thread is outdated (and folded, with where it was made).
local function follow_code(list)
	if S.view.at then
		return -- the code as it was: comments sit where they were made
	end
	local text = {}
	local function lines_of(t)
		local key = (t.side == "old" and "old:" or "new:") .. t.path
		if text[key] == nil then
			text[key] = code_of(t.path, t.side) or false
		end
		return text[key]
	end
	for _, t in ipairs(list) do
		local a = t.anchor
		local lines = a and a.lines and #a.lines > 0 and t.start_line and in_view(t) and lines_of(t)
		if lines == false and t.side ~= "old" and (t.remote or (S.view.commit and not t.commit)) then
			t.outdated = true -- the file is not in the tree on screen
		elseif lines then
			local n = #a.lines
			local function holds(row)
				for k = 1, n do
					if lines[row + k - 1] ~= a.lines[k] then
						return false
					end
				end
				return true
			end
			if not holds(t.start_line) then
				local best
				for row = 1, #lines - n + 1 do
					if lines[row] == a.lines[1] and holds(row) and (not best or math.abs(row - t.start_line) < math.abs(best - t.start_line)) then
						best = row
					end
				end
				if best then
					t.stored = t.stored or { t.start_line, t.end_line } -- where replies are kept, so they stay in the thread
					t.start_line, t.end_line = best, best + n - 1
				else
					t.outdated = true
				end
			end
		end
	end
end

local function render()
	if not S then
		return
	end
	S.threads = threads.build({
		comments = S.comments,
		remote = S.remote,
		delivered = S.delivered,
		posted = S.gl.posted,
		me = S.me,
		parents = S.thread_state.parents,
		resolved = S.thread_state.resolved,
		anchors = S.thread_state.anchors,
		seen = S.thread_state.seen,
		audience = S.thread_state.audience,
		forge = forge.name,
		linked = S.linked,
		mr = S.mr,
	})
	for _, t in ipairs(S.threads) do
		if t.remote and t.at then -- kept between draws: back to where the forge has it
			t.start_line, t.end_line, t.stored = t.at[1], t.at[2], nil
			t.outdated = not t.anchor and t.at[3] or nil -- with its code known, follow_code decides
		end
		if t.anchor and t.start_line and not t.remote then
			t.made = { head = t.anchor.head, tree = t.anchor.tree, base = t.anchor.base, uncommitted = t.anchor.uncommitted, start_line = t.start_line, end_line = t.end_line }
		elseif S.view.at and t.made and t.made.start_line then
			t.start_line, t.end_line = t.made.start_line, t.made.end_line -- GitLab's original position
		end
	end
	follow_code(S.threads)
	S.bars, S.markers = {}, {}
	local cur = cur_file()
	-- Narrow windows still get readable lines; the rest runs off the edge like long code does.
	local width = math.max(40, math.min(100, (valid_win(S.new_win) and vim.api.nvim_win_get_width(S.new_win) or 80) - 8))
	local by_path, old = {}, {}
	for _, t in ipairs(S.threads) do
		if t.path and in_view(t) then
			if t.side == "old" then
				if cur and t.path == (cur.path) then
					table.insert(old, t)
				end
			else
				by_path[t.path] = by_path[t.path] or {}
				table.insert(by_path[t.path], t)
			end
		end
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and buf ~= S.panel_buf then
			vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
		end
	end
	if in_all() then
		local buf = S.all.buf
		S.bars[buf] = S.all.bars
		for _, t in ipairs(S.threads) do
			local row = t.path and in_view(t) and all_row(t.path, t.side, t.start_line and t.end_line)
			if row then
				if t.start_line then
					set_marker(buf, row, t)
				end
				vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { virt_lines = threads.lines(t, width, folded(t), { base = project_url(), forge = forge.name }) })
			end
		end
		render_panel()
		set_winbars()
		draw_pane()
		draw_graph()
		return
	end
	local new_blocks
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local path = vim.api.nvim_buf_is_loaded(buf) and rel(buf)
		if path and by_path[path] then
			local blocks = draw(buf, by_path[path], width)
			if buf == S.new_buf then
				new_blocks = blocks
			end
		end
	end
	if cur and cur.status == "deleted" and valid_buf(S.new_buf) then
		new_blocks = draw(S.new_buf, by_path[cur.path] or {}, width)
	end
	if stacked() then
		-- old-side threads under the new line their old line lands on
		local hs = hunks()
		local moved = vim.tbl_map(function(t)
			local line = other_line(hs, "old", t.end_line)
			return vim.tbl_extend("force", t, { start_line = math.max(1, line), end_line = math.max(1, line) })
		end, old)
		if valid_buf(S.new_buf) and #moved > 0 then
			for _, t in ipairs(moved) do
				vim.api.nvim_buf_set_extmark(S.new_buf, ns, t.end_line - 1, 0, { virt_lines = threads.lines(t, width, folded(t), { base = project_url(), forge = forge.name }) })
				set_marker(S.new_buf, t.end_line, t)
			end
		end
		draw_stacked(hs)
		render_panel()
		set_winbars()
		draw_pane()
		draw_graph()
		return
	end
	local old_blocks = draw(S.old_buf, old, width)
	if valid_buf(S.old_buf) and valid_buf(S.new_buf) then
		local hs = hunks()
		for _, h in ipairs(hs) do
			for k = h[1], h[1] + h[2] - 1 do
				set_bar(S.old_buf, k, "▌", "ReviewDelSign")
			end
			for k = h[3], h[3] + h[4] - 1 do
				set_bar(S.new_buf, k, "▌", "ReviewAddSign")
			end
		end
		draw_hunk_headers(hs)
		for _, b in ipairs(new_blocks or {}) do
			pad(S.old_buf, b.line == 0 and 0 or other_line(hs, "new", b.line), b.n)
		end
		for _, b in ipairs(old_blocks) do
			pad(S.new_buf, b.line == 0 and 0 or other_line(hs, "old", b.line), b.n)
		end
	end
	render_panel()
	set_winbars()
	draw_pane()
	draw_graph()
end

------------------------------------------------------------------------------- data

local apply_remote

-- GitLab threads and drafts for the MR under review (your own published comments are shown
-- once, as your local comment), loaded in the background: the calls run in parallel and
-- done() runs when they are all back.
local function load_remote(done)
	if not (S and S.mr) then
		return done()
	end
	local review = S
	S.loading = true
	render_panel()
	forge.load_remote(S.root, S.mr, S.me, function(got)
		if S == review then
			S.loading = nil
			apply_remote(got)
			done()
		end
	end)
end

-- Turn what load_remote fetched into threads.
apply_remote = function(got)
	local mr = S.mr
	local remote = {}
	-- Your published comments, to show each once as your local thread: by the id the forge
	-- keeps of the draft (GitHub: the comment's node id, or the review its body went into),
	-- else by text, one discussion per comment even when two say the same.
	local mine, by_draft, taken = {}, {}, {}
	for _, c in ipairs(S.comments) do
		local p = S.gl.posted[c.id]
		if p and p.published then
			local text = vim.trim(c.content)
			mine[text] = mine[text] or {}
			table.insert(mine[text], c.id)
			local review = tostring(p.draft_id):match("^body:([^:]+):")
			local key = review and ("review:" .. review) or tostring(p.draft_id)
			by_draft[key] = by_draft[key] or c.id
		end
	end
	local function take(text)
		for _, id in ipairs(mine[text or ""] or {}) do
			if not taken[id] then
				return id
			end
		end
	end
	local linked, code = {}, {}
	local function anchor(t, pos)
		if not pos or not pos.new_path then
			return t
		end
		local side = pos.new_line and "new" or (pos.old_line and "old" or nil)
		local line = pos.new_line or pos.old_line
		local first = line
		local lr = pos.line_range
		if lr and lr.start then
			first = (side == "new" and lr.start.new_line or lr.start.old_line) or line
		end
		t.path, t.side, t.start_line, t.end_line = pos.new_path, side, first, line
		t.outdated = pos.head_sha ~= mr.diff_refs.head_sha
		t.at = { first, line, t.outdated }
		-- the code it is on, so it follows that code like your own comments (and into a commit's view)
		local sha, path = side == "old" and pos.base_sha or pos.head_sha, side == "old" and (pos.old_path or pos.new_path) or pos.new_path
		if first and sha then
			code[sha .. ":" .. path] = code[sha .. ":" .. path] or git.show(S.root, sha, path)
			local lines = vim.list_slice(code[sha .. ":" .. path], first, line)
			t.anchor = #lines > 0 and { lines = lines } or nil
		end
		return t
	end
	S.me = S.me or (got.me and got.me.username)
	local reactions = got.reactions or { mr = {}, notes = {} }
	S.mr_reactions = reactions.mr
	local discussions = got.discussions
	if not discussions then
		notify(forge.name .. ": " .. tostring(got.discussions_err), vim.log.levels.WARN)
	end
	if #(discussions or {}) >= 100 then
		notify(("%s: only the first 100 threads are loaded; the rest are not shown"):format(forge.name), vim.log.levels.WARN)
	end
	for _, d in ipairs(discussions or {}) do
		local notes = vim.tbl_filter(function(n)
			return not n.system
		end, d.notes or {})
		local first = notes[1]
		if first then
			local body = vim.trim(first.body or "")
			-- Your comment as posted, after a `file:line` quote, or with your replies after it.
			local own = by_draft[first.node_id or ""] or by_draft[d.id]
			own = (own and not taken[own]) and own or take(body) or take(body:match("^`[^\n]*`\n\n(.*)$"))
			for text in pairs(mine) do
				if not own and vim.startswith(body, text .. "\n\n") then
					own = take(text)
				end
			end
			if own then
				taken[own] = true
			end
			local replies = {}
			for i, n in ipairs(notes) do
				local yours = n.author.username == S.me
				replies[i] = {
					kind = yours and "user" or "remote",
					yours = yours,
					author = "@" .. n.author.username .. (yours and " (you)" or ""),
					body = n.body,
					time = n.created_at,
					tags = {},
					note_id = n.id,
					reactions = reactions.notes[n.id],
				}
			end
			if own then -- your comment: shown as your local thread, with GitLab's replies in it
				linked[own] = {
					id = d.id,
					note_id = first.id,
					body = first.body,
					reactions = reactions.notes[first.id],
					resolvable = first.resolvable,
					resolved = first.resolved,
					replies = vim.list_slice(replies, 2),
				}
			else
				local op = first.original_position
				local t = {
					key = "gl:" .. d.id,
					id = d.id,
					note_id = first.id,
					made = op and op.head_sha and {
						head = op.head_sha,
						base = op.base_sha,
						start_line = op.new_line or op.old_line,
						end_line = op.new_line or op.old_line,
					} or nil,
					remote = true,
					resolvable = first.resolvable,
					resolved = first.resolved,
					notes = replies,
				}
				table.insert(remote, anchor(t, first.position))
			end
		end
	end
	local posted_ids = {}
	for _, p in pairs(S.gl.posted) do
		posted_ids[p.draft_id] = true
	end
	for _, dn in ipairs(got.drafts or {}) do
		if not posted_ids[dn.id] then
			local t = { key = "gld:" .. dn.id, remote = true, draft = true, notes = { { kind = "user", author = S.me and ("@" .. S.me .. " (you)") or "you", body = dn.note or "", tags = {} } } }
			table.insert(remote, anchor(t, dn.position))
		end
	end
	S.remote, S.linked = remote, linked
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
			list = {} -- the session file was removed by hand, or tuicr failed: draw no comments
		end
		table.sort(list, function(a, b) -- replies after what they answer
			return (a.created_at or "") < (b.created_at or "")
		end)
		S.meta = session.meta(S.session)
		S.thread_state = session.thread_state(S.session)
		for _, c in ipairs(list) do
			c.commit = S.meta.commit[c.id]
		end
		S.comments, S.delivered = list, session.delivered()
		S.gl = forge.load(S.session)
		render()
		if with_remote == true then
			load_remote(render)
		end
	end)
end

-- The code changed under the review (Claude or you edited, committed, rebased): reload the
-- buffers, move a named base along with a rebase, and redo the file list and diff in place.
local function on_tree_change(head)
	for _, b in ipairs(vim.api.nvim_list_bufs()) do
		local name = vim.api.nvim_buf_get_name(b)
		if vim.api.nvim_buf_is_loaded(b) and not vim.bo[b].modified and name:sub(1, #S.root + 1) == S.root .. "/" then
			vim.api.nvim_buf_call(b, function()
				vim.cmd("setlocal autoread | silent! checktime " .. b .. " | setlocal autoread<")
			end)
		end
	end
	S.dirty = git.uncommitted(S.root)
	if head ~= S.head then
		S.head = head
		if S.spec ~= "" and not S.spec:match("^HEAD") and not S.mr then
			S.base = git.resolve_base(S.root, S.spec) or S.base
		end
		S.commits = git.commits(S.root, S.base, head) or {}
		session.add_version(S.session, head, S.base)
	end
	local files = git.changed_files(S.root, S.base)
	if not files or #files == 0 then
		return render()
	end
	S.files = files
	session.ensure(S.session, S.root, S.base, files)
	if S.view.commit or S.view.at then
		return render() -- a commit, or the code as it was: fixed in time
	end
	local path = cur_file() and cur_file().path
	if S.view.since then
		S.view.files = M.since_files(S.view.since) or S.view.files
	else
		S.view = { root = S.root, base = S.base, files = graph_order(files) }
	end
	local i = 1
	for k, f in ipairs(S.view.files) do
		if f.path == path then
			i = k
		end
	end
	M.open_file(i, i == S.cur or in_all())
end

-- Poll the working tree in the background: what git reports changed, HEAD, and when the
-- review's files were last written (an already-changed file changing again).
local function tree_signature(status)
	local sig = { status }
	for _, f in ipairs(S.files) do
		local st = vim.uv.fs_stat(S.root .. "/" .. f.path)
		table.insert(sig, st and (st.mtime.sec .. "." .. st.mtime.nsec) or "-")
	end
	return table.concat(sig, "\0")
end

local function poll_tree()
	if S.polling then
		return
	end
	S.polling = true
	local review = S
	local cmd, head_of = git.tree_cmd(S.root)
	vim.system(cmd, { text = true }, function(r)
		vim.schedule(M.guard(function()
			review.polling = false
			if S ~= review or r.code ~= 0 then
				return
			end
			local sig = tree_signature(r.stdout)
			if sig ~= S.tree then
				S.tree = sig
				on_tree_change(head_of(r.stdout) or S.head)
			end
		end))
	end)
end

-- Agents write replies with `tuicr review add` while you read: poll the session's mtime, and
-- the working tree every other second.
local function watch()
	S.timer = vim.uv.new_timer()
	local tick, review = 0, S
	S.timer:start(1000, 1000, function()
		vim.schedule(M.guard(function()
			-- Its tab gone without a close (the plugin reloaded, say): stop, nothing to update.
			if S ~= review or not (review.tab and vim.api.nvim_tabpage_is_valid(review.tab)) then
				if not review.timer:is_closing() then
					review.timer:stop()
					review.timer:close()
				end
				return
			end
			tick = tick + 1
			if tick % 2 == 0 then
				poll_tree()
			end
			local st = vim.uv.fs_stat(S.session)
			local m = st and (st.mtime.sec .. "." .. st.mtime.nsec) or "gone"
			if m ~= S.mtime then
				S.mtime = m
				refresh()
			end
		end))
	end)
end

------------------------------------------------------------------------------- read-only windows, keys

local ACTIONS -- name -> { fn, desc, visual? }, filled in below the actions
local follow_jump, press_in_file -- defined with the all-files view

-- LSP keys pressed in the all-files buffer, which no server knows: nvim's own and common ones.
local LSP_KEYS = { "gd", "gD", "gi", "grr", "gri", "grt", "go", "gs", "gl", "gO", "K", "<C-]>" }

local function readonly()
	notify(("Review windows are read-only: %s comments; edit the file in another tab"):format(M.config.keys.comment or ":ReviewComment"))
end

-- Keys that would start editing. Everything else that edits fails on 'nomodifiable'. Rename and
-- code actions fail there too, but only after changing the other files they touch.
local BLOCK = { "i", "a", "I", "A", "o", "O", "s", "S", "C", "R", "gI", "p", "P", "grn", "gra", "<F2>", "<F3>", "<F4>" }

-- j at the last line, k at the first: say so; the same key again (within 2 s) walks on to
-- the next file's top or the previous file's bottom, as tuicr does.
local function edge_move(d)
	local key = d > 0 and "j" or "k"
	local row, last = vim.fn.line("."), vim.fn.line("$")
	local at_edge = vim.v.count1 == 1
		and not in_all() -- the next file is already below
		and ((d > 0 and (row == last or vim.fn.foldclosedend(row) == last)) or (d < 0 and (row == 1 or vim.fn.foldclosed(row) == 1)))
	if not at_edge or not S then
		if S then
			S.edge = nil
		end
		return vim.cmd("normal! " .. vim.v.count1 .. key)
	end
	local buf, side = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win() == S.old_win and "old" or "new"
	local e = S.edge
	if not (e and e.buf == buf and e.d == d and vim.uv.now() - e.at < 2000) then
		S.edge = { buf = buf, d = d, at = vim.uv.now() }
		return notify(d > 0 and "End of file: j again for the next file" or "Top of file: k again for the previous file")
	end
	S.edge = nil
	M.step(d)
	local win = side == "old" and valid_win(S.old_win) and S.old_win or S.new_win
	vim.api.nvim_set_current_win(win)
	vim.api.nvim_win_set_cursor(win, { d > 0 and 1 or vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win)), 0 })
end

-- The diff windows are read-only and carry the review keys only while you are in them: the
-- new side is the real file, which stays editable everywhere else. Buffer-local maps the
-- buffer already had are put back afterwards.
local function activate(buf)
	if not S or S.active[buf] or not valid_buf(buf) then
		return
	end
	local st = { modifiable = vim.bo[buf].modifiable, maps = {} }
	S.active[buf] = st
	if buf ~= S.panel_buf then
		vim.bo[buf].modifiable = false
	end
	local seen = {}
	local function map(mode, lhs, fn, desc)
		if not seen[mode .. lhs] then -- a review key replacing a blocked one: keep the original
			seen[mode .. lhs] = true
			local prev = vim.fn.maparg(lhs, mode, false, true)
			table.insert(st.maps, { mode = mode, lhs = lhs, prev = (prev.buffer == 1) and prev or nil })
		end
		vim.keymap.set(mode, lhs, M.guard(fn), { buffer = buf, nowait = true, desc = desc })
	end
	if buf ~= S.panel_buf then
		for _, lhs in ipairs(BLOCK) do
			map("n", lhs, readonly, "read-only review")
		end
		for _, lhs in ipairs({ "j", "<Down>" }) do
			map("n", lhs, function()
				edge_move(1)
			end, "Down; at the end, again for the next file")
		end
		for _, lhs in ipairs({ "k", "<Up>" }) do
			map("n", lhs, function()
				edge_move(-1)
			end, "Up; at the top, again for the previous file")
		end
	end
	if S.all and buf == S.all.buf then
		for _, lhs in ipairs(LSP_KEYS) do
			map("n", lhs, function()
				press_in_file(lhs)
			end, "In the file itself: " .. lhs)
		end
	end
	for name, lhs in pairs(M.config.keys) do
		local a = lhs and ACTIONS[name]
		if a then
			map("n", lhs, a.fn, a.desc)
			if a.visual then
				map("x", lhs, a.visual, a.desc)
			end
		end
	end
	if buf == S.panel_buf then
		map("n", "<CR>", M.panel_select, "Open file, commit or thread")
		map("x", "<CR>", M.panel_select_range, "Review the selected commits as one diff")
	end
	-- Enough to undo this even if the review's own state is lost (see leftovers()).
	vim.b[buf].tuicr_review_ro = {
		modifiable = st.modifiable,
		-- with the buffer's own map it replaced, when that survives a b: variable (a Lua
		-- callback does not)
		maps = vim.tbl_map(function(m)
			return { m.mode, m.lhs, m.prev and not m.prev.callback and m.prev or nil }
		end, st.maps),
	}
end

local function deactivate(buf)
	local st = S and S.active[buf]
	if not st then
		return
	end
	S.active[buf] = nil
	if not valid_buf(buf) then
		return
	end
	vim.b[buf].tuicr_review_ro = nil
	if buf ~= S.panel_buf then
		vim.bo[buf].modifiable = st.modifiable
	end
	for _, m in ipairs(st.maps) do
		pcall(vim.keymap.del, m.mode, m.lhs, { buffer = buf })
		if m.prev then
			vim.api.nvim_buf_call(buf, function()
				vim.fn.mapset(m.mode, false, m.prev)
			end)
		end
	end
end

local function sync()
	if not S then
		return
	end
	follow_jump()
	local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
	if win == S.panel_win or win == S.old_win or win == S.new_win then
		activate(buf)
	end
end

local function layout()
	if not (S and valid_win(S.panel_win) and valid_win(S.new_win)) then
		return
	end
	vim.api.nvim_win_set_width(S.panel_win, PANEL_WIDTH)
	local pane_width = 0
	local right = (pane and valid_win(pane.win) and pane.win) or (graph_pane and valid_win(graph_pane.win) and graph_pane.win)
	if right then
		pane_width = math.min(90, math.max(50, math.floor(vim.o.columns / 3)))
		vim.api.nvim_win_set_width(right, pane_width)
	end
	if valid_win(S.old_win) then
		local separators = pane_width > 0 and 3 or 2
		vim.api.nvim_win_set_width(S.old_win, math.floor((vim.o.columns - PANEL_WIDTH - pane_width - separators) / 2))
	end
	set_winbars() -- their names are cut to the width
end

local WIN_OPTS = { "number", "relativenumber", "signcolumn", "cursorline", "foldcolumn", "wrap", "winhighlight", "fillchars", "winbar", "statuscolumn", "foldmethod", "foldenable" }

-- Fold column, line number, signs (diagnostics), the comment marker (the author's initial
-- in their colour on the line a thread hangs from, like GitLab's avatar), then the diff bar
-- right next to the code, as in tuicr. Virtual lines get no number.
-- The sign slot is drawn here too, without gitsigns': its bar would sit two cells left of
-- the review's own diff bar and mark the same lines.
local STATUSCOLUMN = "%{%v:lua.require'tuicr_review'.fold_column()%}%=%{v:lua.require'tuicr_review'.number()} %{%v:lua.require'tuicr_review'.signs()%}%{%v:lua.require'tuicr_review'.marker()%} %{%v:lua.require'tuicr_review'.bar()%}"


local function style(win, side)
	local wo = vim.wo[win]
	-- The fold column marks the unchanged code diff mode folds away, open (-) or shut (+).
	wo.number, wo.relativenumber, wo.signcolumn, wo.cursorline, wo.foldcolumn, wo.wrap = true, false, "no", true, "1", false
	wo.winhighlight = WINHL[side]
	wo.fillchars = "diff:╱"
	wo.statuscolumn = STATUSCOLUMN
end

------------------------------------------------------------------------------- views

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

local function split_old()
	vim.api.nvim_win_call(S.new_win, function()
		if not in_all() then -- its folds stay, for <C-o>
			vim.cmd("silent! normal! zE")
		end
		vim.cmd("leftabove vsplit")
		S.old_win = vim.api.nvim_get_current_win()
	end)
	layout()
end

local function close_old()
	if valid_win(S.old_win) then
		vim.api.nvim_win_close(S.old_win, true)
	end
	S.old_win = nil
	vim.api.nvim_win_call(S.new_win, function()
		vim.cmd("diffoff")
	end)
end

-- One file, stacked or side by side, its new side the real file.
local function open_source(i, keep)
	local f = S.view.files[i]
	if not stacked() and not valid_win(S.old_win) then
		split_old()
	end
	local view = keep and valid_win(S.new_win) and vim.api.nvim_win_call(S.new_win, vim.fn.winsaveview)
	S.cur = i
	local ft = vim.filetype.match({ filename = f.path }) or ""
	for _, win in ipairs({ S.old_win, S.new_win }) do
		if valid_win(win) then
			vim.api.nvim_win_call(win, function()
				vim.cmd("diffoff")
			end)
		end
	end

	S.new_buf = nil -- until the window has it: follow_jump would take the switch for a jump
	S.old_buf = scratch(("review://%s/%s"):format(S.view.base:sub(1, 8), f.old_path or f.path), git.show(S.root, S.view.base, f.old_path), ft)
	if valid_win(S.old_win) then
		vim.api.nvim_win_set_buf(S.old_win, S.old_buf)
	end
	if f.status == "deleted" then
		S.new_buf = scratch("review://deleted/" .. f.path, {}, ft)
		vim.api.nvim_win_set_buf(S.new_win, S.new_buf)
	else
		local file = vim.fs.normalize(S.view.root .. "/" .. f.path)
		if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(S.new_win)) ~= file then
			vim.api.nvim_win_call(S.new_win, function()
				vim.cmd.edit(vim.fn.fnameescape(file))
			end)
		end
		S.new_buf = vim.api.nvim_win_get_buf(S.new_win)
	end
	style(S.new_win, "new")
	if stacked() then
		vim.wo[S.new_win].winhighlight = ""
		fold_unchanged()
	else
		style(S.old_win, "old")
		for _, win in ipairs({ S.old_win, S.new_win }) do
			vim.api.nvim_win_call(win, function()
				vim.cmd("diffthis")
			end)
		end
	end
	if not keep then
		vim.api.nvim_set_current_win(S.new_win)
	end
	vim.api.nvim_win_call(S.new_win, function()
		if view then
			vim.fn.winrestview(view)
		elseif stacked() then
			vim.api.nvim_win_set_cursor(0, { hunk_rows()[1] or 1, 0 })
			vim.cmd("silent! normal! zv")
		else
			vim.cmd("silent! keepjumps normal! gg]c") -- <C-o> goes back to the all-files buffer
		end
	end)
	render()
end

local function has_server(ft)
	return not vim.lsp.get_configs or #vim.lsp.get_configs({ enabled = true, filetype = ft }) > 0
end

-- The all-files buffer opens no real file, so nothing starts a language server: open one file
-- per language in the background, or the first gd waits for the server and grr, asked before
-- it has read the project, misses references.
local function start_servers()
	local view = S.view
	vim.defer_fn(M.guard(function()
		local seen = {}
		for _, f in ipairs(S and S.view == view and view.files or {}) do
			local ft = f.status ~= "deleted" and vim.filetype.match({ filename = f.path })
			if ft and not seen[ft] and has_server(ft) then
				seen[ft] = true
				require("tuicr_review.graph").load(view.root .. "/" .. f.path)
			end
		end
	end), 50) -- after the view is drawn
end

-- Every file of the view in one buffer, at file i's header; keep: at the line you were on.
local function show_all(i, keep)
	local win, prev = S.new_win, S.all
	local was = keep and in_all() and vim.api.nvim_win_call(win, vim.fn.winsaveview)
	local path, side, line
	if was then
		path, side, line = at_row(prev.buf, was.lnum)
	end
	local stale = not (prev and valid_buf(prev.buf) and prev.files == S.view.files)
	if stale then
		local base = S.view.base
		local a = all.build(S.view.files, function(f)
			local had = prev and prev.base == base and prev.at[f.path] -- a refresh: the base has not moved
			local old = had and had.old_path == f.old_path and had.text.old or git.show(S.root, base, f.old_path)
			return old, f.status ~= "deleted" and code_of(f.path, "new") or {}
		end)
		a.base, a.buf = base, scratch("review://all", a.lines)
		vim.api.nvim_buf_clear_namespace(a.buf, -1, 0, -1)
		draw_all_diff(a)
		S.all = a
	end
	close_old()
	S.new_buf, S.old_buf = S.all.buf, nil
	vim.api.nvim_win_set_buf(win, S.all.buf)
	style(win, "new")
	vim.wo[win].winhighlight = ""
	if stale then
		fold_unchanged()
		start_servers()
	end
	if not keep then
		vim.api.nvim_set_current_win(win)
	end
	vim.api.nvim_win_call(win, function()
		local row = path and all_row(path, side, line)
		if row then
			vim.fn.winrestview({ lnum = row, col = was.col, topline = math.max(1, row - was.lnum + was.topline) })
		elseif stale or not keep then
			vim.api.nvim_win_set_cursor(0, { S.all.at[S.view.files[i].path].head, 0 })
			vim.cmd("normal! zt")
		end
	end)
	S.cur = S.all.rows[vim.api.nvim_win_get_cursor(win)[1]].file
	render()
end

-- keep: stay where you are in the file (a refresh), instead of going to its first hunk.
function M.open_file(i, keep)
	if S and S.view.files[i] then
		(in_all() and show_all or open_source)(i, keep)
	end
end

-- Put the cursor on a line of the file on screen; with every file on screen, of `path`.
local function cursor_to(path, side, line, col)
	vim.api.nvim_set_current_win(side == "old" and valid_win(S.old_win) and S.old_win or S.new_win)
	local row = line or 1
	if in_all() then
		row = all_row(path, side, line)
	end
	if row then
		pcall(vim.api.nvim_win_set_cursor, 0, { row, col or 0 })
		vim.cmd("silent! normal! zv")
	end
end

-- From the all-files buffer to the file at the cursor, on the same line. Returns the side the
-- line is on, nil on a file's header.
local function open_at_cursor()
	local pos = vim.api.nvim_win_get_cursor(S.new_win)
	local path, side, line = at_row(S.all.buf, pos[1])
	open_source(S.all.rows[pos[1]].file)
	if not line then
		return nil
	end
	if side == "old" and stacked() then
		line = math.max(1, other_line(hunks(), "old", line))
	end
	cursor_to(path, side, line, pos[2])
	return side
end

-- Every file in one buffer <-> the file at the cursor.
function M.toggle_all()
	if not S then
		return
	end
	if in_all() then
		M.config.layout = S.layout -- the next review opens the same way
		open_at_cursor()
		return
	end
	M.config.layout = "all"
	local win = vim.api.nvim_get_current_win() == S.old_win and S.old_win or S.new_win
	local pos = vim.api.nvim_win_get_cursor(win)
	local path, side, line = at_row(vim.api.nvim_win_get_buf(win), pos[1])
	show_all(S.cur, true)
	cursor_to(path, side, line, pos[2])
end

-- These only show something, and it goes when the cursor moves: so does the file.
local PEEK = { K = true, gs = true, gl = true }

-- An LSP key in the all-files buffer: open the file itself at the cursor and press it there,
-- so your own maps answer. <C-o> comes back; so does a key that went nowhere.
press_in_file = function(lhs)
	if S.all.rows[vim.api.nvim_win_get_cursor(S.new_win)[1]].side == "old" then
		return notify("A removed line: LSP only knows the file as it is now")
	end
	if not open_at_cursor() then
		return -- a file's header
	end
	local buf = vim.api.nvim_get_current_buf()
	local function attached()
		return #vim.lsp.get_clients({ bufnr = buf }) > 0
	end
	if not attached() and has_server(vim.bo[buf].filetype) then
		notify("Waiting for the language server…")
		vim.cmd("redraw")
		if vim.wait(5000, attached, 20) then
			vim.wait(500) -- asked the moment it attaches, pyright has not listed the project's files yet
		end
	end
	local pos, popup, key = vim.api.nvim_win_get_cursor(0), false, {}
	S.key = key -- the last key's timer must not act on this one
	local function in_file()
		return S and S.key == key and vim.api.nvim_get_current_win() == S.new_win and vim.api.nvim_get_current_buf() == buf
	end
	local function unmoved()
		return in_file() and vim.deep_equal(vim.api.nvim_win_get_cursor(0), pos)
	end
	local key_group = vim.api.nvim_create_augroup("tuicr_review_key", { clear = true })
	if PEEK[lhs] then
		vim.api.nvim_create_autocmd("CursorMoved", {
			group = key_group,
			nested = true, -- the buffer it goes back to gets its review keys on BufEnter
			callback = function()
				if in_file() and not unmoved() then
					M.guard(M.toggle_all)()
				end
				return not S or vim.api.nvim_win_get_buf(S.new_win) ~= buf
			end,
		})
		return vim.api.nvim_feedkeys(vim.keycode(lhs), "mi", false)
	end
	-- A popup it opened (references, say) closed with nothing picked.
	vim.api.nvim_create_autocmd("WinEnter", {
		group = key_group,
		callback = function()
			local win = vim.api.nvim_get_current_win()
			if not S or win ~= S.new_win then
				popup = vim.api.nvim_win_get_config(win).relative ~= "" and vim.bo.buftype ~= "acwrite" -- not the comment box
				return not S
			end
			vim.schedule(M.guard(function() -- a pick is opened after its popup closes
				if popup and unmoved() then
					show_all(S.cur, true)
				end
			end))
			return true
		end,
	})
	-- Nothing found: no request left to answer, and neither a jump nor a popup.
	local function busy()
		return vim.api.nvim_get_mode().blocking or vim.iter(vim.lsp.get_clients({ bufnr = buf })):any(function(c)
			return vim.iter(c.requests):any(function(_, r)
				return r.type == "pending" and r.bufnr == buf
			end)
		end)
	end
	local idle = false
	local function settled()
		if popup or not unmoved() then
			return
		end
		if idle and not busy() then
			return show_all(S.cur, true)
		end
		idle = not busy() -- twice in a row: the answer is handled just after its request ends
		vim.defer_fn(M.guard(settled), 100)
	end
	vim.defer_fn(M.guard(settled), 100)
	vim.api.nvim_feedkeys(vim.keycode(lhs), "mi", false)
end

-- <C-o>, gd or a popup took the diff window to the all-files buffer or to another file of the
-- review: show what goes with it.
follow_jump = function()
	local buf = S.new_buf and valid_win(S.new_win) and vim.api.nvim_win_get_buf(S.new_win)
	if not buf or buf == S.new_buf then
		return
	end
	if S.all and buf == S.all.buf then
		return show_all(S.cur, true)
	end
	for i, f in ipairs(S.view.files) do
		if f.path == rel(buf) then
			open_source(i, true)
			vim.schedule(function() -- the jump sets the cursor next; its line may be in a fold
				vim.cmd("silent! normal! zv")
			end)
			return
		end
	end
end

-- In the all-files buffer the current file is the one the cursor is in.
function M.all_follow_cursor()
	if not in_all() or vim.api.nvim_get_current_win() ~= S.new_win then
		return
	end
	local file = S.all.rows[vim.api.nvim_win_get_cursor(0)[1]].file
	if file ~= S.cur then
		S.cur = file
		render_panel()
		set_winbars()
	end
end

-- Stacked <-> side by side; from the all-files buffer, the file at the cursor side by side.
function M.toggle_layout()
	if not S then
		return
	end
	local from_all = in_all()
	S.layout = (stacked() or from_all) and "side" or "stacked"
	M.config.layout = S.layout -- the next review opens the same way
	if from_all then
		open_at_cursor()
		return
	end
	if stacked() then
		close_old()
	end
	M.open_file(S.cur, true)
end

-- Show the whole range (commit 0 / nil) or one commit of it. A commit's new side is a
-- worktree at that commit, so its files are real and LSP works there as well.
-- to: with i, a range of commits (i oldest .. to newest) seen as one diff, from just before
-- the oldest to the newest, on a worktree at the newest.
function M.select_commit(i, to)
	if not S then
		return
	end
	local c = (i and i > 0) and S.commits[i] or nil
	if c and to and to > i and S.commits[to] then
		local newest = S.commits[to]
		c = { sha = newest.sha, parent = c.parent, change = newest.change, subject = newest.subject, range = { i, to } }
	end
	if c then
		local wt, err, ours = git.worktree(S.root, c.sha)
		if not wt then
			return notify(err, vim.log.levels.ERROR)
		end
		if ours then
			S.worktree = wt -- removed on close
		end
		local files, ferr = git.changed_files(S.root, c.parent, c.sha)
		if not files then
			return notify(ferr, vim.log.levels.ERROR)
		end
		if #files == 0 then
			return notify(c.range and "Those commits change no files together" or ("Commit %s changes no files"):format(c.change or c.sha:sub(1, 8)))
		end
		vim.cmd("checktime")
		S.view = { root = wt, base = c.parent, commit = c, files = files }
	else
		S.view = { root = S.root, base = S.base, files = graph_order(vim.list_slice(S.files)) }
	end
	M.open_file(1)
end

-- Files changed since a version, limited to this review's: changed in it now, or in what
-- that version changed (so a rebase brings in only main's changes to those files).
function M.since_files(v)
	local files = git.changed_files(S.root, v.sha)
	if not files then
		return nil
	end
	local keep = {}
	for _, f in ipairs(S.files) do
		keep[f.path] = true
	end
	if v.base then
		for name in (git.git(S.root, { "diff", "--name-only", v.base, v.sha }) or ""):gmatch("[^\n]+") do
			keep[name] = true
		end
	end
	return vim.tbl_filter(function(f)
		return keep[f.path] or keep[f.old_path or ""]
	end, files)
end

-- What changed since an earlier version: after Claude's next round, or a rebase. MR versions
-- come from GitLab; a local review's are the HEADs it has seen.
function M.versions()
	if not S then
		return notify("No review open (:Review)", vim.log.levels.WARN)
	end
	-- An MR's pushed versions from GitLab, and every HEAD seen here (commits not pushed yet).
	local list, seen = {}, { [S.head] = true }
	local function add_version(v)
		if not seen[v.sha] then
			seen[v.sha] = true
			table.insert(list, v)
		end
	end
	if S.mr then
		local vs, err = forge.versions(S.root, S.mr)
		if not vs then
			notify(forge.name .. ": " .. err, vim.log.levels.WARN)
		end
		for i, v in ipairs(vs or {}) do -- newest first
			add_version({ sha = v.head_commit_sha, base = v.base_commit_sha, at = v.created_at, label = "MR v" .. (#vs - i + 1) })
		end
	end
	local vs = S.thread_state.versions
	for i = #vs, 1, -1 do
		add_version({ sha = vs[i].sha, base = vs[i].base, at = vs[i].at, label = "v" .. i })
	end
	table.sort(list, function(a, b)
		return (a.at or "") > (b.at or "")
	end)
	if #list == 0 then
		return notify("No earlier version yet: one appears when the code is committed, rebased or pushed again")
	end
	picker.select(list, {
		prompt = "Show changes since",
		format_item = function(v)
			return ("%s  %s  %s"):format(v.label, v.sha:sub(1, 8), threads.ago(v.at) or "")
		end,
	}, function(v)
		if v then
			M.since(v)
		end
	end)
end

function M.since(v)
	local ok, err = git.ensure_commit(S.root, v.sha, forge.remote)
	if not ok then
		return notify(err, vim.log.levels.ERROR)
	end
	local files = M.since_files(v)
	if not files or #files == 0 then
		return notify(("Nothing in this review changed since %s"):format(v.label))
	end
	S.view = { root = S.root, base = v.sha, files = files, since = v }
	M.open_file(1)
end

-- The code as it was when the thread at the cursor was made, the thread on its own line.
local function show_made(t)
	local m = t.made
	if not (m and m.head) then
		return notify("Not known what this was made on (made before the plugin kept that)")
	end
	local sha = m.tree or m.head
	if m.uncommitted and not m.tree and t.anchor then
		return notify(("Made on uncommitted changes, in no commit. The lines were:\n%s"):format(table.concat(t.anchor.lines, "\n")))
	end
	local ok, err = git.ensure_commit(S.root, sha, forge.remote)
	if not ok then
		return notify(err, vim.log.levels.ERROR)
	end
	local wt, werr, ours = git.worktree(S.root, sha)
	if not wt then
		return notify(werr, vim.log.levels.ERROR)
	end
	if ours then
		S.worktree = wt
	end
	local base = m.base or (m.head .. "^")
	local files = git.changed_files(S.root, base, sha)
	if not files or #files == 0 then
		return notify("That commit changes nothing against its base")
	end
	S.view = { root = wt, base = base, at = m.head, files = files }
	for i, f in ipairs(files) do
		if f.path == t.path then
			M.open_file(i)
			return cursor_to(t.path, t.side, m.start_line)
		end
	end
	M.open_file(1)
end

-- The commits as a list to pick from, wherever you are (the panel has the same list).
function M.pick_commit()
	if not S then
		return
	end
	if #S.commits == 0 then
		return notify("No commits in this review: only uncommitted changes")
	end
	local items = { 0 }
	for i in ipairs(S.commits) do
		table.insert(items, i)
	end
	picker.select(items, {
		prompt = "Show commit",
		format_item = function(i)
			local c = S.commits[i]
			if not c then
				return ("all %d commits"):format(#S.commits)
			end
			local n = commit_threads(c)
			return ("%d/%d  %s  %s%s"):format(i, #S.commits, c.change or c.sha:sub(1, 8), c.subject, n ~= "" and ("  [" .. vim.trim(n) .. " threads]") or "")
		end,
	}, function(i)
		if i then
			M.select_commit(i)
		end
	end)
end

function M.step_commit(d)
	if not S or #S.commits == 0 then
		return
	end
	if S.view.since or S.view.at then
		return M.select_commit(0) -- back from an earlier version, or the code as it was
	end
	M.select_commit((commit_index() + d) % (#S.commits + 1))
end

-- Next/previous hunk (vim's ]c / [c), on into the next/previous file like tuicr's ] / [.
function M.hunk(d)
	if not S then
		return
	end
	local win = vim.api.nvim_get_current_win()
	if win ~= S.old_win and win ~= S.new_win then
		win = S.new_win
		vim.api.nvim_set_current_win(win)
	end
	if stacked() or in_all() then
		for _ = 1, vim.v.count1 do
			local row, rows, target = vim.api.nvim_win_get_cursor(win)[1], hunk_rows(), nil
			for k = d > 0 and 1 or #rows, d > 0 and #rows or 1, d do
				if (d > 0 and rows[k] > row) or (d < 0 and rows[k] < row) then
					target = rows[k]
					break
				end
			end
			if not target then
				M.step(d)
				rows = hunk_rows()
				target = d > 0 and rows[1] or rows[#rows]
			end
			if target then
				vim.api.nvim_win_set_cursor(S.new_win, { target, 0 })
				vim.cmd("silent! normal! zv")
			end
		end
		return
	end
	for _ = 1, vim.v.count1 do
		local before = vim.api.nvim_win_get_cursor(win)[1]
		vim.cmd("silent! normal! " .. (d > 0 and "]c" or "[c"))
		if vim.api.nvim_win_get_cursor(win)[1] == before then
			local side = win == S.old_win and "old" or "new"
			M.step(d) -- lands on the first hunk
			win = side == "old" and S.old_win or S.new_win
			vim.api.nvim_set_current_win(win)
			if d < 0 then
				vim.cmd("silent! normal! G[c")
			end
		end
	end
end

function M.step(d)
	if S then
		M.open_file((S.cur - 1 + d) % #S.view.files + 1)
	end
end

------------------------------------------------------------------------------- open, close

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
	local iid = spec:match("^[!#](%d+)$")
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
	local f = forge_for(root) -- the open review keeps its own until this one opens
	if not iid or iid == "" then
		return picker.pick_mr(root, f, function(mr)
			M.open_mr(tostring(mr.iid))
		end)
	end
	notify(("Fetching MR %s%s ..."):format(f.mark, iid))
	vim.cmd.redraw()
	local fetch = f.fetch(root, iid) -- runs while the MR's details load
	local mr, err = f.get(root, iid)
	local fetched = fetch:wait()
	if not mr then
		return fail(f.name .. ": " .. err)
	end
	if fetched.code ~= 0 then
		return fail("git fetch: " .. vim.trim(fetched.stderr or ""))
	end
	local ok, cerr = f.checkout(root, mr)
	if not ok then
		return fail(cerr)
	end
	vim.cmd("checktime") -- buffers open on files the checkout changed
	start(root, mr.diff_refs.base_sha, "!" .. mr.iid, mr)
end

start = function(root, base, used, mr)
	local f = forge_for(root)
	local verr = session.check_version()
	if verr then
		return fail(verr)
	end
	local files, err = git.changed_files(root, base)
	if not files then
		return fail(err)
	end
	if #files == 0 then
		return fail("No changes to review")
	end
	local named = mr and ("!" .. mr.iid) or ((used ~= "" and not used:match("^HEAD")) and used or nil)
	local path = session.path(root, base, named)
	local ok, serr = session.ensure(path, root, base, files)
	if not ok then
		return fail(serr)
	end

	local gl = f.load(path)
	if mr then
		gl.mr = mr
		f.save(path, gl)
	elseif gl.mr and git.head(root) == gl.mr.diff_refs.head_sha then
		mr = gl.mr -- reviewed as an MR before and still at its head
	end

	if S then
		M.close(true)
	end
	forge = f
	S = {
		root = root,
		base = base,
		spec = used,
		files = files,
		commits = git.commits(root, base, git.head(root) or "HEAD") or {},
		session = path,
		comments = {},
		remote = {},
		threads = {},
		delivered = {},
		meta = session.meta(path),
		folded = {},
		linked = {},
		thread_state = { parents = {}, resolved = {} },
		active = {},
		gl = gl,
		mr = mr,
		cur = 1,
	}
	S.view = { root = root, base = base, files = files }
	S.head = git.head(root)
	S.dirty = git.uncommitted(root)
	local tree_cmd = git.tree_cmd(root)
	S.tree = tree_signature(vim.system(tree_cmd, { text = true }):wait().stdout or "") -- later changes are measured from this
	session.add_version(path, S.head, base)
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
	vim.t.tuicr_review = true
	vim.g.tuicr_review_diffopt = vim.g.tuicr_review_diffopt or vim.o.diffopt
	S.new_win = vim.api.nvim_get_current_win()
	S.saved = { diffopt = vim.o.diffopt, win = {} }
	for _, o in ipairs(WIN_OPTS) do
		S.saved.win[o] = vim.wo[S.new_win][o]
	end
	if not vim.o.diffopt:find("linematch") then
		vim.opt.diffopt:append("linematch:60")
	end
	if not vim.o.diffopt:find("inline") then
		pcall(vim.opt.diffopt.append, vim.opt.diffopt, "inline:char") -- 0.12+
	end
	S.layout = M.config.layout == "side" and "side" or "stacked" -- of a single file
	vim.cmd("topleft " .. PANEL_WIDTH .. "vsplit")
	S.panel_win = vim.api.nvim_get_current_win()
	S.panel_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[S.panel_buf].buftype = "nofile"
	vim.bo[S.panel_buf].bufhidden = "wipe"
	vim.bo[S.panel_buf].filetype = "reviewpanel"
	vim.api.nvim_win_set_buf(S.panel_win, S.panel_buf)
	local wo = vim.wo[S.panel_win]
	wo.number, wo.relativenumber, wo.signcolumn, wo.winfixwidth, wo.cursorline, wo.wrap = false, false, "no", true, true, false
	layout()
	local open = M.config.layout == "all" and show_all or open_source
	open(1)
	watch()
	refresh(true)
	-- Opened without naming it (`:Review main`): the open MR/PR this checkout is the head of, so
	-- its threads show and ;P knows where to go.
	if not mr and S.head and vim.trim(git.git(root, { "config", "--get", "remote." .. f.remote .. ".url" }, true) or "") ~= "" then
		local review = S
		f.for_head_async(root, S.head, function(found)
			if found and S == review and not S.mr then
				S.mr, S.gl.mr = found, found
				f.save(S.session, S.gl)
				load_remote(render)
			end
		end)
	end
end

local function teardown(review)
	session.set_seen(review.session)
	if review.all and #vim.api.nvim_list_tabpages() == 1 and valid_win(review.new_win) and vim.api.nvim_win_get_buf(review.new_win) == review.all.buf then
		vim.api.nvim_win_call(review.new_win, function() -- the tab stays, on the file you were on
			vim.cmd.edit(vim.fn.fnameescape(review.root .. "/" .. review.view.files[review.cur].path))
		end)
	end
	if review.timer and not review.timer:is_closing() then
		review.timer:stop()
		review.timer:close()
	end
	vim.o.diffopt = review.saved.diffopt
	vim.g.tuicr_review_diffopt = nil
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_valid(buf) then
			vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
			local name = vim.api.nvim_buf_get_name(buf)
			local in_worktree = review.worktree and name:sub(1, #review.worktree + 1) == review.worktree .. "/"
			if name:find("^review://") or (in_worktree and not vim.bo[buf].modified) then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
	end
	if review.worktree then
		-- Nothing may be left standing in the directory about to go (a dead cwd breaks nvim).
		local function inside(dir)
			return dir and dir:sub(1, #review.worktree) == review.worktree
		end
		for _, win in ipairs(vim.api.nvim_list_wins()) do
			local tab = vim.api.nvim_tabpage_get_number(vim.api.nvim_win_get_tabpage(win))
			local ok, cwd = pcall(vim.fn.getcwd, win, tab)
			if ok and inside(cwd) then
				vim.api.nvim_win_call(win, function()
					vim.cmd.lcd(vim.fn.fnameescape(review.root))
				end)
			end
		end
		if inside(vim.uv.cwd()) then
			vim.fn.chdir(review.root)
		end
		for _, client in ipairs(vim.lsp.get_clients()) do
			if client.root_dir and client.root_dir:sub(1, #review.worktree) == review.worktree then
				client:stop()
			end
		end
		git.remove_worktree(review.root, review.worktree)
	end
	if review.tab and vim.api.nvim_tabpage_is_valid(review.tab) then
		vim.t[review.tab].tuicr_review = nil
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(review.tab)) do
			vim.api.nvim_win_call(win, function()
				vim.cmd("diffoff")
			end)
		end
		if #vim.api.nvim_list_tabpages() > 1 then
			vim.cmd.tabclose(vim.api.nvim_tabpage_get_number(review.tab))
		else -- the only tab: keep the file you were on, drop the panel and old side
			if valid_win(review.new_win) then
				vim.api.nvim_set_current_win(review.new_win)
				vim.cmd("silent! normal! zE")
				for o, v in pairs(review.saved.win) do
					vim.wo[review.new_win][o] = v
				end
			end
			vim.cmd("silent! only")
		end
	end
end

-- Whatever a review left behind, found by its markers alone: read-only buffers and their
-- keys, review:// buffers, comment marks, the review tab, diffopt. Safe to run any time.
local function leftovers()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_valid(buf) then
			local ro = vim.b[buf].tuicr_review_ro
			if ro then
				pcall(function()
					vim.bo[buf].modifiable = ro.modifiable
				end)
				for _, m in ipairs(ro.maps or {}) do
					pcall(vim.keymap.del, m[1], m[2], { buffer = buf })
					if m[3] then
						pcall(vim.api.nvim_buf_call, buf, function()
							vim.fn.mapset(m[1], false, m[3])
						end)
					end
				end
				vim.b[buf].tuicr_review_ro = nil
			end
			pcall(vim.api.nvim_buf_clear_namespace, buf, ns, 0, -1)
			if vim.api.nvim_buf_get_name(buf):find("^review://") then
				pcall(vim.api.nvim_buf_delete, buf, { force = true })
			end
		end
	end
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		if vim.api.nvim_tabpage_is_valid(tab) and vim.t[tab].tuicr_review then
			vim.t[tab].tuicr_review = nil
			for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
				pcall(vim.api.nvim_win_call, win, function()
					vim.cmd("diffoff")
					vim.wo.winbar = ""
				end)
			end
			if #vim.api.nvim_list_tabpages() > 1 then
				pcall(vim.cmd.tabclose, vim.api.nvim_tabpage_get_number(tab))
			else
				vim.api.nvim_set_current_tabpage(tab)
				vim.cmd("silent! only")
			end
		end
	end
	if vim.g.tuicr_review_diffopt then
		vim.o.diffopt = vim.g.tuicr_review_diffopt
		vim.g.tuicr_review_diffopt = nil
	end
end

-- Close the review. Always gets you out: every step is guarded, and a sweep by markers
-- removes what is left even when the review's state is broken or gone.
-- keep_nvim: only clean up, even in popup mode (the tab is already gone, or a new review
-- replaces this one).
function M.close(keep_nvim)
	if S and popup_mode() and not keep_nvim then
		return vim.cmd("confirm qa")
	end
	local review = S
	if review then
		for buf in pairs(review.active) do
			pcall(deactivate, buf)
		end
	end
	S, pane, graph_pane = nil, nil, nil
	if review then
		local ok, err = pcall(teardown, review)
		if not ok then
			notify("Closing the review hit an error (" .. tostring(err) .. "); cleaned up the rest", vim.log.levels.WARN)
		end
	end
	leftovers()
end

-- A review error is reported once, with the way out, instead of on every keypress or redraw.
local error_shown = false
function M.guard(fn)
	return function(...)
		local ok, err = pcall(fn, ...)
		if not ok then
			if not error_shown then
				error_shown = true
				notify(("Review error: %s\n:ReviewClose gets you out of the review"):format(err), vim.log.levels.ERROR)
				vim.defer_fn(function()
					error_shown = false
				end, 5000)
			end
		end
	end
end

------------------------------------------------------------------------------- comments

-- Write lines of { text, hl } chunks (as threads.lines makes) into a buffer as real text.
local function write_chunks(buf, lines)
	local text, marks = {}, {}
	for row, chunks in ipairs(lines) do
		local line = ""
		for _, ch in ipairs(chunks) do
			table.insert(marks, { row - 1, #line, #line + #ch[1], type(ch[2]) == "table" and ch[2] or { ch[2] } })
			line = line .. ch[1]
		end
		text[row] = line
	end
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, text)
	vim.bo[buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, m in ipairs(marks) do
		for k, g in ipairs(m[4]) do
			pcall(vim.api.nvim_buf_set_extmark, buf, ns, m[1], m[2], { end_col = m[3], hl_group = g, priority = 100 + k })
		end
	end
	return #text
end

-- thread: show it above the box (read-only, newest at the bottom), so a reply or an edit
-- can be written with what was said in view; the box would otherwise cover it.
local function input(title, on_submit, initial, thread)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "acwrite"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].filetype = "markdown"
	vim.api.nvim_buf_set_name(buf, "review-comment://" .. buf)
	local width = math.min(90, vim.o.columns - 6)
	local place = { relative = "cursor", row = 1, col = 0 }
	local context
	local docked = pane and valid_win(pane.win)
	if docked then
		-- The pane is open: write at its foot, where there is room and the thread is in view.
		width = vim.api.nvim_win_get_width(pane.win) - 2
		place = { relative = "win", win = pane.win, row = vim.api.nvim_win_get_height(pane.win), col = 0, anchor = "SW" }
	elseif thread then
		local cbuf = vim.api.nvim_create_buf(false, true)
		vim.bo[cbuf].bufhidden = "wipe"
		local rows = write_chunks(cbuf, (threads.lines(thread, width - 2, false, { base = project_url(), forge = forge.name })))
		local height = math.max(1, math.min(rows, math.floor(vim.o.lines * 0.45)))
		local top = math.max(0, math.floor((vim.o.lines - height - 12) / 2))
		local col = math.floor((vim.o.columns - width) / 2)
		context = vim.api.nvim_open_win(cbuf, false, {
			relative = "editor",
			row = top,
			col = col,
			width = width,
			height = height,
			style = "minimal",
			border = "rounded",
			title = " thread ",
			focusable = false,
		})
		vim.wo[context].winhighlight = FLOAT_WINHL
		vim.api.nvim_win_set_cursor(context, { rows, 0 }) -- newest at the bottom
		place = { relative = "editor", row = top + height + 2, col = col }
	end
	local win = vim.api.nvim_open_win(buf, true, {
		style = "minimal", -- none of the review window's gutter or ~ markers
		relative = place.relative,
		win = place.win,
		anchor = place.anchor,
		row = place.row,
		col = place.col,
		width = width,
		height = 6,
		border = "rounded",
		title = " " .. title .. " ",
		footer = " :w / <C-s> submit · q cancel ",
		footer_pos = "right",
	})
	if initial then
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(initial, "\n", { plain = true }))
		vim.bo[buf].modified = false
	end
	if context then
		vim.api.nvim_create_autocmd("WinClosed", {
			pattern = tostring(win),
			once = true,
			callback = function()
				if vim.api.nvim_win_is_valid(context) then
					vim.api.nvim_win_close(context, true)
				end
			end,
		})
	end
	vim.wo[win].wrap = true
	vim.wo[win].number, vim.wo[win].relativenumber, vim.wo[win].signcolumn = false, false, "no"
	vim.wo[win].winhighlight = FLOAT_WINHL
	-- Grow with the comment (wrapped lines count), from 6 rows up to most of the screen.
	local function fit()
		if not (vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(buf)) then
			return
		end
		local rows = 1
		for _, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
			rows = rows + math.max(1, math.ceil(vim.fn.strdisplaywidth(l) / width))
		end
		local most = docked and (vim.api.nvim_win_get_height(pane.win) - 4) or math.floor(vim.o.lines * 0.6)
		vim.api.nvim_win_set_height(win, math.max(6, math.min(rows, most)))
	end
	fit()
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = buf, callback = fit })
	vim.wo[win].cursorline = false -- a float inherits the review window's, which reads as a dark bar
	local function submit()
		local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
		vim.bo[buf].modified = false
		vim.api.nvim_win_close(win, true)
		if text ~= "" then
			on_submit(text)
		end
	end
	-- Scheduled: closing the box inside the autocmd would skip WinEnter for the review window.
	vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = vim.schedule_wrap(submit) })
	vim.keymap.set({ "n", "i" }, "<C-s>", function()
		vim.cmd("stopinsert")
		submit()
	end, { buffer = buf })
	vim.keymap.set("n", "q", function()
		vim.bo[buf].modified = false
		vim.api.nvim_win_close(win, true)
	end, { buffer = buf, nowait = true })
	if initial then
		vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
		vim.cmd("startinsert!")
	else
		vim.cmd("startinsert")
	end
end

local function need_review()
	if not S then
		notify("No review open (:Review)", vim.log.levels.WARN)
	end
	return S ~= nil
end

-- Where a comment typed in the current window goes: old side in the base buffer, new side
-- in any file of the tree under review (also ones reached by go-to-definition). row: the
-- cursor's, unless given.
local function here(row)
	if not need_review() then
		return
	end
	local path, side, line = at_row(vim.api.nvim_get_current_buf(), row or vim.api.nvim_win_get_cursor(0)[1])
	if not path then
		notify("Not a file in the reviewed tree", vim.log.levels.WARN)
		return
	end
	return { file = path, side = side, line = line, commit = S.view.commit and S.view.commit.sha }
end

local function add(target, text)
	local files = {}
	if target.file then
		files[1] = { path = target.file, status = "modified" }
		for _, f in ipairs(S.files) do
			if f.path == target.file then
				files[1] = f
			end
		end
	end
	local ok, err = session.ensure(S.session, S.root, S.base, files)
	if not ok then
		return notify(err, vim.log.levels.ERROR)
	end
	local path = S.session
	session.add(path, target, text, function(out, aerr)
		if not out then
			return notify("tuicr: " .. aerr, vim.log.levels.ERROR)
		end
		local okj, c = pcall(vim.json.decode, out)
		if target.parent and okj and c.id then
			session.set_parent(path, c.id, target.parent)
		end
		if target.forge and okj and c.id and not target.parent then
			session.set_audience(path, c.id, "forge")
		end
		if target.anchor and okj and c.id then
			session.set_anchor(path, c.id, target.anchor)
		end
		if target.commit and okj and c.id then
			local _, cerr = session.set_commit(path, c.id, target.commit)
			if cerr then
				notify(cerr, vim.log.levels.ERROR)
			end
		end
		refresh()
	end)
end

-- forge: for the MR/PR (published by ;P) instead of the agent (sent by ;S).
function M.comment(line1, line2, forge_bound)
	local first, last = math.min(line1, line2), math.max(line1, line2)
	local t = here(last)
	if not t then
		return
	end
	if not t.line then
		return input(t.file, function(text) -- a file's header, in the all-files buffer: on the file
			add({ file = t.file, commit = t.commit, forge = forge_bound }, text)
		end)
	end
	t.forge = forge_bound
	-- The selected lines of that file and side: the all-files buffer has others in between.
	local buf, lines = vim.api.nvim_get_current_buf(), {}
	t.end_line = t.line
	for row = last, first, -1 do
		local path, side, line = at_row(buf, row)
		if path == t.file and side == t.side and line then
			t.line = line
			table.insert(lines, 1, vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1])
		end
	end
	-- What it is about, so it can follow the code (and be shown as it was) later.
	t.anchor = {
		lines = lines,
		head = S.view.at or (S.view.commit and S.view.commit.sha) or S.head,
		base = S.view.base,
		-- the range view's new side is the working tree: the lines may be in no commit yet
		uncommitted = not (S.view.at or S.view.commit) and t.side ~= "old" and git.dirty(S.view.root, t.file) or nil,
		-- made on uncommitted work: a commit of the tree as it is, so ;m can show it later
		tree = not (S.view.at or S.view.commit) and S.dirty and git.snapshot(S.root) or nil,
	}
	local where = t.line == t.end_line and tostring(t.line) or (t.line .. "-" .. t.end_line)
	input(("%s:%s%s → %s"):format(t.file, where, t.side == "old" and " [old]" or "", forge_bound and forge.name or "agent"), function(text)
		add(t, text)
	end)
end

local function comment_visual(forge_bound)
	local a, b = vim.fn.line("v"), vim.fn.line(".")
	vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
	M.comment(a, b, forge_bound)
end

function M.file_comment()
	local t = here()
	if t then
		input(t.file, function(text)
			add({ file = t.file, commit = t.commit }, text)
		end)
	end
end

function M.note()
	if need_review() then
		input("review note", function(text)
			add({}, text)
		end)
	end
end

-- Threads drawn at the cursor, nearest first: ending on this line, then covering it, then
-- the file's own threads (drawn above line 1).
local function threads_here()
	if not S then
		return {}
	end
	local row, every = vim.api.nvim_win_get_cursor(0)[1], in_all() and vim.api.nvim_get_current_win() == S.new_win
	local path, side, line = at_row(vim.api.nvim_get_current_buf(), row)
	if not path then
		return {}
	end
	local ending, covering, file = {}, {}, {}
	for _, t in ipairs(S.threads) do
		if t.path == path and in_view(t) then
			local first, last = t.start_line, t.end_line
			if every and first then -- by row: a thread on the old side of an unchanged line is on it too
				first, last = all_row(path, t.side, first), all_row(path, t.side, last)
			end
			if not first then
				table.insert(file, t)
			elseif (every or t.side == side) and row >= first and row <= last then
				table.insert(row == last and ending or covering, t)
			end
		end
	end
	return vim.list_extend(vim.list_extend(ending, covering), (every and not line or not every and row == 1) and file or {})
end

local function pick_thread(list, prompt, cb)
	if #list == 0 then
		return notify("No thread here")
	elseif #list == 1 then
		return cb(list[1])
	end
	picker.select(list, { prompt = prompt, format_item = threads.summary }, function(t)
		if t then
			cb(t)
		end
	end)
end

local function delete_from(list)
	local notes = {}
	for _, t in ipairs(list) do
		for _, n in ipairs(t.notes) do
			if n.mine and n.id and not n.published then
				table.insert(notes, n)
			end
		end
	end
	if #notes == 0 then
		return notify("None of your unpublished comments here")
	end
	local function del(n)
		local p = S.gl.posted[n.id]
		if p then -- a draft on GitLab, not published yet: or the next publish posts it
			local _, err = forge.delete_draft(S.root, S.mr, p.draft_id)
			if err then
				return notify(forge.name .. ": " .. err .. " (comment kept)", vim.log.levels.ERROR)
			end
			for id, q in pairs(S.gl.posted) do -- replies that went up in the same draft
				if q.draft_id == p.draft_id then
					S.gl.posted[id] = nil
				end
			end
			forge.save(S.session, S.gl)
		end
		local by_age = vim.tbl_map(function(c)
			return c.id
		end, S.comments) -- refresh sorts them oldest first
		session.delete(S.session, n.id, by_age, function(_, err)
			if err then
				notify("tuicr: " .. err, vim.log.levels.ERROR)
			end
			refresh()
		end)
	end
	if #notes == 1 then
		return del(notes[1])
	end
	picker.select(notes, {
		prompt = "Delete comment",
		format_item = function(n)
			return ("%s: %s"):format(n.author, (n.body:gsub("\n", " ")))
		end,
	}, function(n)
		if n then
			del(n)
		end
	end)
end

function M.delete()
	if need_review() then
		delete_from(threads_here())
	end
end

local function reply_to(t)
	if t.draft then
		return notify(("A %s draft: publish it first, or edit it in %s"):format(forge.name, forge.name))
	end
	local to = t.id and ("%s, posted at once"):format(forge.name) or (t.forge and ("%s, with %s"):format(forge.name, M.config.keys.publish or ":ReviewPublish")) or "agent"
	input("reply → " .. to, function(text)
		if t.id then -- a GitLab thread, or your comment published as one
			local _, err = forge.reply(S.root, S.mr, t.id, text)
			if err then
				return notify(forge.name .. ": " .. err, vim.log.levels.ERROR)
			end
			return refresh(true)
		end
		local first = t.key:match("^t:(.+)") -- local threads are keyed by their first comment
		local lines = t.stored or { t.start_line, t.end_line }
		add({ file = t.path, line = lines[1], end_line = lines[2], side = t.side, commit = t.commit, parent = first }, text)
	end, nil, t)
end

-- A thread of yours goes to the agent (;S) or to the MR/PR (;P), not both: switch which.
-- Once on GitLab/GitHub it stays there.
function M.audience()
	if not need_review() then
		return
	end
	-- in the panel, the thread on that row (review notes live there)
	local row = vim.api.nvim_get_current_buf() == S.panel_buf and S.panel_rows[vim.api.nvim_win_get_cursor(0)[1]]
	local mine = vim.tbl_filter(function(t)
		return not t.remote and t.key:match("^t:") ~= nil
	end, row and row.thread and { row.thread } or threads_here())
	pick_thread(mine, "Switch who it is for", function(t)
		for _, n in ipairs(t.notes) do
			if n.mine and S.gl.posted[n.id] then
				return notify(("Already on %s: it stays there"):format(forge.name), vim.log.levels.WARN)
			end
		end
		local first = t.key:match("^t:(.+)")
		local to_forge = session.thread_state(S.session).audience[first] ~= "forge" -- stored: a second ;a may come before the redraw
		session.set_audience(S.session, first, to_forge and "forge" or nil)
		notify(to_forge and ("For %s now: ;P publishes it"):format(forge.name) or "For the agent now: ;S sends it")
		refresh()
	end)
end

-- GitLab threads resolve on GitLab; a thread only you and the agent see is marked resolved
-- beside the session.
local function resolve(t)
	S.folded[t.key] = nil
	if t.id then
		if not t.resolvable then
			return notify(forge.name .. " does not let this thread be resolved")
		end
		local _, err = forge.resolve(S.root, S.mr, t.id, not t.resolved)
		if err then
			return notify(forge.name .. ": " .. err, vim.log.levels.ERROR)
		end
		return refresh(true)
	end
	local first = t.key:match("^t:(.+)")
	if not first then
		return notify("A GitLab draft: publish it first")
	end
	session.set_resolved(S.session, first, not t.resolved)
	refresh()
end

-- Your notes in these threads: local comments, and replies you posted on GitLab.
local function own_notes(list)
	local out = {}
	for _, t in ipairs(list) do
		for _, n in ipairs(t.notes) do
			if (n.mine and n.id) or (n.note_id and n.yours) then
				table.insert(out, { note = n, thread = t })
			end
		end
	end
	return out
end

-- The text of a GitLab note with your old words swapped for the new ones, so a quote
-- (`file:line`) or replies posted with it stay.
local function swap(body, old, new)
	local from, to = (body or ""):find(old, 1, true)
	if not from then
		return new
	end
	return body:sub(1, from - 1) .. new .. body:sub(to + 1)
end

local function edit_note(item, text)
	local n, t = item.note, item.thread
	if not n.id then -- a reply you posted on GitLab
		local _, err = forge.edit_note(S.root, S.mr, n.note_id, text)
		if err then
			return notify(forge.name .. ": " .. err, vim.log.levels.ERROR)
		end
		return refresh(true)
	end
	local posted = S.gl.posted[n.id]
	if posted and posted.published then -- on GitLab, in its thread's first note
		if not t.note_id then
			return notify("Not found on GitLab yet: press R and try again", vim.log.levels.WARN)
		end
		local _, err = forge.edit_note(S.root, S.mr, t.note_id, swap(t.gl_body, n.body, text))
		if err then
			return notify(forge.name .. ": " .. err, vim.log.levels.ERROR)
		end
	elseif posted then -- still a GitLab draft
		local body
		for _, d in ipairs(forge.drafts(S.root, S.mr) or {}) do
			if d.id == posted.draft_id then
				body = d.note
			end
		end
		local _, err = forge.edit_draft(S.root, S.mr, posted.draft_id, swap(body, n.body, text))
		if err then
			return notify(forge.name .. ": " .. err, vim.log.levels.ERROR)
		end
	end
	local ok, err = session.set_content(S.session, n.id, text)
	if not ok then
		return notify(err, vim.log.levels.ERROR)
	end
	refresh(posted ~= nil)
end

function M.edit()
	if not need_review() then
		return
	end
	local items = own_notes(threads_here())
	local function go(item)
		input("edit", function(text)
			edit_note(item, text)
		end, item.note.body, item.thread)
	end
	if #items == 0 then
		return notify("None of your comments here")
	elseif #items == 1 then
		return go(items[1])
	end
	picker.select(items, {
		prompt = "Edit comment",
		format_item = function(item)
			return ("%s: %s"):format(item.note.author, (item.note.body:gsub("\n", " ")))
		end,
	}, function(item)
		if item then
			go(item)
		end
	end)
end

local function react_to(note_id)
	if not note_id then
		return notify("Only comments on GitLab take reactions (publish yours first)")
	end
	picker.select(threads.EMOJI, {
		prompt = "React",
		format_item = function(e)
			return e[2] .. "  " .. e[1]
		end,
	}, function(e)
		if not e then
			return
		end
		local _, err = forge.toggle_award(S.root, S.mr, note_id, e[1], S.me)
		if err then
			return notify(forge.name .. ": " .. err, vim.log.levels.ERROR)
		end
		refresh(true)
	end)
end

function M.made()
	if need_review() then
		pick_thread(threads_here(), "Show as it was made", show_made)
	end
end

function M.react()
	if need_review() then
		pick_thread(threads_here(), "React to", function(t)
			react_to(t.note_id)
		end)
	end
end

-- Images and links in the threads at the cursor, opened with the system's opener (the
-- browser): a terminal cannot draw images inside virtual lines.
local function open_links(notes)
	local links = {}
	for _, n in ipairs(notes) do
		vim.list_extend(links, markdown.links(n.body, project_url()))
	end
	if #links == 0 then
		return notify("No links or images in this thread")
	elseif #links == 1 then
		return vim.ui.open(links[1].url)
	end
	picker.select(links, {
		prompt = "Open",
		format_item = function(l)
			return l.label .. "  " .. l.url
		end,
	}, function(l)
		if l then
			vim.ui.open(l.url)
		end
	end)
end

function M.open_links()
	if need_review() then
		local notes = {}
		for _, t in ipairs(threads_here()) do
			vim.list_extend(notes, t.notes)
		end
		open_links(notes)
	end
end

-- The threads pane, on the right: every thread in the review (this file's first), one per
-- line, and below them the selected thread in full. Moving in the list follows the code to
-- that thread; moving in the code selects the thread on the line. The keys act on the
-- comment under the cursor in the thread, or on the selected thread from the list.
-- pane: { win, buf, key = selected thread, list, list_row = { [row] = i }, owner = { [row] = note } }

local function pane_open()
	return pane ~= nil and valid_win(pane.win)
end

local function pane_thread()
	for _, t in ipairs(S and S.threads or {}) do
		if pane and t.key == pane.key then
			return t
		end
	end
end

-- This file's threads first, then the other files', then the review-level ones.
local function pane_list()
	local cur = cur_file() and cur_file().path
	local list = vim.list_slice(S.threads)
	local function group(t)
		return t.path == cur and 0 or (t.path and 1 or 2)
	end
	table.sort(list, function(a, b)
		if group(a) ~= group(b) then
			return group(a) < group(b)
		end
		if (a.path or "") ~= (b.path or "") then
			return (a.path or "") < (b.path or "")
		end
		return (a.start_line or 0) < (b.start_line or 0)
	end)
	return list
end

draw_pane = function()
	if not pane_open() then
		pane = nil
		return
	end
	local width = vim.api.nvim_win_get_width(pane.win) - 1
	pane.list = pane_list()
	if not pane_thread() then
		pane.key = pane.list[1] and pane.list[1].key
	end
	local lines, list_row, owner, selected_row = {}, {}, {}, nil
	table.insert(lines, { { ("Threads %d"):format(#pane.list), "ReviewHeader" } })
	local group
	for i, t in ipairs(pane.list) do
		if (t.path or "") ~= group then
			group = t.path or ""
			table.insert(lines, { { clip_path(t.path or "review", width), "ReviewMeta" } })
		end
		local first = t.notes[1]
		local where = not t.path and "" or (not t.start_line and "file") or (t.start_line == t.end_line and ("L" .. t.start_line)) or ("L%d-%d"):format(t.start_line, t.end_line)
		local flags = (t.resolved and " ✓" or "") .. (t.outdated and " outdated" or "") .. (#t.notes > 1 and (" +" .. (#t.notes - 1)) or "")
		local body = (first.body or ""):gsub("%s+", " ")
		table.insert(lines, {
			{ " " .. initial(first.author) .. " ", { threads.author_hl(first), "ReviewBold" } },
			{ ("%-7s "):format(where), "ReviewMeta" },
			{ vim.fn.strcharpart(body, 0, math.max(10, width - 12 - vim.fn.strdisplaywidth(flags))), (t.resolved or t.outdated) and "ReviewMeta" or "ReviewBody" },
			{ flags, "ReviewMeta" },
		})
		list_row[#lines] = i
		if t.key == pane.key then
			selected_row = #lines
		end
	end
	table.insert(lines, { { ("─"):rep(width), "ReviewMeta" } })
	local t = pane_thread()
	if t then
		local tl, own = threads.lines(t, width - 2, false, { base = project_url(), forge = forge.name })
		for k, l in ipairs(tl) do
			table.insert(lines, l)
			owner[#lines] = own[k]
		end
	else
		table.insert(lines, { { "No comments yet: c on a line starts one", "ReviewMeta" } })
	end
	local cursor = vim.api.nvim_win_get_cursor(pane.win)
	write_chunks(pane.buf, lines)
	if selected_row then
		vim.api.nvim_buf_set_extmark(pane.buf, ns, selected_row - 1, 0, { line_hl_group = "ReviewCurrent" })
	end
	pane.list_row, pane.owner, pane.selected_row = list_row, owner, selected_row
	pcall(vim.api.nvim_win_set_cursor, pane.win, { math.min(cursor[1], #lines), 0 })
end

-- Go to a thread in the code, staying in the pane.
local function pane_follow(t)
	if t.path and pane_open() then
		goto_thread(t)
		vim.api.nvim_set_current_win(pane.win)
	end
end

local function pane_select(t, follow)
	pane.key = t.key
	draw_pane()
	if follow then
		pane_follow(t)
	end
end

-- The comment under the cursor (in the thread below the list), with its thread.
local function pane_note()
	local t = pane_thread()
	local i = t and pane.owner[vim.api.nvim_win_get_cursor(0)[1]]
	return t, i and t.notes[i], i
end

local function close_pane()
	if pane_open() then
		vim.api.nvim_win_close(pane.win, true)
	end
	pane = nil
	layout()
end

-- Open the pane (with the thread `key` selected), or close it when it is open and no
-- thread is asked for.
function M.pane(key)
	if not need_review() then
		return
	end
	if pane_open() and not key then
		return close_pane()
	end
	if graph_pane and valid_win(graph_pane.win) then
		M.graph() -- closes it: one pane on the right at a time
	end
	if not pane_open() then
		local buf = vim.api.nvim_create_buf(false, true)
		vim.bo[buf].bufhidden = "wipe"
		vim.bo[buf].filetype = "reviewthreads"
		local win
		vim.api.nvim_win_call(S.new_win, function()
			vim.cmd("botright vsplit")
			win = vim.api.nvim_get_current_win()
		end)
		vim.api.nvim_win_set_buf(win, buf)
		local wo = vim.wo[win]
		wo.number, wo.relativenumber, wo.signcolumn, wo.foldcolumn, wo.statuscolumn = false, false, "no", "0", ""
		wo.wrap, wo.cursorline, wo.winfixwidth, wo.fillchars = false, true, true, "eob: "
		local k = M.config.keys
		wo.winbar = ("%%#Comment# threads  <CR> go · %s reply · %s edit · %s resolve · %s close%%*%%<"):format(k.reply or "-", k.edit or "-", k.resolve or "-", "q")
		pane = { win = win, buf = buf, key = key, owner = {}, list_row = {}, list = {} }
		layout()
		local function map(lhs, fn)
			if lhs then
				vim.keymap.set("n", lhs, M.guard(fn), { buffer = buf, nowait = true })
			end
		end
		map("q", close_pane)
		map(k.threads, close_pane)
		map("<CR>", function()
			local i = pane.list_row[vim.api.nvim_win_get_cursor(0)[1]]
			if i then
				goto_thread(pane.list[i]) -- and stay in the code
			end
		end)
		map(k.next_comment, function()
			local row = pane.selected_row or 0
			for r = row + 1, vim.api.nvim_buf_line_count(buf) do
				if pane.list_row[r] then
					vim.api.nvim_win_set_cursor(0, { r, 0 })
					return pane_select(pane.list[pane.list_row[r]], true)
				end
			end
		end)
		map(k.prev_comment, function()
			for r = (pane.selected_row or 1) - 1, 1, -1 do
				if pane.list_row[r] then
					vim.api.nvim_win_set_cursor(0, { r, 0 })
					return pane_select(pane.list[pane.list_row[r]], true)
				end
			end
		end)
		map(k.reply, function()
			local t = pane_thread()
			if t then
				reply_to(t)
			end
		end)
		map(k.resolve, function()
			local t = pane_thread()
			if t then
				resolve(t)
			end
		end)
		map(k.edit, function()
			local t, n = pane_note()
			local items = n and own_notes({ { notes = { n } } }) or own_notes({ t })
			if #items == 0 then
				return notify("None of your comments here")
			end
			local function go(item)
				input("edit", function(text)
					edit_note({ note = item.note, thread = t }, text)
				end, item.note.body, t)
			end
			if #items == 1 then
				return go(items[1])
			end
			picker.select(items, {
				prompt = "Edit comment",
				format_item = function(item)
					return ("%s: %s"):format(item.note.author, (item.note.body:gsub("\n", " ")))
				end,
			}, function(item)
				if item then
					go(item)
				end
			end)
		end)
		map(k.delete, function()
			local t, n = pane_note()
			delete_from(n and { { notes = { n } } } or { t })
		end)
		map(k.react, function()
			local t, n, i = pane_note()
			if t then
				react_to(n and (n.note_id or (i == 1 and t.note_id)) or t.note_id)
			end
		end)
		map(k.open_links, function()
			local t, n = pane_note()
			if t then
				open_links(n and { n } or t.notes)
			end
		end)
		map(k.made, function()
			local t = pane_thread()
			if t then
				show_made(t)
			end
		end)
		-- Moving in the list selects (and follows the code to) the thread under the cursor.
		vim.api.nvim_create_autocmd("CursorMoved", {
			buffer = buf,
			callback = M.guard(function()
				local i = pane and pane.list_row[vim.api.nvim_win_get_cursor(0)[1]]
				local t = i and pane.list[i]
				if t and t.key ~= pane.key then
					pane_select(t, true)
				end
			end),
		})
	end
	if key then
		pane.key = key
	end
	draw_pane()
	vim.api.nvim_set_current_win(pane.win)
	if pane.selected_row then
		vim.api.nvim_win_set_cursor(pane.win, { pane.selected_row, 0 })
	end
end

-- <CR> in the code: the thread here, in the pane.
function M.thread_view()
	if need_review() then
		pick_thread(threads_here(), "Open thread", function(t)
			M.pane(t.key)
		end)
	end
end

-- Moving in the code selects the thread on that line in the pane.
function M.pane_follow_cursor()
	if not (S and pane_open()) then
		return
	end
	local win = vim.api.nvim_get_current_win()
	if win ~= S.new_win and win ~= S.old_win then
		return
	end
	local t = threads_here()[1]
	if t and t.key ~= pane.key then
		pane.key = t.key
		draw_pane()
	end
end

-- 👍 on the MR itself; again to take it back.
function M.upvote()
	if not need_review() then
		return
	end
	if not S.mr then
		return notify("Not reviewing a merge request (:ReviewMR)")
	end
	local _, err = forge.toggle_award(S.root, S.mr, nil, "thumbsup", S.me or forge.me(S.root))
	if err then
		return notify(forge.name .. ": " .. err, vim.log.levels.ERROR)
	end
	refresh(true)
end

function M.reply()
	if need_review() then
		pick_thread(threads_here(), "Reply to", reply_to)
	end
end

function M.resolve()
	if need_review() then
		pick_thread(threads_here(), "Resolve", resolve)
	end
end

function M.fold()
	if not need_review() then
		return
	end
	local list = threads_here()
	if #list == 0 then
		return vim.cmd("silent! normal! " .. vim.v.count1 .. "za") -- no thread: the code fold (za stays vim's)
	end
	for _, t in ipairs(list) do
		S.folded[t.key] = not folded(t)
	end
	render()
end

-- All of this file's threads open, or all folded when any is open.
function M.fold_all()
	if not need_review() then
		return
	end
	local path = cur_file() and cur_file().path
	local mine = vim.tbl_filter(function(t)
		return t.path == path and in_view(t)
	end, S.threads)
	local any_open = false
	for _, t in ipairs(mine) do
		any_open = any_open or not folded(t)
	end
	for _, t in ipairs(mine) do
		S.folded[t.key] = any_open
	end
	render()
end

-- Next/previous thread in this file, then on into the next file that has one.
function M.jump(d)
	if not need_review() then
		return
	end
	if in_all() then
		vim.api.nvim_set_current_win(S.new_win)
		local row, rows = vim.api.nvim_win_get_cursor(0)[1], {}
		for _, t in ipairs(S.threads) do
			table.insert(rows, t.path and in_view(t) and all_row(t.path, t.side, t.start_line and t.end_line) or nil)
		end
		table.sort(rows)
		local target = d > 0 and rows[1] or rows[#rows] -- round to the other end past the last
		for k = d > 0 and #rows or 1, d > 0 and 1 or #rows, -d do
			if (rows[k] - row) * d > 0 then
				target = rows[k]
			end
		end
		if target then
			vim.api.nvim_win_set_cursor(0, { target, 0 })
			return vim.cmd("silent! normal! zv")
		end
	end
	local buf = vim.api.nvim_get_current_buf()
	local side = buf == S.old_buf and "old" or "new"
	local function rows_of(path)
		local rows = {}
		for _, t in ipairs(S.threads) do
			if t.path == path and in_view(t) then
				if not t.start_line then
					rows[#rows + 1] = 1
				elseif t.side == side then
					rows[#rows + 1] = t.end_line
				end
			end
		end
		table.sort(rows)
		return rows
	end
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local path = buf == S.old_buf and cur_file().path or rel(buf)
	local rows = rows_of(path)
	local from, to, step = 1, #rows, 1
	if d < 0 then
		from, to, step = #rows, 1, -1
	end
	for k = from, to, step do
		if (d > 0 and rows[k] > row) or (d < 0 and rows[k] < row) then
			return vim.api.nvim_win_set_cursor(0, { rows[k], 0 })
		end
	end
	local n = #S.view.files
	for k = 1, n do
		local i = (S.cur - 1 + d * k) % n + 1
		local other = rows_of(S.view.files[i].path)
		if #other > 0 then
			M.open_file(i)
			if side == "old" then
				vim.api.nvim_set_current_win(S.old_win)
			end
			return pcall(vim.api.nvim_win_set_cursor, 0, { d > 0 and other[1] or other[#other], 0 })
		end
	end
	for _, t in ipairs(S.threads) do
		if t.unread and t.path and not in_view(t) then
			return goto_thread(t) -- a new reply on another commit's view
		end
	end
	notify("No other comments")
end

function M.toggle_reviewed()
	if not need_review() then
		return
	end
	local f = cur_file()
	if vim.api.nvim_get_current_buf() == S.panel_buf then
		local info = S.panel_rows[vim.api.nvim_win_get_cursor(0)[1]]
		f = info and info.file and S.view.files[info.file] or f
	end
	local ok, err = session.ensure(S.session, S.root, S.base, { f })
	if ok then
		ok, err = session.set_reviewed(S.session, f.path, not S.meta.reviewed[f.path])
	end
	if not ok then
		return notify(err, vim.log.levels.ERROR)
	end
	refresh()
end

-- Go to a thread wherever it is: switching commit and file as needed.
goto_thread = function(t)
	if not t.path then
		return
	end
	if t.start_line and not in_view(t) then
		local want, from = 0, nil
		for i, c in ipairs(S.commits) do
			if c.sha == t.commit then
				want = i
			end
			if t.anchor and c.parent == t.anchor.base then
				from = i -- made on a range of commits: it starts here
			end
		end
		M.select_commit(from and from < want and from or want, want)
	end
	for i, f in ipairs(S.view.files) do
		if f.path == t.path then
			if i ~= S.cur then
				M.open_file(i)
			end
			return cursor_to(t.path, t.side, t.end_line)
		end
	end
	notify(t.path .. " is not in this view")
end

-- The call graph of the changed functions, on the right in the threads pane's place: a
-- tree from callers down to what they call, each function numbered in the order to read it
-- (callees first), with its threads and the file's reviewed mark. The function at the
-- cursor is highlighted; <CR> goes to one, y copies the graph as mermaid. The file panel and
-- } follow the same order.
-- graph_pane: { win, buf, nodes, edges, guessed, rank = { [path] = n }, commit, current = key,
--   rows = { [row] = node } }
local function graph_open()
	return graph_pane ~= nil and valid_win(graph_pane.win)
end

local function close_graph()
	if graph_open() then
		vim.api.nvim_win_close(graph_pane.win, true)
	end
	graph_pane = nil
	layout()
end

-- Threads on a function's lines, and how many of their replies are new.
local function graph_marks(n)
	local count, unread = 0, 0
	for _, t in ipairs(n.first and S.threads or {}) do
		if t.path == n.path and t.start_line and t.start_line - 1 >= n.first and t.start_line - 1 <= n.last then
			count, unread = count + 1, unread + (t.unread or 0)
		end
	end
	return count, unread
end

draw_graph = function()
	if not graph_open() then
		graph_pane = nil
		return
	end
	local g = graph_pane
	local num, by_key, called = {}, {}, {}
	for i, n in ipairs(g.nodes) do
		num[n.key], by_key[n.key] = i, n
	end
	for _, list in pairs(g.edges) do
		for _, k in ipairs(list) do
			called[k] = true
		end
	end
	local lines, rows, shown = { { { "Call graph", "ReviewHeader" }, { "  numbers: review order, callees first", "ReviewMeta" } }, {} }, {}, {}
	local function walk(n, prefix, branch)
		local again = shown[n.key]
		shown[n.key] = true
		local line = { { prefix .. branch, "ReviewMeta" }, { ("%d "):format(num[n.key]), "ReviewMeta" }, { n.name, "ReviewHeader" } }
		table.insert(line, { ("  %s:%d"):format(vim.fn.fnamemodify(n.path, ":t"), n.row + 1), "ReviewMeta" })
		local count, unread = graph_marks(n)
		if count > 0 then
			table.insert(line, { ("  %d %s"):format(count, count == 1 and "thread" or "threads"), "ReviewSign" })
		end
		if unread > 0 then
			table.insert(line, { " · new", "ReviewNew" })
		end
		if S.meta.reviewed[n.path] then
			table.insert(line, { "  ✓", "ReviewReviewed" })
		end
		if again then
			table.insert(line, { "  ↑ above", "ReviewMeta" })
		end
		table.insert(lines, line)
		rows[#lines] = n
		if again then
			return
		end
		local kids = vim.tbl_map(function(k)
			return by_key[k]
		end, g.edges[n.key] or {})
		table.sort(kids, function(a, b)
			return num[a.key] < num[b.key]
		end)
		local inner = prefix .. (branch == "├─ " and "│  " or (branch == "" and "" or "   "))
		for i, kid in ipairs(kids) do
			walk(kid, inner, i == #kids and "└─ " or "├─ ")
		end
	end
	for _, n in ipairs(g.nodes) do -- callers no other changed function calls are the roots
		if not called[n.key] then
			walk(n, "", "")
		end
	end
	for _, n in ipairs(g.nodes) do -- only reached through a cycle
		if not shown[n.key] then
			walk(n, "", "")
		end
	end
	if g.guessed > 0 then
		vim.list_extend(lines, { {}, { { ("No LSP server for %d functions: their calls are matched by name, in the file"):format(g.guessed), "ReviewMeta" } } })
	end
	local cursor = vim.api.nvim_win_get_cursor(g.win)
	write_chunks(g.buf, lines)
	for row, n in pairs(rows) do
		if n.key == g.current then
			vim.api.nvim_buf_set_extmark(g.buf, ns, row - 1, 0, { line_hl_group = "ReviewCurrent" })
		end
	end
	g.rows = rows
	pcall(vim.api.nvim_win_set_cursor, g.win, { math.min(cursor[1], #lines), 0 })
end

-- Highlight the changed function the cursor is in (the innermost).
function M.graph_follow_cursor()
	if not (S and graph_open()) or vim.api.nvim_get_current_win() ~= S.new_win then
		return
	end
	local path, side, line = at_row(vim.api.nvim_win_get_buf(S.new_win), vim.api.nvim_win_get_cursor(S.new_win)[1])
	local row, best = side == "new" and line and line - 1 or -1, nil
	for _, n in ipairs(graph_pane.nodes) do
		if n.path == path and n.first and row >= n.first and row <= n.last and (not best or n.first > best.first) then
			best = n
		end
	end
	local key = best and best.key
	if key ~= graph_pane.current then
		graph_pane.current = key
		draw_graph()
	end
end

function M.graph()
	if not need_review() then
		return
	end
	if graph_open() then
		return close_graph()
	end
	notify("Building the call graph…")
	vim.cmd("redraw")
	local graph = require("tuicr_review.graph")
	local nodes, edges, guessed = graph.build(S.view)
	if #nodes == 0 then
		return notify("No changed code to graph")
	end

	local rank = {}
	for i, n in ipairs(nodes) do
		rank[n.path] = rank[n.path] or i
	end

	if pane_open() then
		close_pane() -- one pane on the right at a time
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].filetype = "reviewgraph"
	local win
	vim.api.nvim_win_call(S.new_win, function()
		vim.cmd("botright vsplit")
		win = vim.api.nvim_get_current_win()
	end)
	vim.api.nvim_win_set_buf(win, buf)
	local wo = vim.wo[win]
	wo.number, wo.relativenumber, wo.signcolumn, wo.foldcolumn, wo.statuscolumn = false, false, "no", "0", ""
	wo.wrap, wo.cursorline, wo.winfixwidth, wo.fillchars = false, true, true, "eob: "
	wo.winbar = "%#Comment# call graph  <CR> go · y copy as mermaid · q close%*%<"
	graph_pane = { win = win, buf = buf, nodes = nodes, edges = edges, guessed = guessed, rank = rank, commit = S.view.commit and S.view.commit.sha, rows = {} }
	local cur = S.view.files[S.cur]
	S.view.files = graph_order(vim.list_slice(S.view.files)) -- a new list: the all-files buffer is rebuilt
	for i, f in ipairs(S.view.files) do
		if f == cur then
			S.cur = i
		end
	end
	layout()
	local function map(lhs, fn)
		if lhs then
			vim.keymap.set("n", lhs, M.guard(fn), { buffer = buf, nowait = true })
		end
	end
	map("q", close_graph)
	map(M.config.keys.graph, close_graph)
	map("<CR>", function()
		local n = graph_pane.rows[vim.api.nvim_win_get_cursor(0)[1]]
		if n then
			-- start_line and commit: back to the view the graph was built in
			goto_thread({ path = n.path, side = "new", start_line = n.row + 1, end_line = n.row + 1, commit = graph_pane.commit })
		end
	end)
	map("y", function()
		vim.fn.setreg(vim.v.register, table.concat(graph.mermaid(nodes, edges), "\n") .. "\n")
		notify("Call graph copied as mermaid (:ReviewDiagram draws it)")
	end)
	if in_all() then
		show_all(S.cur, true)
	else
		render()
	end
	sync() -- the split ran WinLeave in the diff window, which took its review keys away
end

-- Visual rows over the panel's commit list, then <CR>: those commits as one diff.
function M.panel_select_range()
	local a, b = vim.fn.line("v"), vim.fn.line(".")
	vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
	local picked = {}
	for row = math.min(a, b), math.max(a, b) do
		local info = S and S.panel_rows[row]
		if info and info.commit and info.commit > 0 then
			table.insert(picked, info.commit)
		end
	end
	if #picked == 0 then
		return notify("Select rows in the commit list")
	end
	M.select_commit(math.min(unpack(picked)), math.max(unpack(picked)))
end

function M.panel_select()
	local info = S and S.panel_rows[vim.api.nvim_win_get_cursor(0)[1]]
	if not info then
		return
	elseif info.file then
		M.open_file(info.file)
	elseif info.commit then
		M.select_commit(info.commit)
	elseif info.thread then
		M.pane(info.thread.key)
	elseif info.url then
		vim.ui.open(info.url)
	end
end

function M.focus(d)
	if not S then
		return
	end
	local order = vim.tbl_filter(valid_win, { S.panel_win, S.old_win, S.new_win })
	local at = 0
	for i, w in ipairs(order) do
		if w == vim.api.nvim_get_current_win() then
			at = i
		end
	end
	local nxt = order[(at - 1 + d) % #order + 1]
	if valid_win(nxt) then
		vim.api.nvim_set_current_win(nxt)
	end
end

-- Sections like tuicr's `?`.
local HELP = {
	{ "Navigation", { "next_hunk", "prev_hunk", "next_file", "prev_file", "next_comment", "prev_comment", "next_commit", "prev_commit", "commits", "versions", "made", "focus_next", "focus_prev" } },
	{ "Comments", { "comment", "forge_comment", "audience", "file_comment", "note", "thread", "reply", "edit", "delete", "fold", "fold_all", "threads", "open_links" } },
	{ "Review", { "layout", "all_files", "reviewed", "graph", "refresh", "send", "send_thread", "close", "help" } },
	{ "GitLab and GitHub", { "publish", "resolve", "react", "upvote" } },
}

function M.help()
	local k = setmetatable({}, { __index = function(_, name)
		return M.config.keys[name] or "-"
	end })
	local lines, seen = {
		"Review keys, in the review's windows (/ searches, q closes)",
		"",
		"A review, start to end",
		"  1 Open     :Review the agent's work · :Review main a branch · :ReviewMR an MR/PR",
		("  2 Read     %s files · %s hunks · %s commits, %s picks one · %s marks the file reviewed"):format(k.next_file, k.next_hunk, k.next_commit, k.commits, k.reviewed),
		("  3 Comment  %s for the agent · %s for the MR/PR · %s switches (the header says which)"):format(k.comment, k.forge_comment, k.audience),
		("  4 Send     %s to Claude (asks which one) · %s to the MR/PR; the panel counts both"):format(k.send, k.publish),
		("  5 Again    replies and new code appear here: %s next · %s changes since · %s resolve"):format(k.next_comment, k.versions, k.resolve),
	}, {}
	for _, section in ipairs(HELP) do
		vim.list_extend(lines, { "", section[1] })
		for _, name in ipairs(section[2]) do
			seen[name] = true
			local lhs = M.config.keys[name]
			if lhs and ACTIONS[name] then
				table.insert(lines, ("  %-9s %s"):format(lhs, ACTIONS[name].desc))
			end
		end
	end
	for name, lhs in pairs(M.config.keys) do -- keys added in setup()
		if lhs and not seen[name] and ACTIONS[name] then
			table.insert(lines, ("  %-9s %s"):format(lhs, ACTIONS[name].desc))
		end
	end
	vim.list_extend(lines, {
		"",
		"Everywhere",
		"  <C-w>h/l  Move between panes",
		"  j / k     Past the last / first line, the next / previous file",
		"  gd K grr  LSP as usual (the diff windows are read-only); with every file in one",
		"            buffer they open the file first, and <C-o> comes back",
		"  panel     <CR> opens the file, commit or thread under the cursor",
		"",
		"Commands",
		"  :Review [rev]     Review against HEAD (HEAD~1 when clean) or the merge base with rev",
		"  :ReviewMR [iid]   Check out and review a GitLab MR or GitHub PR; also :Review !iid",
		"  :ReviewThreads    Every thread in one list",
		"  :ReviewClose      Close the review; always works, even when the review is broken",
		"  :ReviewHelp       This help",
	})
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	local width = 0
	for _, l in ipairs(lines) do
		width = math.max(width, vim.fn.strdisplaywidth(l) + 2)
	end
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		style = "minimal",
		row = 2,
		col = math.floor((vim.o.columns - width) / 2),
		width = width,
		height = math.min(#lines, vim.o.lines - 6),
		border = "rounded",
		title = " review help ",
	})
	vim.wo[win].winhighlight = FLOAT_WINHL
	for _, k in ipairs({ "q", "?", "<Esc>" }) do
		vim.keymap.set("n", k, function()
			vim.api.nvim_win_close(win, true)
		end, { buffer = buf, nowait = true })
	end
end

------------------------------------------------------------------------------- send, publish

-- Every tmux pane running Claude, the likeliest first: the one you picked last for this
-- checkout, then those in it, those in another checkout of the same repo (a git worktree, a
-- jj workspace), and the rest; within each, this tmux session's first.
local last_pane = {} -- root -> pane id
local function claude_panes()
	local here = vim.trim(vim.system({ "tmux", "display-message", "-p", "#{session_id}" }, { text = true }):wait().stdout or "")
	local out = vim.system({ "tmux", "list-panes", "-a", "-F", "#{pane_id}\t#{pane_current_command}\t#{session_id}\t#{session_name}:#{window_index}.#{pane_index}\t#{pane_current_path}\t#{pane_title}" }, { text = true }):wait().stdout or ""
	local mine, same, list = git.repo_ids(S.root), {}, {}
	for id, cmd, sid, name, path, title in out:gmatch("(%%%d+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\n]*)") do
		if cmd == "claude" then
			local p = { id = id, name = name, path = path, title = title, where = "another repo", rank = 4 }
			if path == S.root or vim.startswith(path, S.root .. "/") then
				p.where, p.rank = "this checkout", 0
			else
				if same[path] == nil then
					same[path] = false
					for k in pairs(git.repo_ids(path)) do
						same[path] = same[path] or mine[k] == true
					end
				end
				if same[path] then
					p.where, p.rank = "this repo, another checkout", 2
				end
			end
			p.rank = id == last_pane[S.root] and -1 or (p.rank + (sid == here and 0 or 1))
			table.insert(list, p)
		end
	end
	table.sort(list, function(a, b)
		if a.rank ~= b.rank then
			return a.rank < b.rank
		end
		return a.id < b.id
	end)
	return list
end

-- cb(pane) with the Claude pane to paste into, or cb(nil, why) when it can only be copied.
-- Nothing when you back out of the choice. A lone pane in this repo is taken as it is.
local function pick_claude(cb)
	if not vim.env.TMUX then
		return cb(nil, "")
	end
	local list = claude_panes()
	if #list == 0 then
		return cb(nil, " (no Claude pane in tmux)")
	elseif #list == 1 and list[1].rank <= 3 then
		return cb(list[1])
	end
	table.insert(list, { clipboard = true })
	picker.select(list, {
		prompt = "Send to which Claude",
		format_item = function(p)
			if p.clipboard then
				return "none: copy to the clipboard"
			end
			-- what it is working on (Claude's pane title) before where it runs
			return ("[%s%s]  %s  %s  %s"):format(p.where, p.id == last_pane[S.root] and ", last time" or "", p.title, vim.fn.fnamemodify(p.path, ":~"), p.name)
		end,
	}, function(p)
		if p then
			last_pane[S.root] = p.id
			cb(not p.clipboard and p or nil, "")
		end
	end)
end

-- Paste text into a Claude pane (no Enter), or copy it when there is none.
-- sent: tuicr-popup has marked the comments sent, so a copy that never reaches Claude should say so.
local function to_claude(out, sent, pane, why)
	vim.fn.setreg("+", out)
	if not pane then
		return notify("Review copied to the clipboard" .. why .. (sent and "; its comments now count as sent (edit one to send it again)" or ""))
	end
	vim.system({ "tmux", "load-buffer", "-b", "review", "-" }, { stdin = out }):wait()
	vim.system({ "tmux", "paste-buffer", "-p", "-d", "-b", "review", "-t", pane.id }):wait()
	notify(("Review pasted into Claude (%s, %s); press Enter there to send"):format(pane.name, pane.where))
end

-- Build the prompt with `tuicr-popup --deliver` (only: the first comment id of one thread) and
-- hand it to Claude.
local function deliver(only)
	local launcher = vim.fn.exepath("tuicr-popup")
	if launcher == "" then
		launcher = vim.fn.expand("~/.local/scripts/tuicr-popup")
	end
	if vim.fn.executable(launcher) ~= 1 then
		return notify("tuicr-popup is not installed (see the README's requirements): nothing sent", vim.log.levels.ERROR)
	end
	local args = { launcher, "--deliver", S.session }
	if only then
		vim.list_extend(args, { "--only", only })
	end
	-- the pane first: tuicr-popup marks the comments sent as it builds the prompt
	pick_claude(function(pane, why)
		vim.system(args, { text = true }, function(r)
			vim.schedule(function()
				local out = vim.trim(r.stdout or "")
				if r.code ~= 0 or out == "" or out:find("^tuicr:") then
					return notify(out ~= "" and out or vim.trim(r.stderr or "send failed"), vim.log.levels.WARN)
				end
				refresh()
				to_claude(out, true, pane, why)
			end)
		end)
	end)
end

-- Popup mode: quitting is sending (tuicr-popup builds the prompt when nvim exits).
function M.send()
	if not need_review() then
		return
	end
	if popup_mode() then
		return vim.cmd("confirm qa")
	end
	deliver()
end

-- A GitLab or GitHub thread as context for Claude: where it is, its code and every note. It is
-- not a tuicr comment, so there is nothing to reply to and nothing is marked sent.
local function forge_thread_text(t)
	local where = t.path or "the review"
	if t.start_line then
		where = ("%s:%s%s"):format(t.path, t.start_line == t.end_line and t.start_line or (t.start_line .. "-" .. t.end_line), t.side == "old" and " (old)" or "")
	end
	local out = {
		("A thread on %s %s%d (%s) at `%s`%s%s, for context:"):format(
			forge.name, forge.mark, S.mr.iid, S.mr.web_url or "", where,
			t.resolved and ", resolved" or "", t.outdated and ", outdated" or ""),
	}
	local code = t.start_line and not t.outdated and code_of(t.path, t.side)
	if code then
		table.insert(out, "```")
		vim.list_extend(out, code, t.start_line, t.end_line)
		table.insert(out, "```")
	end
	for _, n in ipairs(t.notes) do
		table.insert(out, ("> %s: %s"):format(n.author or "?", (n.body or ""):gsub("\n", "\n> ")))
	end
	return table.concat(out, "\n")
end

-- The thread at the cursor: yours with its unsent comments, through tuicr-popup like ;S; a
-- GitLab or GitHub thread as it stands.
function M.send_thread()
	if not need_review() then
		return
	end
	pick_thread(threads_here(), "Send to Claude", function(t)
		if t.remote then
			local text = forge_thread_text(t)
			return pick_claude(function(pane, why)
				to_claude(text, false, pane, why)
			end)
		end
		deliver(t.key:match("^t:(.+)"))
	end)
end

-- Post your unposted comments to the MR as drafts, then publish every draft you have on it
-- (also ones made in gitlab.nvim or the web UI) as one review. Agent replies stay local.
function M.publish()
	if not need_review() then
		return
	end
	local root = S.root
	if not S.mr then
		local mr, err = forge.for_head(root)
		if not mr then
			return notify(forge.name .. ": " .. err .. " (use :ReviewMR)", vim.log.levels.WARN)
		end
		S.mr, S.gl.mr = mr, mr
		forge.save(S.session, S.gl)
	else
		local fresh = forge.get(root, S.mr.iid) -- the MR may have moved on since you opened it
		if fresh then
			S.mr, S.gl.mr = fresh, fresh
			forge.save(S.session, S.gl)
		end
	end
	local mr = S.mr
	if S.view.commit then
		M.select_commit(0) -- lines are published as the whole range has them, not one commit
	end
	if git.head(root) ~= mr.diff_refs.head_sha then
		return notify(
			("MR %s%d head is %s but you have %s checked out: run :ReviewMR %d to update"):format(
				forge.mark,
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
	-- yours in threads for the MR/PR; threads for the agent stay local
	local for_forge = {}
	for _, t in ipairs(S.threads) do
		if t.forge then
			for _, n in ipairs(t.notes) do
				for_forge[n.id or ""] = true
			end
		end
	end
	local state = session.thread_state(S.session) -- read now: a ;a just before may not be drawn yet
	local pending = vim.deepcopy(vim.tbl_filter(function(c)
		local forge_bound = for_forge[c.id] or state.audience[state.parents[c.id] or c.id] == "forge"
		return forge_bound and not threads.is_agent(c.author) and not S.gl.posted[c.id]
	end, S.comments))
	local base_ok = S.base == mr.diff_refs.base_sha
	local parents = {}
	for _, c in ipairs(S.commits) do
		parents[c.sha] = c.parent
	end
	local first_of_thread = {}
	for _, t in ipairs(S.threads) do
		first_of_thread[t.key:match("^t:(.+)") or ""] = t
	end
	local anchors = S.thread_state.anchors
	for _, c in ipairs(pending) do
		-- where its code is now (follow_code), as GitLab keeps its own comments with their code
		local t = first_of_thread[c.id]
		if t and t.outdated and c.start_line then
			-- quoted as a line GitLab refuses is, which apply_remote links back to your comment
			c.content = ("`%s:%s, changed since`\n\n%s"):format(c.path, c.start_line, c.content)
			c.start_line = nil
		elseif t and t.stored then
			c.start_line, c.end_line = t.start_line, t.end_line
		end
		-- a comment made on a range of commits has that range's base
		local base = c.commit and (anchors[c.id] or anchors[S.thread_state.parents[c.id] or ""] or {}).base or parents[c.commit]
		if c.commit and base then
			c.refs = { base_sha = base, start_sha = base, head_sha = c.commit }
		elseif c.commit or (c.side == "old" and not base_ok) then
			c.start_line = nil -- lines from a commit or base outside this MR: post as a quoted note
		end
	end
	-- A reply of yours goes into the discussion its thread already has on GitLab; replies in a
	-- thread not on GitLab yet go up with its first comment, as one note.
	local thread_of = {}
	for _, t in ipairs(S.threads) do
		if not t.remote then
			for _, n in ipairs(t.notes) do
				if n.id then
					thread_of[n.id] = t
				end
			end
		end
	end
	local first_of, grouped = {}, {}
	for _, c in ipairs(pending) do
		local t = thread_of[c.id] or { key = c.id }
		if t.id then
			c.reply_to = t.id
			table.insert(grouped, c)
		elseif first_of[t.key] then
			local head = first_of[t.key]
			head.content = head.content .. "\n\n" .. c.content
			table.insert(head.also, c.id)
		else
			c.also = {}
			first_of[t.key] = c
			table.insert(grouped, c)
		end
	end
	pending = grouped
	local others = #vim.tbl_filter(function(t)
		return t.draft
	end, S.remote)
	for _, p in pairs(S.gl.posted) do -- posted before a publish that failed
		others = others + (p.published and 0 or 1)
	end
	if #pending == 0 and others == 0 then
		return notify(("Nothing to publish: `%s` comments are for the agent; `%s` (or `%s` on a thread) makes one for %s"):format(
			M.config.keys.comment or "c", M.config.keys.forge_comment or "gc", M.config.keys.audience or ";a", forge.name))
	end
	local msg = ("Publish to MR %s%d: %d comment(s)%s?"):format(
		forge.mark,
		mr.iid,
		#pending,
		others > 0 and (" plus %d draft(s) already on %s"):format(others, forge.name) or ""
	)
	if vim.fn.confirm(msg, "&Publish\n&Cancel", 2) ~= 1 then
		return
	end
	local files = {}
	for _, f in ipairs(S.files) do
		files[f.path] = f
	end
	local failures = forge.post(root, mr, pending, files, function(c, draft_id)
		for _, id in ipairs(vim.list_extend({ c.id }, c.also or {})) do
			S.gl.posted[id] = { draft_id = draft_id, published = false }
		end
		forge.save(S.session, S.gl)
	end)
	local _, perr = forge.publish_all(root, mr)
	if perr then
		table.insert(failures, "publish: " .. perr)
	else
		for _, p in pairs(S.gl.posted) do
			p.published = true
		end
		forge.save(S.session, S.gl)
	end
	render() -- before the message: it can hold the screen until a key
	vim.cmd.redraw()
	if #failures > 0 then
		notify("Some comments did not publish:\n" .. table.concat(failures, "\n"), vim.log.levels.ERROR)
	else
		notify(("Published to MR %s%d: %s"):format(forge.mark, mr.iid, mr.web_url or ""))
	end
	refresh(true)
end

------------------------------------------------------------------------------- setup

ACTIONS = {
	open = { fn = function() M.open() end, desc = "Open review" },
	mr = { fn = function() M.open_mr() end, desc = "Review a GitLab MR" },
	comment = {
		fn = function()
			local row = vim.api.nvim_win_get_cursor(0)[1]
			M.comment(row, row)
		end,
		visual = comment_visual,
		desc = "Comment on the line / selection, for the agent",
	},
	forge_comment = {
		fn = function()
			local row = vim.api.nvim_win_get_cursor(0)[1]
			M.comment(row, row, true)
		end,
		visual = function()
			comment_visual(true)
		end,
		desc = "Comment on the line / selection, for the MR/PR",
	},
	audience = { fn = function() M.audience() end, desc = "Thread here: for the agent, or for the MR/PR" },
	file_comment = { fn = M.file_comment, desc = "Comment on the file" },
	note = { fn = M.note, desc = "Comment on the review" },
	delete = { fn = M.delete, desc = "Delete your comment here" },
	reply = { fn = M.reply, desc = "Reply to the thread here" },
	edit = { fn = M.edit, desc = "Edit your comment here (also on GitLab)" },
	resolve = { fn = M.resolve, desc = "Resolve / reopen the thread here (on GitLab if it is there)" },
	react = { fn = M.react, desc = "React with an emoji to the GitLab thread here" },
	upvote = { fn = M.upvote, desc = "👍 the merge request (again: take it back)" },
	fold = { fn = M.fold, desc = "Fold / unfold the thread here (or the code)" },
	fold_all = { fn = function() M.fold_all() end, desc = "Fold / unfold every thread in the file" },
	next_comment = { fn = function() M.jump(1) end, desc = "Next comment" },
	prev_comment = { fn = function() M.jump(-1) end, desc = "Previous comment" },
	next_file = { fn = function() M.step(1) end, desc = "Next file" },
	prev_file = { fn = function() M.step(-1) end, desc = "Previous file" },
	next_hunk = { fn = function() M.hunk(1) end, desc = "Next hunk, on into the next file" },
	prev_hunk = { fn = function() M.hunk(-1) end, desc = "Previous hunk" },
	next_commit = { fn = function() M.step_commit(1) end, desc = "Next commit (after the last: all)" },
	prev_commit = { fn = function() M.step_commit(-1) end, desc = "Previous commit" },
	commits = { fn = M.pick_commit, desc = "Pick a commit from a list (the panel: V+<CR> for a range)" },
	reviewed = { fn = M.toggle_reviewed, desc = "Toggle file reviewed" },
	refresh = { fn = function() refresh(true) end, desc = "Reload comments and GitLab threads" },
	focus_next = { fn = function() M.focus(1) end, desc = "Next pane (panel, old, new)" },
	focus_prev = { fn = function() M.focus(-1) end, desc = "Previous pane" },
	layout = { fn = M.toggle_layout, desc = "Stacked / side by side (like tuicr's :diff)" },
	all_files = { fn = M.toggle_all, desc = "Every file in one buffer / the file at the cursor" },
	versions = { fn = M.versions, desc = "Changes since an earlier version (MR versions, or HEADs seen)" },
	made = { fn = M.made, desc = "The code as it was when the thread here was made" },
	thread = { fn = M.thread_view, desc = "The thread here, in the threads pane" },
	threads = { fn = function() M.pane() end, desc = "Threads pane: every thread, the selected one in full" },
	graph = { fn = M.graph, desc = "Call graph of the changed functions; files reordered callees first" },
	open_links = { fn = M.open_links, desc = "Open the thread's images and links in the browser" },
	send = { fn = M.send, desc = "Send unsent comments to Claude (several sessions: asks which)" },
	send_thread = { fn = M.send_thread, desc = "Send the thread at the cursor to Claude (a GitLab/GitHub one as context)" },
	publish = { fn = M.publish, desc = "Publish comments to the GitLab MR" },
	close = { fn = function() M.close() end, desc = "Close the review" },
	help = { fn = M.help, desc = "This help" },
}

function M.setup(opts)
	opts = opts or {}
	M.config.layout = opts.layout or M.config.layout
	M.config.keys = vim.tbl_extend("force", M.config.keys, opts.keys or {})
	if opts.leader == false then
		M.config.leader = {}
	else
		M.config.leader = vim.tbl_extend("force", M.config.leader, opts.leader or {})
	end
	set_highlights()
	all.syntax(function()
		return S and S.all
	end)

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
	cmd("ReviewThreads", function()
		M.pane()
	end, { desc = "Open / close the threads pane" })
	cmd("ReviewClose", function()
		M.close()
	end, { desc = "Close the review (always works, even when it is broken)" })
	cmd("ReviewHelp", M.help, { desc = "Review keys and commands" })
	cmd("ReviewGraph", M.graph, { desc = "Call graph of the changed functions; files reordered callees first" })
	cmd("ReviewDiagram", function(o)
		require("tuicr_review.diagram").show(o.args)
	end, { nargs = "?", complete = "file", desc = "Draw the ```mermaid block at the cursor, or [file], as text" })

	for name, lhs in pairs(M.config.leader) do
		local a = lhs and ACTIONS[name]
		if a then
			vim.keymap.set("n", lhs, a.fn, { desc = a.desc })
			if name == "comment" then
				vim.keymap.set("x", lhs, ":ReviewComment<CR>", { desc = a.desc })
			end
		end
	end

	vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_highlights })
	vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter" }, { group = group, callback = M.guard(sync) })
	vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
		group = group,
		callback = M.guard(function(ev)
			if S then
				deactivate(ev.event == "BufLeave" and ev.buf or vim.api.nvim_get_current_buf())
			end
		end),
	})
	vim.api.nvim_create_autocmd("VimResized", { group = group, callback = M.guard(layout) })
	-- Fixed widths for the file panel and threads pane, the code gets the rest: put back after
	-- any window opens or closes (nvim evens windows out on its own).
	vim.api.nvim_create_autocmd({ "WinNew", "WinClosed" }, {
		group = group,
		callback = function()
			vim.schedule(M.guard(function()
				if S and S.tab == vim.api.nvim_get_current_tabpage() then
					layout()
				end
			end))
		end,
	})
	vim.api.nvim_create_autocmd("CursorMoved", {
		group = group,
		callback = M.guard(function()
			M.all_follow_cursor()
			M.pane_follow_cursor()
			M.graph_follow_cursor()
		end),
	})
	vim.api.nvim_create_autocmd("TabClosed", {
		group = group,
		callback = function()
			if S and not vim.api.nvim_tabpage_is_valid(S.tab) then
				S.tab = nil
				M.close(true)
			end
		end,
	})
	-- Quitting nvim with a review open (popup mode's q is :qa) skips close(): do what
	-- teardown must not miss, or the replies stay "new" and the commit worktree registered.
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = group,
		callback = function()
			if S then
				session.set_seen(S.session)
			end
			if S and S.worktree then
				git.remove_worktree(S.root, S.worktree)
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWinEnter", {
		group = group,
		callback = M.guard(function()
			if S then
				render()
			end
		end),
	})
end

return M
