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
function M.path(root, base)
	local dir = vim.fn.stdpath("data") .. "/review/sessions"
	vim.fn.mkdir(dir, "p")
	return dir .. "/" .. vim.fn.sha256(root .. "\0" .. base):sub(1, 16) .. ".json"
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

function M.delete(path, id, cb)
	call({ "delete", "--session", path, "--comment-id", id }, cb)
end

-- Ids tuicr-popup has already sent to an agent.
function M.delivered()
	local set = {}
	local file = (vim.env.XDG_DATA_HOME or vim.fn.expand("~/.local/share")) .. "/tuicr-popup/delivered-ids"
	local f = io.open(file)
	if f then
		for id in f:lines() do
			set[id] = true
		end
		f:close()
	end
	return set
end

return M
