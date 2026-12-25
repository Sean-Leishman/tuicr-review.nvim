-- Threads: local tuicr comments grouped by where they sit (a reply is a comment at the same
-- anchor, which is also how agents answer), plus GitLab discussions and drafts. Drawn as
-- blocks of virtual lines under the code they are about.
local markdown = require("tuicr_review.markdown")

local M = {}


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

-- Where a comment sits, without its commit: an agent answering a comment made on one commit
-- replies with `tuicr review add`, which cannot record the commit.
local function spot_key(c)
	return table.concat({ c.path or "", c.start_line and (c.side or "new") or "", c.start_line or "", c.end_line or "" }, "|")
end

local function anchor_key(c)
	return table.concat({ c.commit or "", c.path or "", c.start_line and (c.side or "new") or "", c.start_line or "", c.end_line or "" }, "|")
end

-- ctx: { comments (oldest first), parents = {reply id = thread's first id},
--        resolved = {first id = true} (local threads), remote, delivered = {id},
--        posted = {id = {published}}, linked, mr, audience = {first id = "forge"}, forge = "GitLab" }
-- A comment starts its own thread unless it is a recorded reply (`a`), or an agent's: agents
-- answer with `tuicr review add` at the same spot, so theirs joins the latest thread there.
function M.build(ctx)
	local list, by_id, at, at_spot, by_draft = {}, {}, {}, {}, {}
	for _, c in ipairs(ctx.comments) do
		local key = anchor_key(c)
		local posted = ctx.posted[c.id]
		local t = by_id[(ctx.parents or {})[c.id]]
		if not t and posted then -- posted to GitLab as one note with an earlier comment
			t = by_draft[posted.draft_id]
		end
		if not t and is_agent(c.author) then
			local here = at[key] or (not c.commit and at_spot[spot_key(c)]) or {}
			t = here[#here]
			for i = #here, 1, -1 do -- the agent was sent the thread that is for it, not the MR/PR's
				if not here[i].forge then
					t = here[i]
					break
				end
			end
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
			-- who it is for: GitLab/GitHub, or the agent (comments posted before audiences were
			-- kept went to both, and count as the forge's)
			t.forge = (ctx.audience or {})[c.id] == "forge" or posted ~= nil
			t.anchor = (ctx.anchors or {})[c.id] -- the code it was made on
			at[key] = at[key] or {}
			table.insert(at[key], t)
			at_spot[spot_key(c)] = at_spot[spot_key(c)] or {}
			table.insert(at_spot[spot_key(c)], t)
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
			-- newer than the last time a review of this session closed (both UTC, ISO)
			if not ctx.seen or (c.created_at or ""):sub(1, 19) > ctx.seen:sub(1, 19) then
				table.insert(note.tags, "new")
				t.unread = (t.unread or 0) + 1
			end
		else
			note.kind, note.mine = "user", true
			if c.author == nil or c.author == "user" then
				note.author = ctx.me and ("@" .. ctx.me .. " (you)") or "you"
			else
				note.author = c.author
			end
			if t.forge then
				if posted then
					table.insert(note.tags, posted.published and "published" or "draft on " .. (ctx.forge or "GitLab"))
					note.published = posted.published
				else
					table.insert(note.tags, "not published")
				end
				note.done = posted and posted.published
			else
				local sent = ctx.delivered[c.id]
				local delivered = sent == true or sent == c.content
				table.insert(note.tags, delivered and "sent" or (sent and "edited, not sent" or "not sent"))
				note.done = delivered
			end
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

-- 64-bit FNV-1a mod 6, as tuicr hashes. ULL literals are LuaJIT syntax, so they are compiled
-- only there; plain Lua gets a stand-in.
local fnv_mod6 = jit
		and load([[
	local bit = require("bit")
	return function(name)
		local h = 0xcbf29ce484222325ULL
		for i = 1, #name do
			h = bit.bxor(h, name:byte(i)) * 0x100000001b3ULL
		end
		return tonumber(h % 6ULL)
	end
]])()
	or function(name)
		return #name % 6
	end

-- tuicr's author colours: FNV-1a of the name into its six-colour palette (ReviewAuthor1..6),
-- so a person has the same colour here as in tuicr. You have your own.
function M.author_hl(n)
	if n.kind == "user" then
		return "ReviewYou"
	end
	local name = (n.author or ""):gsub("^@", ""):gsub(" %(you%)$", "")
	return "ReviewAuthor" .. (fnv_mod6(name) + 1)
end

local function line_info(t)
	if not t.start_line then
		return ""
	end
	return t.start_line == t.end_line and ("L" .. t.start_line) or ("L%d-L%d"):format(t.start_line, t.end_line)
end

-- A thread as tuicr draws one: a box in the colour of whoever started it, a [@author] badge
-- per note in that author's colour, the body as plain text. Resolved threads start folded.
-- opts: { base = project URL for relative links and images }
-- Also returns, per line, the index of the note it belongs to (nil for the frame).
function M.lines(t, width, folded, opts)
	local first = t.notes[1]
	local border = M.author_hl(first)
	local states = {}
	-- who it is for: what you write in it goes there
	if t.remote then
		table.insert(states, "on " .. (opts and opts.forge or "GitLab"))
	elseif t.forge then
		table.insert(states, "→ " .. (opts and opts.forge or "GitLab"))
	elseif first.kind ~= "agent" then -- one the agent started is from it, not for it
		table.insert(states, "→ agent")
	end
	if t.draft then
		table.insert(states, "draft")
	end
	if t.unread then
		table.insert(states, t.unread == 1 and "new reply" or (t.unread .. " new replies"))
	end
	if t.resolved then
		table.insert(states, "resolved")
	end
	if t.outdated then
		table.insert(states, "outdated")
		if t.made and t.made.uncommitted then
			table.insert(states, "made on uncommitted changes")
		elseif t.made and t.made.head then
			table.insert(states, "made on " .. t.made.head:sub(1, 8))
		end
	end
	local corner = t.start_line and "├" or "╭"
	local function fill(used)
		return ("─"):rep(math.max(3, width - used))
	end
	local function header(lead, n, extra)
		local badge = (lead == "" and "[" or "↳ ") .. n.author .. (lead == "" and (#states > 0 and " " .. table.concat(states, " ") or "") .. "]" or "")
		local meta = {}
		if extra ~= "" then
			table.insert(meta, extra)
		end
		table.insert(meta, M.ago(n.time))
		vim.list_extend(meta, n.tags or {})
		local reactions = M.reaction_text(n.reactions)
		if reactions ~= "" then
			table.insert(meta, reactions)
		end
		local meta_text = (lead == "" and " " or " · ") .. table.concat(meta, " · ") .. " "
		local prefix = "  " .. corner .. "── "
		local used = vim.fn.strdisplaywidth(prefix .. badge .. meta_text)
		return {
			{ prefix, border },
			{ badge, { M.author_hl(n), "ReviewBold" } },
			{ meta_text, "ReviewMeta" },
			{ fill(used), border },
		}
	end
	if folded then -- one line, no box: a marker, who, where, and how it starts
		local text = (first.body or ""):gsub("%s+", " ")
		local more = #t.notes > 1 and (" · +%d %s"):format(#t.notes - 1, #t.notes == 2 and "reply" or "replies") or ""
		local head = "[" .. first.author .. (#states > 0 and (" " .. table.concat(states, " ")) or "") .. "]"
		local where = line_info(t)
		local room = width - vim.fn.strdisplaywidth("  ▸ " .. head .. " " .. where .. "  " .. more) - 2
		return {
			{
				{ "  ▸ ", border },
				{ head, { M.author_hl(first), "ReviewBold" } },
				{ (where ~= "" and (" " .. where) or "") .. "  ", "ReviewMeta" },
				{ vim.fn.strcharpart(text, 0, math.max(10, room)), "ReviewMeta" },
				{ more, "ReviewMeta" },
			},
		}, { 1 }
	end
	local out, owner = {}, {}
	local ft = t.path and vim.filetype.match({ filename = t.path }) or nil
	for i, n in ipairs(t.notes) do
		owner[#out + 1] = i
		table.insert(out, header(i == 1 and "" or "↳", n, i == 1 and line_info(t) or ""))
		local body_hl = n.done and "ReviewSent" or "ReviewBody"
		local body = markdown.render(n.body, width - 5, body_hl, { ft = ft, base = (opts or {}).base })
		for _, chunks in ipairs(body) do
			local line = { { "  │  ", border } }
			vim.list_extend(line, chunks)
			table.insert(out, line)
			owner[#out] = i
		end
	end
	table.insert(out, { { "  ╰" .. ("─"):rep(math.max(3, width - 3)), border } })
	return out, owner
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
		table.insert(flags, "+" .. (#t.notes - 1))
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
