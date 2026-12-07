-- GitLab side of the review, through `glab api` (glab resolves :id from the repo's remote and
-- carries auth and self-hosted hosts). Comments go up as draft notes, the same server-side
-- drafts gitlab.nvim and the web UI show, and are published together as one review.
local git = require("tuicr_review.git")

local M = {}

M.remote = "origin"

local function glab(root, args, stdin)
	if vim.fn.executable("glab") ~= 1 then
		return nil, "glab is not installed (sudo dnf install glab; glab auth login)"
	end
	local r = vim.system(vim.list_extend({ "glab" }, args), { text = true, cwd = root, stdin = stdin }):wait()
	if r.code ~= 0 then
		local msg = vim.trim((r.stderr or "") ~= "" and r.stderr or (r.stdout or ""))
		return nil, msg ~= "" and msg or ("glab exited " .. r.code)
	end
	return r.stdout or ""
end

function M.api(root, method, path, body)
	local args = { "api", "--method", method, path }
	if body then
		vim.list_extend(args, { "--header", "Content-Type: application/json", "--input", "-" })
	end
	local out, err = glab(root, args, body and vim.json.encode(body) or nil)
	if not out then
		return nil, err
	end
	if vim.trim(out) == "" then
		return {}
	end
	local ok, v = pcall(vim.json.decode, out, { luanil = { object = true, array = true } })
	if not ok then
		return nil, "glab returned non-JSON: " .. out:sub(1, 200)
	end
	return v
end

local function mr_path(mr, rest)
	return ("projects/%d/merge_requests/%d%s"):format(mr.project_id, mr.iid, rest or "")
end

------------------------------------------------------------------------------- MRs

function M.list(root)
	return M.api(root, "GET", "projects/:id/merge_requests?state=opened&per_page=100&order_by=updated_at")
end

-- The fields a review needs, kept next to the tuicr session.
local function slim(mr)
	return {
		iid = mr.iid,
		project_id = mr.project_id,
		title = mr.title,
		author = mr.author and mr.author.username,
		web_url = mr.web_url,
		source_branch = mr.source_branch,
		target_branch = mr.target_branch,
		diff_refs = mr.diff_refs,
	}
end

function M.get(root, iid)
	local mr, err = M.api(root, "GET", "projects/:id/merge_requests/" .. iid)
	if not mr then
		return nil, err
	end
	if not mr.diff_refs or not mr.diff_refs.head_sha then
		return nil, ("MR !%s has no diff yet"):format(iid)
	end
	return slim(mr)
end

-- The open MR whose head is the checked-out commit (works on a detached jj HEAD too).
function M.for_head(root)
	local head = git.head(root)
	if not head then
		return nil, "no HEAD"
	end
	local list, err = M.api(root, "GET", "projects/:id/repository/commits/" .. head .. "/merge_requests")
	if not list then
		return nil, err
	end
	for _, mr in ipairs(list) do
		if mr.state == "opened" and mr.sha == head then
			return M.get(root, mr.iid)
		end
	end
	return nil, "No open MR has the checked-out commit as its head"
end

-- Put the MR head in the working copy. Fetches refs/merge-requests/N/head from the target
-- project, so MRs from forks work, plus the target branch so the base commit exists locally.
--   git: switch to a local branch named like the source branch (gitlab.nvim finds the MR from
--        it), creating it at the head; an existing branch elsewhere is never moved: detach.
--   jj:  `jj new <head>`, leaving your current change where it is.
function M.checkout(root, mr)
	local head = mr.diff_refs.head_sha
	local ok, err = git.git(root, {
		"fetch",
		M.remote,
		("+refs/merge-requests/%d/head:refs/remotes/%s/mr/%d"):format(mr.iid, M.remote, mr.iid),
		("+refs/heads/%s:refs/remotes/%s/%s"):format(mr.target_branch, M.remote, mr.target_branch),
	})
	if not ok then
		return nil, "git fetch: " .. err
	end
	if git.head(root) == head and not git.dirty(root) then
		return true
	end
	if git.is_jj(root) then
		local _, jerr = git.jj(root, { "new", head })
		if jerr then
			return nil, "jj new: " .. jerr
		end
	else
		if git.dirty(root) then
			return nil, "Uncommitted changes: commit or stash them before checking out the MR"
		end
		local branch = mr.source_branch
		local existing = git.git(root, { "rev-parse", "--verify", "--quiet", "refs/heads/" .. branch })
		local args
		if not existing then
			args = { "switch", "-c", branch, head }
		elseif vim.trim(existing) == head then
			args = { "switch", branch }
		else
			args = { "switch", "--detach", head }
		end
		local _, serr = git.git(root, args)
		if serr then
			return nil, "git switch: " .. serr
		end
	end
	if git.head(root) ~= head then
		return nil, "checkout did not land on the MR head " .. head:sub(1, 8)
	end
	return true
end

------------------------------------------------------------------------------- local state

-- { mr = slim mr, posted = { [tuicr comment id] = { draft_id, published } } }, beside the session.
function M.state_path(session)
	return (session:gsub("%.json$", "")) .. ".gitlab.json"
end

function M.load(session)
	local f = io.open(M.state_path(session))
	if not f then
		return { posted = {} }
	end
	local ok, v = pcall(vim.json.decode, f:read("*a"), { luanil = { object = true, array = true } })
	f:close()
	v = ok and v or {}
	v.posted = v.posted or {}
	return v
end

function M.save(session, state)
	local out = vim.deepcopy(state)
	if next(out.posted) == nil then
		out.posted = vim.empty_dict()
	end
	local f = assert(io.open(M.state_path(session), "w"))
	f:write(vim.json.encode(out))
	f:close()
end

------------------------------------------------------------------------------- positions

-- Hunks of base..head for one file, from a zero-context diff.
local function hunks(root, refs, old_path, new_path)
	local out = git.git(root, { "diff", "--no-color", "--unified=0", "-M", refs.base_sha, refs.head_sha, "--", old_path, new_path }) or ""
	local hs = {}
	for os, oc, ns, nc in out:gmatch("\n@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@") do
		table.insert(hs, {
			os = tonumber(os),
			oc = oc == "" and 1 or tonumber(oc),
			ns = tonumber(ns),
			nc = nc == "" and 1 or tonumber(nc),
		})
	end
	return hs
end

-- Classify a line of one side against the MR diff. Returns { old_line?, new_line?, old_pos,
-- new_pos }: an added line has only new_line, a removed line only old_line, an unchanged line
-- both. *_pos are GitLab's diff counters (set even on the side without a line) for line codes.
local function locate(hs, side, n)
	local delta = 0 -- new minus old, for lines above
	for _, h in ipairs(hs) do
		local s, c = h.ns, h.nc
		if side == "old" then
			s, c = h.os, h.oc
		end
		if c > 0 and n >= s and n < s + c then
			if side == "new" then
				return { new_line = n, new_pos = n, old_pos = h.oc == 0 and h.os + 1 or h.os + h.oc }
			end
			return { old_line = n, old_pos = n, new_pos = h.nc == 0 and h.ns + 1 or h.ns }
		end
		if (c > 0 and n >= s + c) or (c == 0 and n > s) then
			delta = delta + (h.nc - h.oc)
		else
			break
		end
	end
	if side == "new" then
		return { new_line = n, old_line = n - delta, new_pos = n, old_pos = n - delta }
	end
	return { old_line = n, new_line = n + delta, old_pos = n, new_pos = n + delta }
end

local function line_point(path, loc)
	return {
		line_code = ("%s_%d_%d"):format(M.sha1(path), loc.old_pos, loc.new_pos),
		type = (loc.new_line and not loc.old_line) and "new" or ((loc.old_line and not loc.new_line) and "old" or vim.NIL),
		old_line = loc.old_line or vim.NIL,
		new_line = loc.new_line or vim.NIL,
	}
end

function M.sha1(text)
	local r = vim.system({ "sha1sum" }, { stdin = text, text = true }):wait()
	return (r.stdout or ""):match("^(%x+)")
end

-- A GitLab position for a tuicr comment (shape as in gitlab.nvim's comment_helpers.go).
-- c.refs: the diff refs of the one commit a comment was written on, else the MR's.
function M.position(root, mr, file, c)
	local refs = c.refs or mr.diff_refs
	local old_path = file.old_path or file.path
	local hs = hunks(root, refs, old_path, file.path)
	local side = c.side == "old" and "old" or "new"
	local first = locate(hs, side, c.start_line)
	local last = locate(hs, side, c.end_line or c.start_line)
	local p = {
		position_type = "text",
		base_sha = refs.base_sha,
		start_sha = refs.start_sha,
		head_sha = refs.head_sha,
		old_path = old_path,
		new_path = file.path,
		old_line = last.old_line,
		new_line = last.new_line,
	}
	if (c.end_line or c.start_line) ~= c.start_line then
		p.line_range = { start = line_point(file.path, first), ["end"] = line_point(file.path, last) }
	end
	return p
end

------------------------------------------------------------------------------- drafts, publish

function M.edit_note(root, mr, note_id, body)
	return M.api(root, "PUT", mr_path(mr, "/notes/" .. note_id), { body = body })
end

function M.edit_draft(root, mr, draft_id, note)
	return M.api(root, "PUT", mr_path(mr, "/draft_notes/" .. draft_id), { note = note })
end

-- Emoji reactions, on a note or (note_id nil) on the MR itself. Toggles yours.
function M.toggle_award(root, mr, note_id, name, me)
	local base = mr_path(mr, (note_id and ("/notes/" .. note_id) or "") .. "/award_emoji")
	local awards, err = M.api(root, "GET", base)
	if not awards then
		return nil, err
	end
	for _, a in ipairs(awards) do
		if a.name == name and a.user and a.user.username == me then
			return M.api(root, "DELETE", base .. "/" .. a.id)
		end
	end
	return M.api(root, "POST", base, { name = name })
end

-- Every reaction on the MR and its notes in one GraphQL call:
-- { mr = { {name, user} }, notes = { [note id] = { {name, user} } } }.
function M.reactions(root, mr)
	local path = (mr.web_url or ""):match("^https?://[^/]+/(.-)/%-/merge_requests/")
	if not path then
		return nil, "no project path in the MR's URL"
	end
	local q = "query($path: ID!, $iid: String!) { project(fullPath: $path) { mergeRequest(iid: $iid) {"
		.. " awardEmoji { nodes { name user { username } } }"
		.. " notes(first: 100) { nodes { id awardEmoji { nodes { name user { username } } } } } } } }"
	local out, err = M.api(root, "POST", "graphql", { query = q, variables = { path = path, iid = tostring(mr.iid) } })
	local m = out and out.data and out.data.project and out.data.project.mergeRequest
	if not m then
		return nil, err or "no MR in the GraphQL reply"
	end
	local function list(nodes)
		local l = {}
		for _, a in ipairs(nodes or {}) do
			table.insert(l, { name = a.name, user = a.user and a.user.username })
		end
		return l
	end
	local res = { mr = list(m.awardEmoji and m.awardEmoji.nodes), notes = {} }
	for _, n in ipairs(m.notes and m.notes.nodes or {}) do
		local id = tonumber((n.id or ""):match("(%d+)$"))
		if id then
			res.notes[id] = list(n.awardEmoji and n.awardEmoji.nodes)
		end
	end
	return res
end

-- Your GitLab username, so your own notes read "you".
function M.me(root)
	local user = M.api(root, "GET", "user")
	return user and user.username
end

function M.drafts(root, mr)
	return M.api(root, "GET", mr_path(mr, "/draft_notes?per_page=100"))
end

function M.create_draft(root, mr, body)
	return M.api(root, "POST", mr_path(mr, "/draft_notes"), body)
end

function M.publish_all(root, mr)
	return M.api(root, "POST", mr_path(mr, "/draft_notes/bulk_publish"))
end

function M.discussions(root, mr)
	return M.api(root, "GET", mr_path(mr, "/discussions?per_page=100"))
end

-- Replies and resolving act on the MR straight away; only new comments go through drafts.
function M.reply(root, mr, discussion_id, body)
	return M.api(root, "POST", mr_path(mr, "/discussions/" .. discussion_id .. "/notes"), { body = body })
end

function M.resolve(root, mr, discussion_id, resolved)
	return M.api(root, "PUT", mr_path(mr, "/discussions/" .. discussion_id), { resolved = resolved })
end

-- Post each comment as a draft. A line GitLab refuses (outside the MR diff) or a file comment
-- on an older GitLab goes up as a general draft that quotes where it was.
-- comments: tuicr comments (c.reply_to: a discussion id to answer in instead); files: path ->
-- { path, old_path }. Returns failures.
function M.post(root, mr, comments, files, on_posted)
	local failures = {}
	for _, c in ipairs(comments) do
		-- Without commit_id GitLab moves a commit's comment onto the MR head when it publishes.
		local body = { note = c.content, commit_id = c.refs and c.refs.head_sha or nil }
		local where
		if c.reply_to then
			body.in_reply_to_discussion_id = c.reply_to
		elseif c.path and c.start_line then
			body.position = M.position(root, mr, files[c.path] or { path = c.path }, c)
			where = ("`%s:%s%s`"):format(
				c.path,
				c.start_line == (c.end_line or c.start_line) and c.start_line or (c.start_line .. "-" .. c.end_line),
				c.side == "old" and " (old)" or ""
			)
		elseif c.path then
			local refs = c.refs or mr.diff_refs
			body.position = {
				position_type = "file",
				base_sha = refs.base_sha,
				start_sha = refs.start_sha,
				head_sha = refs.head_sha,
				new_path = c.path,
				old_path = (files[c.path] or {}).old_path or c.path,
			}
			where = ("`%s`"):format(c.path)
		end
		local draft, err = M.create_draft(root, mr, body)
		if not draft and body.position then
			draft, err = M.create_draft(root, mr, { note = where .. "\n\n" .. c.content })
		end
		if draft and draft.id then
			on_posted(c, draft.id)
		else
			table.insert(failures, (where or "review note") .. ": " .. tostring(err))
		end
	end
	return failures
end

return M
