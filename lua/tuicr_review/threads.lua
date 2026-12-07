-- Threads: local tuicr comments grouped by where they sit (a reply is a comment at the same
-- anchor, which is also how agents answer), plus GitLab discussions and drafts. Drawn as
-- blocks of virtual lines under the code they are about.
local markdown = require("tuicr_review.markdown")

local M = {}

M.AUTHOR_COLOURS = 8 -- ReviewAuthor1..8, one per author other than you and agents

local function is_agent(author)
	author = author or "user"
	return author:find("^agent") ~= nil or author:lower():find("claude") ~= nil
end
M.is_agent = is_agent

-- "2026-12-07T20:04:12.48+00:00" (tuicr) or "...Z" (GitLab), both UTC, as "5m ago".
function M.ago(iso, now)
	local y, mo, d, h, mi, s = (iso or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not y then
		return nil
	end
	local as_local = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s, isdst = false })
	local offset = os.time() - os.time(os.date("!*t"))
	local diff = (now or os.time()) - (as_local + offset)
	if diff < 60 then
		return "just now"
	elseif diff < 3600 then
		return ("%dm ago"):format(diff / 60)
	elseif diff < 86400 then
		return ("%dh ago"):format(diff / 3600)
	end
	return ("%dd ago"):format(diff / 86400)
end

-- GitLab's names for the reactions offered, and how they show.
M.EMOJI = {
	{ "thumbsup", "👍" },
	{ "thumbsdown", "👎" },
	{ "heart", "❤" },
	{ "tada", "🎉" },
	{ "eyes", "👀" },
	{ "rocket", "🚀" },
	{ "laughing", "😆" },
	{ "confused", "😕" },
}

-- "👍 2  🎉 1" for a list of { name, user }.
function M.reaction_text(list)
	local glyph, counts, order = {}, {}, {}
	for _, e in ipairs(M.EMOJI) do
		glyph[e[1]] = e[2]
	end
	for _, a in ipairs(list or {}) do
		if not counts[a.name] then
			table.insert(order, a.name)
		end
		counts[a.name] = (counts[a.name] or 0) + 1
	end
	local parts = {}
	for _, name in ipairs(order) do
		table.insert(parts, ("%s %d"):format(glyph[name] or (":" .. name .. ":"), counts[name]))
	end
	return table.concat(parts, "  ")
end

local function anchor_key(c)
	return table.concat({ c.commit or "", c.path or "", c.start_line and (c.side or "new") or "", c.start_line or "", c.end_line or "" }, "|")
end

-- ctx: { comments (oldest first), parents = {reply id = thread's first id},
--        resolved = {first id = true} (local threads), remote, delivered = {id},
--        posted = {id = {published}}, linked, mr }
-- A comment starts its own thread unless it is a recorded reply (`a`), or an agent's: agents
-- answer with `tuicr review add` at the same spot, so theirs joins the latest thread there.
function M.build(ctx)
	local list, by_id, at, by_draft = {}, {}, {}, {}
	for _, c in ipairs(ctx.comments) do
		local key = anchor_key(c)
		local posted = ctx.posted[c.id]
		local t = by_id[(ctx.parents or {})[c.id]]
		if not t and posted then -- posted to GitLab as one note with an earlier comment
			t = by_draft[posted.draft_id]
		end
		if not t and is_agent(c.author) and at[key] then
			t = at[key][#at[key]]
		end
		if not t then
			t = {
				key = "t:" .. c.id,
				path = c.path,
				side = c.start_line and (c.side or "new") or nil,
				start_line = c.start_line,
				end_line = c.end_line or c.start_line,
				commit = c.commit,
				notes = {},
			}
			t.resolved = (ctx.resolved or {})[c.id] == true
			at[key] = at[key] or {}
			table.insert(at[key], t)
			table.insert(list, t)
		end
		by_id[c.id] = t
		if posted then
			by_draft[posted.draft_id] = by_draft[posted.draft_id] or t
		end
		local note = { id = c.id, body = c.content, time = c.created_at, tags = {} }
		if is_agent(c.author) then
			note.kind, note.author = "agent", (c.author or ""):gsub("^agent:%s*", "")
			table.insert(note.tags, "ai-generated")
		else
			note.kind, note.mine = "user", true
			if c.author == nil or c.author == "user" then
				note.author = ctx.me and ("@" .. ctx.me .. " (you)") or "you"
			else
				note.author = c.author
			end
			if ctx.delivered[c.id] then
				table.insert(note.tags, "sent")
			end
			if posted then
				table.insert(note.tags, posted.published and "gitlab" or "gitlab draft")
				note.published = posted.published
			elseif ctx.mr then
				table.insert(note.tags, "draft")
			end
			note.done = ctx.delivered[c.id] and (posted and posted.published or not ctx.mr)
		end
		table.insert(t.notes, note)
	end
	-- Your comments published to GitLab: the thread takes the discussion's id, state and replies.
	for _, t in ipairs(list) do
		for _, n in ipairs(vim.list_slice(t.notes)) do
			local d = n.id and (ctx.linked or {})[n.id]
			if d then
				t.id, t.resolvable, t.resolved = d.id, d.resolvable, d.resolved
				t.note_id, t.gl_body = d.note_id, d.body
				n.note_id, n.reactions = d.note_id, d.reactions
				vim.list_extend(t.notes, d.replies)
				table.sort(t.notes, function(a, b)
					return (a.time or "") < (b.time or "")
				end)
			end
		end
	end
	vim.list_extend(list, ctx.remote)
	return list
end

-- The same colour for an author every time: you and agents have their own.
local function author_hl(n)
	if n.done then
		return "ReviewSent"
	elseif n.kind == "agent" then
		return "ReviewAgent"
	elseif n.kind == "user" then
		return "ReviewComment"
	end
	local sum = 0
	for i = 1, #(n.author or "") do
		sum = (sum * 31 + n.author:byte(i)) % 2 ^ 24
	end
	return "ReviewAuthor" .. (sum % M.AUTHOR_COLOURS + 1)
end

-- Virtual lines for one thread. Resolved threads start folded.
-- opts: { base = project URL for relative links and images }
function M.lines(t, width, folded, opts)
	local first = t.notes[1]
	local badges = {}
	if t.draft then
		table.insert(badges, "gitlab draft")
	end
	if t.resolved then
		table.insert(badges, "resolved")
	end
	if t.outdated then
		table.insert(badges, "outdated")
	end
	local hl = author_hl
	if folded then
		local text = (first.body or ""):gsub("%s+", " ")
		if vim.fn.strdisplaywidth(text) > width - 20 then
			text = vim.fn.strcharpart(text, 0, math.max(10, width - 21)) .. "…"
		end
		local more = #t.notes > 1 and (" · %d repl%s"):format(#t.notes - 1, #t.notes == 2 and "y" or "ies") or ""
		local badge = #badges > 0 and (" · " .. table.concat(badges, " · ")) or ""
		return { { { "  ▸ ", "ReviewBorder" }, { first.author, hl(first) }, { ": " .. text, "ReviewMeta" }, { more .. badge, "ReviewBadge" } } }
	end
	local out = {}
	for i, n in ipairs(t.notes) do
		local meta = {}
		local ago = M.ago(n.time)
		if ago then
			table.insert(meta, ago)
		end
		vim.list_extend(meta, n.tags or {})
		local reactions = M.reaction_text(n.reactions)
		if reactions ~= "" then
			table.insert(meta, reactions)
		end
		if i == 1 then
			vim.list_extend(meta, badges)
		end
		local lead = i == 1 and "  ┌─ " or "  │  ↳ "
		table.insert(out, {
			{ lead, "ReviewBorder" },
			{ n.author or "?", { hl(n), "ReviewBold" } },
			{ #meta > 0 and (" · " .. table.concat(meta, " · ")) or "", "ReviewMeta" },
		})
		local indent = i == 1 and "" or "   "
		local ft = t.path and vim.filetype.match({ filename = t.path }) or nil
		local body = markdown.render(n.body, width - 6 - #indent, hl(n), { ft = ft, base = (opts or {}).base })
		for _, chunks in ipairs(body) do
			local line = { { "  │ ", "ReviewBorder" }, { indent, hl(n) } }
			vim.list_extend(line, chunks)
			table.insert(out, line)
		end
	end
	table.insert(out, { { "  └─", "ReviewBorder" } })
	return out
end

-- One line, for lists.
function M.summary(t)
	local first = t.notes[1]
	local where = "review"
	if t.path then
		where = t.path
		if t.start_line then
			where = where .. ":" .. (t.start_line == t.end_line and t.start_line or (t.start_line .. "-" .. t.end_line))
			if t.side == "old" then
				where = where .. " (old)"
			end
		end
	end
	if t.commit then
		where = where .. " @" .. t.commit:sub(1, 8)
	end
	local flags = {}
	if #t.notes > 1 then
		table.insert(flags, (#t.notes - 1) .. "↳")
	end
	if t.resolved then
		table.insert(flags, "resolved")
	end
	if t.draft then
		table.insert(flags, "draft")
	end
	return ("%s  %s: %s%s"):format(
		where,
		first.author or "?",
		((first.body or ""):gsub("%s+", " ")),
		#flags > 0 and ("  [" .. table.concat(flags, ", ") .. "]") or ""
	)
end

return M
