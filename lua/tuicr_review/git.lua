-- Git side of the review: what changed between a base commit and the working tree.
-- The new side of every diff is the working tree, so it is always a real file buffer
-- (LSP, treesitter, edits). jj works through its colocated git repo, or, when it has none
-- (a non-colocated repo, or a `jj workspace add` workspace), through a shadow git dir.
local M = {}

local function run(cmd)
	local r = vim.system(cmd, { text = true }):wait()
	if r.code ~= 0 then
		return nil, vim.trim(r.stderr or "")
	end
	return r.stdout
end

-- A jj working copy with no .git of its own is reviewed through a shadow git dir of ours,
-- in the cache: it borrows jj's objects (objects/info/alternates), ignores /.jj/, and has
-- HEAD and its own index at @- (jj's "HEAD"). Every working-copy question is then plain git
-- (`git status`, `git diff HEAD`, untracked files), as in any repo, and nothing makes jj
-- snapshot. What must reach jj (fetching an MR, worktrees) goes to jj's real store instead.
local jjonly = {} -- root -> { store, shadow, head = sha the shadow is at, ops = jj op heads then }

function M.jj_only(root)
	return jjonly[root] ~= nil
end

local function shadow_dir(root, store)
	local dir = vim.fn.stdpath("cache") .. "/review/jjgit/" .. vim.fn.sha256(root):sub(1, 12)
	if not vim.uv.fs_stat(dir .. "/HEAD") then
		vim.fn.mkdir(dir, "p")
		local _, err = run({ "git", "init", "-q", "--bare", dir })
		if err then
			return nil, "git init: " .. err
		end
	end
	vim.fn.mkdir(dir .. "/info", "p")
	vim.fn.writefile({ "/.jj/" }, dir .. "/info/exclude")
	vim.fn.mkdir(dir .. "/objects/info", "p")
	vim.fn.writefile({ store .. "/objects" }, dir .. "/objects/info/alternates")
	return dir
end

-- A jj working copy's repo dir: .jj/repo, or for a `jj workspace add` workspace the repo that
-- file names.
local function jj_repo(root)
	local repo = root .. "/.jj/repo"
	local st = vim.uv.fs_stat(repo)
	if st and st.type == "file" then
		local f = io.open(repo)
		local to = f and vim.trim(f:read("*a")) or ""
		if f then
			f:close()
		end
		repo = to:sub(1, 1) == "/" and to or vim.fs.normalize(root .. "/.jj/" .. to)
	end
	return repo
end

-- What a directory is a checkout of: jj's repo dir, shared by every workspace, and git's
-- common dir, shared by every worktree. Two directories sharing either are one repo.
function M.repo_ids(dir)
	local ids = {}
	local jj = vim.fs.find(".jj", { upward = true, path = dir, type = "directory" })[1]
	local repo = jj and vim.uv.fs_realpath(jj_repo(vim.fs.dirname(jj)))
	if repo then
		ids[repo] = true
	end
	local common = run({ "git", "-C", dir, "rev-parse", "--path-format=absolute", "--git-common-dir" })
	common = common and vim.uv.fs_realpath(vim.trim(common))
	if common then
		ids[common] = true
	end
	return ids
end

-- jj's current operations: @- can only move when they change, and reading them is a stat
-- where asking jj is a process.
local function op_heads(root)
	local repo = jj_repo(root)
	local names = {}
	for name in vim.fs.dir(repo .. "/op_heads/heads") do
		table.insert(names, name)
	end
	table.sort(names)
	return table.concat(names, " ")
end

-- Point the shadow's HEAD and index at @-. Read without a snapshot (--ignore-working-copy),
-- and only when jj has done something since, since git commands run often.
local function sync(root)
	local s = jjonly[root]
	local ops = op_heads(root)
	if s.head and s.ops == ops then
		return s.head
	end
	-- the first parent, as git's HEAD would be for a merge
	local out = run({ "jj", "-R", root, "--ignore-working-copy", "--color", "never", "log", "--no-graph", "-r", "@", "-T", 'parents.map(|c| c.commit_id()).join("\n") ++ "\n"' })
	local sha = out and vim.split(vim.trim(out), "\n")[1]
	if sha and sha ~= "" and sha ~= s.head then
		-- recorded only once both took, so a failed sync (index lock) is retried next time
		if run({ "git", "--git-dir=" .. s.shadow, "update-ref", "--no-deref", "HEAD", sha }) and run({ "git", "--git-dir=" .. s.shadow, "read-tree", sha }) then
			-- stat data, so later diffs read only the files that changed (exit 1: some did)
			vim.system({ "git", "--git-dir=" .. s.shadow, "--work-tree=" .. root, "update-index", "-q", "--refresh" }):wait()
			s.head = sha
		end
	end
	if sha == s.head then
		s.ops = ops
	end
	return s.head
end

-- git for a repo root. store: run on jj's real store (fetch, worktrees, remotes), not the
-- shadow; ignored in a plain git repo.
function M.cmd(root, args, store)
	local s = jjonly[root]
	if not s then
		return vim.list_extend({ "git", "-C", root }, args)
	end
	if store then
		return vim.list_extend({ "git", "--git-dir=" .. s.store }, args)
	end
	sync(root)
	return vim.list_extend({ "git", "--git-dir=" .. s.shadow, "--work-tree=" .. root }, args)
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
	local repo = jj_repo(root)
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
	local top = run({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
	top = top and vim.trim(top)
	local jroot = vim.fn.executable("jj") == 1 and run({ "jj", "-R", dir, "root" })
	jroot = jroot and vim.trim(jroot)
	-- a colocated jj repo is its git repo; a jj repo inside some other git checkout is itself
	if top and not (jroot and vim.startswith(jroot, top .. "/")) then
		return top
	end
	if jroot then
		local store = jj_store(jroot)
		if not store then
			return nil, "This jj repo keeps no git store; only git-backed jj repos can be reviewed"
		end
		if not jjonly[jroot] then
			local shadow, err = shadow_dir(jroot, store)
			if not shadow then
				return nil, err
			end
			jjonly[jroot] = { store = store, shadow = shadow }
		end
		return jroot
	end
	return nil, "Not in a git repository"
end

-- Commit sha for a revision: a jj revset in jj repos (master@origin, trunk(), change ids),
-- falling back to git names (origin/master, HEAD~2).
function M.rev(root, rev)
	if M.is_jj(root) then
		-- origin/main is jj's main@origin: the git name is not a revset, and a jj-only store
		-- keeps remote bookmarks outside refs/remotes
		local remote, name = rev:match("^([^/~^@]+)/([^~^@]+)$")
		for _, r in ipairs({ rev, remote and (name .. "@" .. remote) }) do
			local out = M.jj(root, { "log", "--no-graph", "-r", r, "-T", 'commit_id ++ "\\n"' })
			local ids = out and vim.split(vim.trim(out), "\n", { trimempty = true }) or {}
			if #ids == 1 then
				return ids[1]
			elseif #ids > 1 then
				return nil, ("%s is %d commits in jj; give a single revision"):format(rev, #ids)
			end
		end
	end
	-- the shadow knows HEAD (HEAD~2); refs other than HEAD live in jj's store
	local sha, err = M.git(root, { "rev-parse", "--verify", "--quiet", rev .. "^{commit}" })
	if not sha and M.jj_only(root) then
		sha, err = M.git(root, { "rev-parse", "--verify", "--quiet", rev .. "^{commit}" }, true)
	end
	if not sha then
		return nil, ("Unknown revision %s%s"):format(rev, (err and err ~= "") and (": " .. err) or "")
	end
	return vim.trim(sha)
end

function M.head(root)
	if M.jj_only(root) then
		return sync(root) -- never stale: `jj new` moves the op heads
	end
	local out = M.git(root, { "rev-parse", "HEAD" })
	return out and vim.trim(out) or nil
end

-- Tracked files differ from HEAD (untracked files do not move any committed line). With a
-- path: that file is not as HEAD has it, untracked included.
function M.dirty(root, path)
	if path then
		return vim.trim(M.git(root, { "status", "--porcelain", "--", path }) or "") ~= ""
	end
	return vim.system(M.cmd(root, { "diff", "--quiet", "HEAD" })):wait().code ~= 0
end

-- Anything not committed, new files included (for saying so, not for line numbers).
function M.uncommitted(root)
	return vim.trim(M.git(root, { "status", "--porcelain" }) or "") ~= ""
end

-- What the background poll runs to notice the code changing, and how it reads HEAD from it.
function M.tree_cmd(root)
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
	local untracked = to and "" or M.git(root, { "ls-files", "--others", "--exclude-standard", "-z" }) or ""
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
	M.git(root, { "fetch", remote or "origin", sha }, true)
	return has() or nil, "commit " .. sha:sub(1, 8) .. " is not here and could not be fetched"
end

-- A commit of the working tree's tracked changes, nil when there are none. Unreferenced, so
-- git may prune it after a couple of weeks. Not in a jj-only repo: worktrees come from jj's
-- store, which cannot see the shadow's objects.
function M.snapshot(root)
	if M.jj_only(root) then
		return nil
	end
	local sha = vim.trim(M.git(root, { "stash", "create" }) or "")
	return sha ~= "" and sha or nil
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
