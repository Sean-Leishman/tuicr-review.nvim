-- Git side of the review: what changed between a base commit and the working tree.
-- The new side of every diff is the working tree, so it is always a real file buffer
-- (LSP, treesitter, edits). jj works through its colocated git repo, or, when it has none,
-- through the git store it keeps in .jj, with jj for the working copy (see M.jj_only).
local M = {}

local function run(cmd)
	local r = vim.system(cmd, { text = true }):wait()
	if r.code ~= 0 then
		return nil, vim.trim(r.stderr or "")
	end
	return r.stdout
end

-- Roots of jj repos with no colocated .git -> the git store jj keeps their commits in.
local stores = {}

function M.jj_only(root)
	return stores[root] ~= nil
end

-- git for a repo root. bare: without the working tree (worktree commands, on jj's store).
function M.cmd(root, args, bare)
	local store = stores[root]
	if not store then
		return vim.list_extend({ "git", "-C", root }, args)
	end
	local cmd = { "git", "--git-dir=" .. store }
	if not bare then
		table.insert(cmd, "--work-tree=" .. root)
	end
	return vim.list_extend(cmd, args)
end

function M.git(root, args, bare)
	return run(M.cmd(root, args, bare))
end

function M.jj(root, args)
	return run(vim.list_extend({ "jj", "-R", root, "--color", "never" }, args))
end

function M.is_jj(root)
	return vim.uv.fs_stat(root .. "/.jj") ~= nil and vim.fn.executable("jj") == 1
end

-- The git store of a jj repo: .jj/repo (or the repo a workspace's .jj/repo file names),
-- then store/git_target, a path relative to the store.
local function jj_store(root)
	local repo = root .. "/.jj/repo"
	local st = vim.uv.fs_stat(repo)
	if st and st.type == "file" then
		local f = io.open(repo)
		local target = f and vim.trim(f:read("*a")) or ""
		if f then
			f:close()
		end
		repo = target:sub(1, 1) == "/" and target or (root .. "/.jj/" .. target)
	end
	local f = io.open(repo .. "/store/git_target")
	if not f then
		return nil
	end
	local target = vim.trim(f:read("*a"))
	f:close()
	local dir = target:sub(1, 1) == "/" and target or (repo .. "/store/" .. target)
	return vim.uv.fs_realpath(dir)
end

-- Repo root. A jj repo works through its colocated git repo, or through jj's own store.
function M.root(dir)
	local out = run({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
	if out then
		return vim.trim(out)
	end
	local jroot = vim.fn.executable("jj") == 1 and run({ "jj", "-R", dir, "root" })
	if jroot then
		jroot = vim.trim(jroot)
		local store = jj_store(jroot)
		if not store then
			return nil, "This jj repo keeps no git store; only git-backed jj repos can be reviewed"
		end
		stores[jroot] = store
		return jroot
	end
	return nil, "Not in a git repository"
end

-- Commit sha for a revision: a jj revset in jj repos (master@origin, trunk(), change ids),
-- falling back to git names (origin/master, HEAD~2).
function M.rev(root, rev)
	if M.is_jj(root) then
		local out = M.jj(root, { "log", "--no-graph", "-r", rev, "-T", 'commit_id ++ "\\n"' })
		local ids = out and vim.split(vim.trim(out), "\n", { trimempty = true }) or {}
		if #ids == 1 then
			return ids[1]
		elseif #ids > 1 then
			return nil, ("%s is %d commits in jj; give a single revision"):format(rev, #ids)
		end
	end
	local sha, err = M.git(root, { "rev-parse", "--verify", "--quiet", rev .. "^{commit}" })
	if not sha then
		return nil, ("Unknown revision %s%s"):format(rev, (err and err ~= "") and (": " .. err) or "")
	end
	return vim.trim(sha)
end

-- jj's working copy: @ (jj snapshots the files into it), and its parent, what git calls HEAD.
local function jj_commit(root, rev)
	local out = M.jj(root, { "log", "--no-graph", "-r", rev, "-T", 'commit_id ++ "\n"' })
	return out and vim.split(vim.trim(out), "\n")[1] or nil
end

function M.head(root)
	if M.jj_only(root) then
		return jj_commit(root, "@-")
	end
	local out = M.git(root, { "rev-parse", "HEAD" })
	return out and vim.trim(out) or nil
end

-- Tracked files differ from HEAD (untracked files do not move any committed line).
function M.dirty(root)
	if M.jj_only(root) then
		return vim.trim(M.jj(root, { "log", "--no-graph", "-r", "@", "-T", "empty" }) or "true") == "false"
	end
	return vim.system(M.cmd(root, { "diff", "--quiet", "HEAD" })):wait().code ~= 0
end

-- What the background poll runs to notice the code changing, and how it reads HEAD from it.
function M.tree_cmd(root)
	if M.jj_only(root) then
		return { "jj", "-R", root, "--color", "never", "log", "--no-graph", "-r", "@", "-T", 'commit_id ++ " " ++ parents.map(|c| c.commit_id()).join(",")' },
			function(out)
				return out:match("^%x+ (%x+)")
			end
	end
	return M.cmd(root, { "status", "--porcelain=v2", "--branch", "-z" }), function(out)
		return out:match("# branch%.oid (%x+)")
	end
end

-- What to diff the working tree against.
--   spec empty: HEAD when there are uncommitted changes, else HEAD~1 (the agent's last commit).
--   spec given: merge-base(spec, HEAD), so `:Review main` shows the branch, like an MR.
-- Returns base sha and the spec actually used.
function M.resolve_base(root, spec)
	if spec == nil or spec == "" then
		if M.jj_only(root) then
			spec = M.dirty(root) and "HEAD" or "HEAD~1"
			local sha = jj_commit(root, spec == "HEAD" and "@-" or "@--")
			if not sha then
				return nil, spec == "HEAD~1" and "No changes to review" or "no parent of @"
			end
			return sha, spec
		end
		local status = M.git(root, { "status", "--porcelain" })
		spec = (status and status ~= "") and "HEAD" or "HEAD~1"
		local sha, err = M.git(root, { "rev-parse", "--verify", "--quiet", spec .. "^{commit}" })
		if not sha then
			return nil, spec == "HEAD~1" and "No changes to review" or err
		end
		return vim.trim(sha), spec
	end
	local target, rerr = M.rev(root, spec)
	if not target then
		return nil, rerr
	end
	local sha, err = M.git(root, { "merge-base", target, M.head(root) or "HEAD" })
	if not sha then
		return nil, ("Cannot resolve %s: %s"):format(spec, err ~= "" and err or "no merge base with HEAD")
	end
	return vim.trim(sha), spec
end

M.EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

local STATUS = { A = "added", M = "modified", T = "modified", D = "deleted", R = "renamed", C = "copied" }

-- Changed files, base -> working tree (untracked files included), or base -> `to` when given.
-- Each: { path = new path, old_path = path at base, status = tuicr FileStatus }.
function M.changed_files(root, base, to)
	local untracked_too = not to
	if not to and M.jj_only(root) then
		to = jj_commit(root, "@") -- jj tracks new files itself: @ holds the working copy
		untracked_too = false
	end
	local out, err = M.git(root, { "diff", "--name-status", "-z", "-M", base, to })
	if not out then
		return nil, err
	end
	local parts = vim.split(out, "\0", { plain = true })
	local files, i = {}, 1
	while i <= #parts and parts[i] ~= "" do
		local code = parts[i]:sub(1, 1)
		if code == "R" or code == "C" then
			table.insert(files, { status = STATUS[code], old_path = parts[i + 1], path = parts[i + 2] })
			i = i + 3
		else
			table.insert(files, { status = STATUS[code] or "modified", old_path = parts[i + 1], path = parts[i + 1] })
			i = i + 2
		end
	end
	local untracked = not untracked_too and "" or M.git(root, { "ls-files", "--others", "--exclude-standard", "-z" }) or ""
	for _, path in ipairs(vim.split(untracked, "\0", { plain = true, trimempty = true })) do
		table.insert(files, { status = "added", path = path })
	end
	table.sort(files, function(a, b)
		return a.path < b.path
	end)
	return files
end

-- Commits in base..head, oldest first: { sha, parent, subject, change? } (change: jj change
-- id; parent: the first parent, or the empty tree for a root commit).
function M.commits(root, base, head)
	local out, err = M.git(root, { "log", "--reverse", "--format=%H%x09%P%x09%s", base .. ".." .. head })
	if not out then
		return nil, err
	end
	local list, by_sha = {}, {}
	for sha, parents, subject in out:gmatch("(%x+)\t([^\t]*)\t([^\n]*)") do
		local c = { sha = sha, parent = parents:match("%x+") or M.EMPTY_TREE, subject = subject }
		table.insert(list, c)
		by_sha[sha] = c
	end
	if #list > 0 and M.is_jj(root) then
		local ids = M.jj(root, { "log", "--no-graph", "-r", base .. ".." .. head, "-T", 'commit_id ++ " " ++ change_id.shortest(8) ++ "\\n"' })
		for sha, change in (ids or ""):gmatch("(%x+) (%S+)") do
			if by_sha[sha] then
				by_sha[sha].change = change
			end
		end
	end
	return list
end

-- A checkout of `sha` for reviewing one commit with real files (so LSP attaches).
-- Returns dir, err, ours. A checkout you already have at that commit with no changes (your
-- own, or another worktree) is used as it is. Otherwise a detached worktree of ours, one per
-- repo, moved between commits so its language server is reused.
function M.worktree(root, sha)
	local list = M.git(root, { "worktree", "list", "--porcelain" }, true) or ""
	local dir = vim.fn.stdpath("cache") .. "/review/worktrees/" .. vim.fn.sha256(root):sub(1, 12)
	for path, head in list:gmatch("worktree ([^\n]+)\nHEAD (%x+)") do
		if head == sha and path ~= dir and vim.system({ "git", "-C", path, "diff", "--quiet", "HEAD" }):wait().code == 0 then
			return path, nil, false
		end
	end
	if not vim.uv.fs_stat(dir .. "/.git") then
		vim.fn.mkdir(vim.fn.fnamemodify(dir, ":h"), "p")
		M.git(root, { "worktree", "prune" }, true)
		local _, err = M.git(root, { "worktree", "add", "--detach", "--force", dir, sha }, true)
		if err then
			return nil, "git worktree add: " .. err
		end
		return dir, nil, true
	end
	local _, err = M.git(dir, { "checkout", "--detach", "--force", sha })
	if err then
		return nil, "git checkout in worktree: " .. err
	end
	return dir, nil, true
end

function M.remove_worktree(root, dir)
	M.git(root, { "worktree", "remove", "--force", dir }, true)
end

-- Make sure a commit is here, fetching it by sha when it is not (an older MR version).
function M.ensure_commit(root, sha, remote)
	local function has()
		return vim.system(M.cmd(root, { "cat-file", "-e", sha .. "^{commit}" })):wait().code == 0
	end
	if has() then
		return true
	end
	M.git(root, { "fetch", remote or "origin", sha })
	return has() or nil, "commit " .. sha:sub(1, 8) .. " is not here and could not be fetched"
end

-- Lines of a file at the base commit; {} when it did not exist there.
function M.show(root, base, path)
	if not path then
		return {}
	end
	local out = M.git(root, { "show", base .. ":" .. path })
	if not out then
		return {}
	end
	local lines = vim.split(out, "\n", { plain = true })
	if lines[#lines] == "" then
		table.remove(lines)
	end
	return lines
end

function M.branch(root)
	local out = M.git(root, { "rev-parse", "--abbrev-ref", "HEAD" })
	return out and vim.trim(out) or nil
end

return M
