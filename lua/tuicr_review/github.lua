-- GitHub side of the review, through `gh api`. It hands the review the same shapes gitlab.lua
-- does (discussions with notes and positions, drafts, reactions), so the rest of the plugin
-- does not know which forge it talks to. Drafts are your pending review: new comments go into
-- it as review threads and publishing submits it as one review (event COMMENT).
local git = require("tuicr_review.git")
local gitlab = require("tuicr_review.gitlab")

local M = {}

M.name, M.mark, M.remote = "GitHub", "#", gitlab.remote
-- Forge-neutral parts: the checkout and the state kept beside the session.
M.checkout, M.state_path, M.load, M.save = gitlab.checkout, gitlab.state_path, gitlab.load, gitlab.save

local function args_for(method, path, body)
	local args = { "gh", "api", "--method", method, path }
	if body then
		vim.list_extend(args, { "--input", "-" })
	end
	return args, body and vim.json.encode(body) or nil
end

local function parse(r)
	if r.code ~= 0 then
		local msg = vim.trim((r.stderr or "") ~= "" and r.stderr or (r.stdout or ""))
		return nil, msg ~= "" and msg or ("gh exited " .. r.code)
	end
	local out = r.stdout or ""
	if vim.trim(out) == "" then
		return {}
	end
	local ok, v = pcall(vim.json.decode, out, { luanil = { object = true, array = true } })
	if not ok then
		return nil, "gh returned non-JSON: " .. out:sub(1, 200)
	end
	if v.errors then -- GraphQL reports failures in the body with exit 0
		return nil, table.concat(vim.tbl_map(function(e)
			return e.message or vim.inspect(e)
		end, v.errors), "; ")
	end
	return v
end

local function missing()
	if vim.fn.executable("gh") ~= 1 then
		return "gh is not installed (https://cli.github.com; gh auth login)"
	end
end

function M.api(root, method, path, body)
	local err = missing()
	if err then
		return nil, err
	end
	local args, stdin = args_for(method, path, body)
	return parse(vim.system(args, { text = true, cwd = root, stdin = stdin }):wait())
end

function M.api_async(root, method, path, body, cb)
	local err = missing()
	if err then
		return cb(nil, err)
	end
	local args, stdin = args_for(method, path, body)
	vim.system(args, { text = true, cwd = root, stdin = stdin }, function(r)
		vim.schedule(function()
			cb(parse(r))
		end)
	end)
end

local function gql(root, query, variables)
	local v, err = M.api(root, "POST", "graphql", { query = query, variables = variables })
	return v and v.data, err
end

-- "owner/name" from the remote's URL (no .git needed, so jj-only repos work).
local repos = {}
local function repo(root)
	if not repos[root] then
		local url = vim.trim(git.git(root, { "config", "--get", "remote." .. M.remote .. ".url" }, true) or "")
		repos[root] = url:match("github%.com[:/](.-)%.git$") or url:match("github%.com[:/](.-)/?$") or ""
	end
	return repos[root]
end

local function owner_name(mr)
	return mr.repo:match("^([^/]+)/(.+)$")
end

------------------------------------------------------------------------------- PRs

-- An open PR as the MR picker shows one.
local function listed(pr)
	return {
		iid = pr.number,
		title = pr.title,
		author = { username = pr.user and pr.user.login },
		web_url = pr.html_url,
		source_branch = pr.head and pr.head.ref,
		target_branch = pr.base and pr.base.ref,
		updated_at = pr.updated_at,
		draft = pr.draft,
		description = pr.body or "",
		labels = vim.tbl_map(function(l)
			return l.name
		end, pr.labels or {}),
		reviewers = vim.tbl_map(function(u)
			return { username = u.login }
		end, pr.requested_reviewers or {}),
	}
end

-- Open PRs, most recently updated first. scope: "all", "review" (your review is requested)
-- or "mine" (you opened them).
function M.list(root, scope, me)
	local prs, err = M.api(root, "GET", ("repos/%s/pulls?state=open&sort=updated&direction=desc&per_page=100"):format(repo(root)))
	if not prs then
		return nil, err
	end
	me = me or (scope ~= "all" and M.me(root))
	local out = {}
	for _, pr in ipairs(prs) do
		local pr_ = listed(pr)
		local keep = scope == "all"
			or (scope == "mine" and pr_.author.username == me)
			or (scope == "review" and vim.iter(pr_.reviewers):any(function(r)
				return r.username == me
			end))
		if keep then
			table.insert(out, pr_)
		end
	end
	return out
end

function M.get(root, number)
	local r = repo(root)
	local pr, err = M.api(root, "GET", ("repos/%s/pulls/%s"):format(r, number))
	if not pr then
		return nil, err
	end
	-- GitHub diffs a PR from the merge base, as GitLab's base_sha does
	local cmp, cerr = M.api(root, "GET", ("repos/%s/compare/%s...%s"):format(r, pr.base.sha, pr.head.sha))
	if not cmp then
		return nil, cerr
	end
	return {
		iid = pr.number,
		node_id = pr.node_id,
		repo = r,
		title = pr.title,
		author = pr.user and pr.user.login,
		web_url = pr.html_url,
		source_branch = pr.head.ref,
		target_branch = pr.base.ref,
		diff_refs = { base_sha = cmp.merge_base_commit.sha, start_sha = pr.base.sha, head_sha = pr.head.sha },
	}
end

-- The open PR whose head is the checked-out commit.
function M.for_head(root)
	local head = git.head(root)
	if not head then
		return nil, "no HEAD"
	end
	local list, err = M.api(root, "GET", ("repos/%s/commits/%s/pulls"):format(repo(root), head))
	if not list then
		return nil, err
	end
	for _, pr in ipairs(list) do
		if pr.state == "open" and pr.head.sha == head then
			return M.get(root, pr.number)
		end
	end
	return nil, "No open PR has the checked-out commit as its head"
end

-- The same lookup in the background, for a review opened without naming its PR: cb(pr) only
-- when there is one.
function M.for_head_async(root, head, cb)
	M.api_async(root, "GET", ("repos/%s/commits/%s/pulls"):format(repo(root), head), nil, function(list)
		for _, pr in ipairs(list or {}) do
			if pr.state == "open" and pr.head.sha == head then
				return cb((M.get(root, pr.number)))
			end
		end
	end)
end

-- refs/pull/N/head is on the base repo, so PRs from forks work.
function M.fetch(root, number)
	return vim.system(git.cmd(root, {
		"fetch",
		M.remote,
		("+refs/pull/%s/head:refs/remotes/%s/pr/%s"):format(number, M.remote, number),
	}, true), { text = true })
end

function M.me(root)
	local user = M.api(root, "GET", "user")
	return user and user.login
end

------------------------------------------------------------------------------- threads

local EMOJI = { -- GitHub's reactions by the names the plugin uses (GitLab's)
	thumbsup = "+1",
	thumbsdown = "-1",
	heart = "heart",
	tada = "hooray",
	eyes = "eyes",
	rocket = "rocket",
	laughing = "laugh",
	confused = "confused",
}
local FROM_GQL = {
	THUMBS_UP = "thumbsup",
	THUMBS_DOWN = "thumbsdown",
	HEART = "heart",
	HOORAY = "tada",
	EYES = "eyes",
	ROCKET = "rocket",
	LAUGH = "laughing",
	CONFUSED = "confused",
}

local REACTIONS = "reactionGroups { content reactors(first: 20) { nodes { ... on User { login } } } }"
local COMMENT = "id databaseId body createdAt author { login } " .. REACTIONS
local LOAD = [[
query($owner: String!, $name: String!, $n: Int!) {
  viewer { login }
  repository(owner: $owner, name: $name) { pullRequest(number: $n) {
    ]] .. REACTIONS .. [[
    reviewThreads(first: 100) { nodes {
      id isResolved viewerCanResolve viewerCanUnresolve isOutdated path diffSide startDiffSide line startLine originalLine originalStartLine subjectType
      comments(first: 50) { nodes { ]] .. COMMENT .. [[ state originalCommit { oid } } }
    } }
    comments(first: 100) { nodes { ]] .. COMMENT .. [[ } }
    reviews(first: 100) { nodes { id databaseId body state createdAt author { login } } }
  } }
}]]

local function reaction_list(groups)
	local l = {}
	for _, g in ipairs(groups or {}) do
		for _, u in ipairs(g.reactors and g.reactors.nodes or {}) do
			table.insert(l, { name = FROM_GQL[g.content] or g.content:lower(), user = u.login })
		end
	end
	return l
end

local function note(c, extra)
	return vim.tbl_extend("force", {
		id = c.databaseId,
		node_id = c.id, -- what a draft's id becomes once published
		body = c.body,
		created_at = c.createdAt,
		author = { username = c.author and c.author.login or "ghost" },
	}, extra or {})
end

-- A GitLab position for a review thread. Outdated threads have no line now: they keep the
-- original one and get a head that is not the PR's, which is what marks them outdated.
local function position(t, mr)
	if t.subjectType == "FILE" then
		return { new_path = t.path, head_sha = mr.diff_refs.head_sha }
	end
	local line, start = t.line or t.originalLine, t.startLine or t.originalStartLine
	local key = t.diffSide == "LEFT" and "old_line" or "new_line"
	local p = { new_path = t.path, [key] = line, head_sha = t.isOutdated and "outdated" or mr.diff_refs.head_sha }
	if start and start ~= line then
		p.line_range = { start = { [key] = start } }
	end
	return p
end

-- The LOAD reply as load_remote in init.lua reads it.
local function shape(v, err, mr)
	local pr = v and v.data and v.data.repository and v.data.repository.pullRequest
	if not pr then
		return { discussions_err = err or "no PR in the GraphQL reply" }
	end
	do
		local got = { me = { username = v.data.viewer.login }, discussions = {}, drafts = {} }
		local reactions = { mr = reaction_list(pr.reactionGroups), notes = {} }
		for _, t in ipairs(pr.reviewThreads.nodes) do
			local pos = position(t, mr)
			local notes = {}
			for _, c in ipairs(t.comments.nodes) do
				reactions.notes[c.databaseId] = reaction_list(c.reactionGroups)
				if c.state == "PENDING" then -- yours, not submitted yet
					table.insert(got.drafts, { id = c.id, note = c.body, position = pos })
				else
					table.insert(notes, note(c, { resolvable = t.viewerCanResolve or t.viewerCanUnresolve, resolved = t.isResolved }))
				end
			end
			if notes[1] then
				local oc = t.comments.nodes[1].originalCommit
				notes[1].position = pos
				notes[1].original_position = oc and { head_sha = oc.oid, [pos.old_line and "old_line" or "new_line"] = t.originalLine } or nil
				table.insert(got.discussions, { id = t.id, notes = notes })
			end
		end
		-- The conversation tab has no threads: each comment is its own, answered with a new one.
		for _, c in ipairs(pr.comments.nodes) do
			local id = "i" .. c.databaseId
			reactions.notes[id] = reaction_list(c.reactionGroups)
			table.insert(got.discussions, { id = "issue:" .. c.databaseId, notes = { note(c, { id = id }) } })
		end
		for _, r in ipairs(pr.reviews.nodes) do
			if vim.trim(r.body or "") ~= "" then
				if r.state == "PENDING" then
					table.insert(got.drafts, { id = "review:" .. r.id, note = r.body })
				else
					table.insert(got.discussions, { id = "review:" .. r.id, notes = { note(r, { id = "r" .. r.databaseId }) } })
				end
			end
		end
		got.reactions = reactions
		return got
	end
end

local function load_vars(mr)
	local owner, name = owner_name(mr)
	return { query = LOAD, variables = { owner = owner, name = name, n = mr.iid } }
end

-- Threads, drafts, reactions and you, in one GraphQL call; cb(got).
function M.load_remote(root, mr, _, cb)
	M.api_async(root, "POST", "graphql", load_vars(mr), function(v, err)
		cb(shape(v, err, mr))
	end)
end

-- Notes for the body of your pending review: GitHub will not edit a pending review's body, so
-- they go in when it is submitted. Kept on disk, by review id, so a restart does not lose them:
-- { [review id] = { { id = draft id, text } } }.
local function held_path()
	return vim.fn.stdpath("data") .. "/review/github-held.json"
end

local function held_read()
	local f = io.open(held_path())
	if not f then
		return {}
	end
	local ok, v = pcall(vim.json.decode, f:read("*a"))
	f:close()
	return ok and type(v) == "table" and v or {}
end

local function held_write(h)
	vim.fn.mkdir(vim.fs.dirname(held_path()), "p")
	local f = assert(io.open(held_path(), "w"))
	f:write(vim.json.encode(next(h) and h or vim.empty_dict()))
	f:close()
end

function M.drafts(root, mr)
	local out = shape(M.api(root, "POST", "graphql", load_vars(mr)), nil, mr).drafts or {}
	for _, list in pairs(held_read()) do
		for _, e in ipairs(list) do
			table.insert(out, { id = e.id, note = e.text })
		end
	end
	return out
end

-- Your pending review's id (node id), made when there is none. Read-only callers pass create=false.
local function pending_review(root, mr, create)
	local owner, name = owner_name(mr)
	local d, err = gql(root, "query($owner: String!, $name: String!, $n: Int!) { repository(owner: $owner, name: $name) { pullRequest(number: $n) { reviews(states: PENDING, first: 1) { nodes { id body } } } } }", { owner = owner, name = name, n = mr.iid })
	if not d then
		return nil, err
	end
	local r = d.repository.pullRequest.reviews.nodes[1]
	if r or not create then
		return r
	end
	d, err = gql(root, "mutation($pr: ID!) { addPullRequestReview(input: { pullRequestId: $pr }) { pullRequestReview { id body } } }", { pr = mr.node_id })
	return d and d.addPullRequestReview.pullRequestReview, err
end

-- A note held for the review body is a draft of its own, "body:<review id>:<comment id>".
function M.edit_draft(root, _, draft_id, body)
	local review = draft_id:match("^body:([^:]+):")
	if review then
		local h = held_read()
		for _, e in ipairs(h[review] or {}) do
			if e.id == draft_id then
				e.text = body
			end
		end
		held_write(h)
		return {}
	end
	return gql(root, "mutation($id: ID!, $b: String!) { updatePullRequestReviewComment(input: { pullRequestReviewCommentId: $id, body: $b }) { clientMutationId } }", { id = draft_id, b = body })
end

function M.delete_draft(root, mr, draft_id)
	local review = draft_id:match("^body:([^:]+):")
	if review then
		local h = held_read()
		h[review] = vim.tbl_filter(function(e)
			return e.id ~= draft_id
		end, h[review] or {})
		held_write(h)
		return {}
	end
	return gql(root, "mutation($id: ID!) { deletePullRequestReviewComment(input: { id: $id }) { clientMutationId } }", { id = draft_id })
end

-- note_id: a review comment's number, "i<n>" for a conversation comment, "r<n>" for a review.
function M.edit_note(root, mr, note_id, body)
	local kind, n = tostring(note_id):match("^(%a?)(%d+)$")
	local path = ({ i = "issues/comments/", r = ("pulls/%d/reviews/"):format(mr.iid) })[kind] or "pulls/comments/"
	return M.api(root, kind == "r" and "PUT" or "PATCH", ("repos/%s/%s%s"):format(mr.repo, path, n), { body = body })
end

-- Emoji reactions, on a note or (note_id nil) on the PR itself. Toggles yours.
function M.toggle_award(root, mr, note_id, name, me)
	local content = EMOJI[name]
	if not content then
		return nil, "GitHub has no " .. name .. " reaction"
	end
	local kind, n = tostring(note_id or ""):match("^(%a?)(%d+)$")
	if kind == "r" then
		return nil, "GitHub takes no reactions on a review"
	end
	local base = ("repos/%s/%s/reactions"):format(mr.repo, (not n and ("issues/" .. mr.iid)) or (kind == "i" and ("issues/comments/" .. n)) or ("pulls/comments/" .. n))
	local list, err = M.api(root, "GET", base .. "?per_page=100")
	if not list then
		return nil, err
	end
	for _, r in ipairs(list) do
		if r.content == content and r.user and r.user.login == me then
			return M.api(root, "DELETE", base .. "/" .. r.id)
		end
	end
	return M.api(root, "POST", base, { content = content })
end

-- Replies and resolving act on the PR straight away; only new comments go through drafts.
function M.reply(root, mr, discussion_id, body)
	local issue = discussion_id:match("^issue:") or discussion_id:match("^review:")
	if issue then -- no threads there: a new conversation comment
		return M.api(root, "POST", ("repos/%s/issues/%d/comments"):format(mr.repo, mr.iid), { body = body })
	end
	return gql(root, "mutation($t: ID!, $b: String!) { addPullRequestReviewThreadReply(input: { pullRequestReviewThreadId: $t, body: $b }) { comment { id } } }", { t = discussion_id, b = body })
end

function M.resolve(root, _, discussion_id, resolved)
	local m = resolved and "resolveReviewThread" or "unresolveReviewThread"
	return gql(root, ("mutation($t: ID!) { %s(input: { threadId: $t }) { clientMutationId } }"):format(m), { t = discussion_id })
end

-- Each push of the PR: its commits, and the heads that force pushes replaced.
function M.versions(root, mr)
	local owner, name = owner_name(mr)
	local d, err = gql(root, [[query($owner: String!, $name: String!, $n: Int!) { repository(owner: $owner, name: $name) { pullRequest(number: $n) {
  timelineItems(last: 100, itemTypes: [PULL_REQUEST_COMMIT, HEAD_REF_FORCE_PUSHED_EVENT]) { nodes {
    __typename
    ... on PullRequestCommit { commit { oid committedDate } }
    ... on HeadRefForcePushedEvent { createdAt beforeCommit { oid } }
  } } } } }]], { owner = owner, name = name, n = mr.iid })
	if not d then
		return nil, err
	end
	local out = {}
	for _, it in ipairs(d.repository.pullRequest.timelineItems.nodes) do
		local sha, at = nil, nil
		if it.commit then
			sha, at = it.commit.oid, it.commit.committedDate
		elseif it.beforeCommit then
			sha, at = it.beforeCommit.oid, it.createdAt
		end
		if sha then
			table.insert(out, 1, { head_commit_sha = sha, created_at = at }) -- newest first, as GitLab's
		end
	end
	return out
end

------------------------------------------------------------------------------- post, publish

-- Where a line of one side is in the PR diff: GitHub takes only lines inside its hunks
-- (context included), on RIGHT for new and unchanged lines, LEFT for removed ones.
local function thread_input(root, mr, files, c)
	local file = files[c.path] or { path = c.path }
	local input = { path = c.path }
	if not c.start_line then
		input.subjectType = "FILE"
		return input
	end
	local p = gitlab.position(root, mr, file, c)
	local first = c.start_line
	if p.new_line then
		input.side, input.line = "RIGHT", p.new_line
		if p.line_range then
			first = p.line_range.start.new_line ~= vim.NIL and p.line_range.start.new_line or first
		end
	else
		input.side, input.line = "LEFT", p.old_line
	end
	if (c.end_line or c.start_line) ~= c.start_line then
		input.startLine, input.startSide = first, input.side
	end
	return input
end

-- Post each comment into your pending review. A line GitHub refuses (outside the PR diff),
-- a comment from one commit's view, or a review note goes into the review's body, quoting
-- where it was. Same arguments and result as gitlab.post.
function M.post(root, mr, comments, files, on_posted)
	local failures = {}
	local review, rerr = pending_review(root, mr, true)
	if not review then
		return { "pending review: " .. tostring(rerr) }
	end
	for _, c in ipairs(comments) do
		local d
		if c.reply_to and not c.reply_to:match("^issue:") and not c.reply_to:match("^review:") then
			d = gql(root, "mutation($r: ID!, $t: ID!, $b: String!) { addPullRequestReviewThreadReply(input: { pullRequestReviewId: $r, pullRequestReviewThreadId: $t, body: $b }) { comment { id } } }", { r = review.id, t = c.reply_to, b = c.content })
			d = d and d.addPullRequestReviewThreadReply.comment.id
		elseif c.path and not c.refs then
			local input = thread_input(root, mr, files, c)
			input.pullRequestReviewId, input.body = review.id, c.content
			d = gql(root, "mutation($i: AddPullRequestReviewThreadInput!) { addPullRequestReviewThread(input: $i) { thread { comments(first: 1) { nodes { id } } } } }", { i = input })
			local thread = d and d.addPullRequestReviewThread.thread
			d = thread and thread.comments.nodes[1].id
		end
		if not d then
			local where = c.path
					and ("`%s%s%s`%s"):format(
						c.path,
						c.start_line and (":" .. (c.start_line == (c.end_line or c.start_line) and c.start_line or (c.start_line .. "-" .. c.end_line))) or "",
						c.side == "old" and " (old)" or "",
						c.refs and (" at " .. c.refs.head_sha:sub(1, 12)) or ""
					)
				or nil
			d = ("body:%s:%s"):format(review.id, c.id)
			local h = held_read()
			h[review.id] = h[review.id] or {}
			table.insert(h[review.id], { id = d, text = where and (where .. "\n\n" .. c.content) or c.content })
			held_write(h)
		end
		if d then
			on_posted(c, d)
		end
	end
	return failures
end

function M.publish_all(root, mr)
	local review, err = pending_review(root, mr, false)
	if not review then
		return err == nil and {} or nil, err -- no pending review: nothing to submit
	end
	local h = held_read()
	local body = table.concat(vim.tbl_map(function(e)
		return e.text
	end, h[review.id] or {}), "\n\n")
	local ok, serr = gql(root, "mutation($id: ID!, $b: String) { submitPullRequestReview(input: { pullRequestReviewId: $id, event: COMMENT, body: $b }) { clientMutationId } }", { id = review.id, b = body ~= "" and body or nil })
	if ok then
		h[review.id] = nil
		held_write(h)
	end
	return ok, serr
end

return M
