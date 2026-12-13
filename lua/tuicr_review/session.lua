-- Comments live in a tuicr session file, read and written only through `tuicr review`,
-- so agents reply with the same `tuicr review add` command tuicr-popup already gives them.
--
-- tuicr has no command that creates a session, so we write the file ourselves (format 1.3)
-- outside tuicr's own store and always address it by path. The tuicr TUI does not list
-- these sessions; the CLI, tuicr-popup and the agents all accept the path.
local git = require("tuicr_review.git")

local M = {}

local function tuicr()
	local bin = vim.env.TUICR_BIN or vim.fn.exepath("tuicr")
	if bin == "" then
		bin = vim.fn.expand("~/.cargo/bin/tuicr")
	end
	return bin
end

-- One session per repo and base commit: after the agent commits its fixes, a clean
-- `:Review` diffs against HEAD~1 again, which is the same base, so the thread continues.
-- A review opened by name (`:Review main`, an MR) keeps its session when the base moves (a
-- rebase onto main moves the merge base): key names it, and an index remembers the session.
function M.path(root, base, key)
	local dir = vim.fn.stdpath("data") .. "/review/sessions"
	vim.fn.mkdir(dir, "p")
	if not key then
		return dir .. "/" .. vim.fn.sha256(root .. "\0" .. base):sub(1, 16) .. ".json"
	end
	local index_path = dir .. "/index.json"
	local f = io.open(index_path)
	local index = {}
	if f then
		local ok, v = pcall(vim.json.decode, f:read("*a"))
		f:close()
		index = ok and type(v) == "table" and v or {}
	end
	local name = root .. "\0" .. key
	if index[name] and vim.uv.fs_stat(index[name]) then
		return index[name]
	end
	index[name] = dir .. "/" .. vim.fn.sha256(root .. "\0" .. base):sub(1, 16) .. ".json"
	local out = assert(io.open(index_path, "w"))
	out:write(vim.json.encode(index))
	out:close()
	return index[name]
end

-- Session paths work from tuicr 0.28; 0.30 is the release this is tested against.
M.supported = { "0.30" }

-- nil when the installed tuicr is a tested release, else why not.
function M.check_version()
	local r = vim.system({ tuicr(), "--version" }, { text = true }):wait()
	local version = r.code == 0 and (r.stdout or ""):match("(%d+%.%d+)%.%d+") or nil
	if not version then
		return "tuicr not found (cargo install tuicr --version 0.30.0)"
	end
	if not vim.tbl_contains(M.supported, version) then
		return ("tuicr %s is untested with this plugin (supported: %s); install one with cargo install tuicr --version 0.30.0"):format(
			version,
			table.concat(M.supported, ", ")
		)
	end
end

local function write_atomic(path, text)
	local tmp = path .. ".tmp"
	local f = assert(io.open(tmp, "w"))
	f:write(text)
	f:close()
	assert(vim.uv.fs_rename(tmp, path))
end

-- Create the session, or add any of `files` it does not list yet. tuicr refuses a comment
-- on a file the session does not contain. Existing entries (and their comments) win.
function M.ensure(path, root, base, files)
	local entries = vim.empty_dict()
	for _, f in ipairs(files) do
		entries[f.path] = {
			path = f.path,
			reviewed = false,
			status = f.status or "modified",
			file_comments = {},
			line_comments = vim.empty_dict(),
		}
	end
	if not vim.uv.fs_stat(path) then
		local now = os.date("!%Y-%m-%dT%H:%M:%SZ")
		local head = git.git(root, { "rev-parse", "HEAD" })
		write_atomic(
			path,
			vim.json.encode({
				id = "nvim-" .. vim.fn.sha256(path):sub(1, 12),
				version = "1.3",
				repo_path = root,
				branch_name = git.branch(root),
				base_commit = base,
				diff_source = (head and vim.trim(head) == base) and "working_tree" or "working_tree_and_commits",
				created_at = now,
				updated_at = now,
				review_comments = {},
				files = entries,
				session_notes = vim.NIL,
			})
		)
		return true
	end
	local r = vim.system({
		"jq",
		"--argjson",
		"new",
		vim.json.encode(entries),
		".files = ($new + .files)",
		path,
	}, { text = true }):wait()
	if r.code ~= 0 then
		return nil, "jq: " .. vim.trim(r.stderr)
	end
	write_atomic(path, r.stdout)
	return true
end

-- Run a jq filter over the session file and write the result back.
local function jq(path, filter, args)
	local cmd = { "jq" }
	for k, v in pairs(args or {}) do
		vim.list_extend(cmd, { "--arg", k, v })
	end
	vim.list_extend(cmd, { filter, path })
	local r = vim.system(cmd, { text = true }):wait()
	if r.code ~= 0 then
		return nil, "jq: " .. vim.trim(r.stderr)
	end
	write_atomic(path, r.stdout)
	return true
end

-- What `tuicr review comments` leaves out: reviewed marks per file and each comment's commit.
function M.meta(path)
	local meta = { reviewed = {}, commit = {} }
	local f = io.open(path)
	if not f then
		return meta
	end
	local ok, s = pcall(vim.json.decode, f:read("*a"), { luanil = { object = true, array = true } })
	f:close()
	if not ok then
		return meta
	end
	for name, file in pairs(s.files or {}) do
		meta.reviewed[name] = file.reviewed == true
		local all = vim.list_slice(file.file_comments or {})
		for _, list in pairs(file.line_comments or {}) do
			vim.list_extend(all, list)
		end
		for _, c in ipairs(all) do
			meta.commit[c.id] = c.commit_id
		end
	end
	return meta
end

function M.set_reviewed(path, file, reviewed)
	return jq(path, ".files[$f].reviewed = ($r == \"true\")", { f = file, r = tostring(reviewed) })
end

-- tuicr's CLI cannot set commit_id, which tuicr itself uses to show a comment only with the
-- commit it was written on.
function M.set_commit(path, id, sha)
	return jq(
		path,
		"(.files[].line_comments[]?[] | select(.id == $id) | .commit_id) = $sha"
			.. " | (.files[].file_comments[]? | select(.id == $id) | .commit_id) = $sha",
		{ id = id, sha = sha }
	)
end

-- What tuicr's comments cannot hold, kept beside the session:
--   parents   { [reply id] = id of the thread's first comment }
--   resolved  { [first id] = true }, local threads you resolved
--   anchors   { [id] = { lines, head, base } }: the code a comment was made on, and where
--   versions  { { sha, base, at } }: each HEAD the review has seen, oldest first
--   seen      when a review of this session last closed: agent notes after it are new
--   audience  { [first id] = "forge" }: threads for GitLab/GitHub; the rest are for the agent
local function threads_path(path)
	return (path:gsub("%.json$", "")) .. ".threads.json"
end

function M.thread_state(path)
	local state = { parents = {}, resolved = {}, anchors = {}, versions = {}, audience = {}, seen = nil }
	local f = io.open(threads_path(path))
	if f then
		local ok, v = pcall(vim.json.decode, f:read("*a"))
		f:close()
		if ok and type(v) == "table" then
			if v.parents == nil and v.resolved == nil then -- the first format: parents only
				v = { parents = v }
			end
			state.parents, state.resolved = v.parents or {}, v.resolved or {}
			state.anchors, state.versions, state.audience, state.seen = v.anchors or {}, v.versions or {}, v.audience or {}, v.seen
		end
	end
	return state
end

local function save_thread_state(path, state)
	local out = {
		parents = next(state.parents) and state.parents or vim.empty_dict(),
		resolved = next(state.resolved) and state.resolved or vim.empty_dict(),
		anchors = next(state.anchors) and state.anchors or vim.empty_dict(),
		audience = next(state.audience) and state.audience or vim.empty_dict(),
		versions = state.versions,
		seen = state.seen,
	}
	write_atomic(threads_path(path), vim.json.encode(out))
end

function M.set_parent(path, id, parent)
	local state = M.thread_state(path)
	state.parents[id] = parent
	save_thread_state(path, state)
end

function M.set_resolved(path, thread, resolved)
	local state = M.thread_state(path)
	state.resolved[thread] = resolved or nil
	save_thread_state(path, state)
end

function M.set_audience(path, thread, audience)
	local state = M.thread_state(path)
	state.audience[thread] = audience
	save_thread_state(path, state)
end

function M.set_anchor(path, id, anchor)
	local state = M.thread_state(path)
	state.anchors[id] = anchor
	save_thread_state(path, state)
end

function M.set_seen(path)
	local state = M.thread_state(path)
	state.seen = os.date("!%Y-%m-%dT%H:%M:%SZ")
	save_thread_state(path, state)
end

-- Record HEAD as a version when it is new.
function M.add_version(path, sha, base)
	local state = M.thread_state(path)
	local last = state.versions[#state.versions]
	if last and last.sha == sha then
		return
	end
	table.insert(state.versions, { sha = sha, base = base, at = os.date("!%Y-%m-%dT%H:%M:%SZ") })
	save_thread_state(path, state)
end

-- tuicr's CLI has no edit.
function M.set_content(path, id, text)
	return jq(path, "(.. | objects | select(.id? == $id and has(\"content\")) | .content) = $text", { id = id, text = text })
end

local function call(args, cb)
	vim.system(vim.list_extend({ tuicr(), "review" }, args), { text = true }, function(r)
		vim.schedule(function()
			if r.code ~= 0 then
				cb(nil, vim.trim(r.stderr ~= "" and r.stderr or r.stdout))
			else
				cb(r.stdout)
			end
		end)
	end)
end

-- target: { file?, line?, end_line?, side? } (no file: a review-level comment)
function M.add(path, target, text, cb)
	local args = { "add", "--session", path }
	if target.file then
		vim.list_extend(args, { "--target-file", target.file })
	end
	if target.line then
		vim.list_extend(args, { "--line", tostring(target.line), "--side", target.side or "new" })
		if target.end_line and target.end_line ~= target.line then
			vim.list_extend(args, { "--end-line", tostring(target.end_line) })
		end
	end
	vim.list_extend(args, { "--", text })
	call(args, cb)
end

function M.comments(path, cb)
	call({ "comments", "--session", path }, function(out, err)
		if not out then
			return cb(nil, err)
		end
		local ok, list = pcall(vim.json.decode, out, { luanil = { object = true, array = true } })
		cb(ok and list or nil, not ok and "bad JSON from tuicr" or nil)
	end)
end

-- Delete a comment and keep its thread together: when it started one, the oldest reply
-- (by_age: the thread's comment ids, oldest first) takes its place, with its code and
-- resolved mark.
function M.delete(path, id, by_age, cb)
	call({ "delete", "--session", path, "--comment-id", id }, function(out, err)
		if not err then
			local state = M.thread_state(path)
			local heir
			for _, r in ipairs(by_age) do
				if r ~= id and state.parents[r] == id then
					heir = heir or r
					state.parents[r] = heir ~= r and heir or nil
				end
			end
			if heir then
				state.anchors[heir] = state.anchors[heir] or state.anchors[id]
				state.resolved[heir] = state.resolved[id]
				state.audience[heir] = state.audience[id]
			end
			state.parents[id], state.anchors[id], state.resolved[id], state.audience[id] = nil, nil, nil, nil
			save_thread_state(path, state)
		end
		cb(out, err)
	end)
end

-- What tuicr-popup has sent to an agent: { [id] = the text sent, or true when it predates
-- tuicr-popup keeping the text }.
function M.delivered()
	local set = {}
	local dir = (vim.env.XDG_DATA_HOME or vim.fn.expand("~/.local/share")) .. "/tuicr-popup"
	local f = io.open(dir .. "/delivered-ids")
	if f then
		for id in f:lines() do
			set[id] = true
		end
		f:close()
	end
	f = io.open(dir .. "/delivered.json")
	if f then
		local ok, texts = pcall(vim.json.decode, f:read("*a"))
		f:close()
		for id, text in pairs(ok and type(texts) == "table" and texts or {}) do
			set[id] = text
		end
	end
	return set
end

return M
