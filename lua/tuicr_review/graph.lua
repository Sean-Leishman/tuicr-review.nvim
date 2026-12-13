-- Review by call graph: the functions a diff changes, the calls between them (LSP call
-- hierarchy) and an order to read them in, callees first, so a function comes after what it
-- calls. Function finding follows review-mode.nvim's blast_radius.lua (MIT).
local git = require("tuicr_review.git")

local M = {}
local diff_text = vim.text and vim.text.diff or vim.diff

local FUNCTION_TYPES = {
	function_declaration = true, -- lua, js/ts, go
	function_definition = true, -- lua (anonymous), python, c/c++
	local_function = true, -- older lua parsers
	method_definition = true, -- js/ts
	method_declaration = true, -- go, java
	function_item = true, -- rust
	arrow_function = true, -- js/ts
	function_expression = true, -- js/ts
	constructor_declaration = true, -- java
	method = true, -- ruby
}

-- The node to ask LSP about: the `name` field; for C the identifier at the end of the
-- declarator chain; for an anonymous function what it is assigned to (`M.f = function`), but
-- not a call it is passed to nor a statement that returns it (then the enclosing function
-- names it). Then the last part of a dotted name (`M.parse` → `parse`).
local STOP = { return_statement = true, expression_statement = true, export_statement = true, block = true, statement_block = true, chunk = true, program = true }

local function name_node(node)
	local name = node:field("name")[1]
	local d = node
	while not name and d do
		d = d:field("declarator")[1]
		if d and d:type():match("identifier$") then
			name = d
		end
	end
	local current = node
	for _ = 1, 3 do
		if name then
			break
		end
		current = current:parent()
		local t = current and current:type()
		if not t or STOP[t] or t:find("call") or t:find("argument") then
			return nil
		end
		local first = current:named_child(0)
		if first and vim.treesitter.node_contains(first, { node:range() }) then
			first = nil
		end
		name = current:field("name")[1] or (first and (first:field("name")[1] or first))
		if name and name:type():find("function") then
			name = nil
		end
	end
	while name and name:named_child_count() > 0 do
		name = name:named_child(name:named_child_count() - 1)
	end
	return name
end

-- New-side rows (0-based) a hunk touches; a pure deletion touches the row it sits after.
local function changed_rows(old, new)
	local rows = {}
	local hs = diff_text(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n", { result_type = "indices" })
	for _, h in ipairs(hs) do
		local from, n = h[3], h[4]
		if n == 0 then
			rows[math.max(from, 1) - 1] = true
		end
		for l = from, from + n - 1 do
			rows[l - 1] = true
		end
	end
	return rows
end

local function load(path)
	local buf = vim.fn.bufadd(path)
	vim.fn.bufload(buf)
	if vim.bo[buf].filetype == "" then
		vim.bo[buf].filetype = vim.filetype.match({ buf = buf }) or "" -- FileType starts LSP
	end
	return buf
end

-- Nodes for one file: each innermost named function a changed row falls in, plus one
-- "top level" node for changes outside every function.
local function file_nodes(root, base, f, fi)
	local buf = load(root .. "/" .. f.path)
	local new = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local rows = changed_rows(git.show(root, base, f.old_path), new)
	local ok, parser = pcall(vim.treesitter.get_parser, buf, nil, { error = false })
	local tree = ok and parser and parser:parse()[1]
	local found, top = {}, nil
	for row in pairs(rows) do
		local name, fn
		if tree then
			local col = (new[row + 1] or ""):find("%S") or 1
			local n = tree:root():named_descendant_for_range(row, col - 1, row, col - 1)
			while n and not name do
				if FUNCTION_TYPES[n:type()] then
					fn, name = n, name_node(n)
				end
				n = n:parent()
			end
		end
		if name then
			local r, c = name:range()
			local key = f.path .. ":" .. r
			local first, _, last = fn:range()
			found[key] = found[key] or { key = key, path = f.path, row = r, col = c, first = first, last = last, buf = buf, file = fi, fn = fn, name = vim.treesitter.get_node_text(name, buf) }
		else
			top = math.min(top or row, row)
		end
	end
	local list = vim.tbl_values(found)
	if top then
		table.insert(list, { key = f.path .. ":top", path = f.path, row = top, buf = buf, file = fi, name = "(top level)" })
	end
	table.sort(list, function(a, b)
		return a.row < b.row
	end)
	return list
end

local function realpath(p)
	return vim.uv.fs_realpath(p) or p
end

local function params(buf, row, col, client)
	local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
	return {
		textDocument = { uri = vim.uri_from_bufnr(buf) },
		position = { line = row, character = vim.str_utfindex(line, client.offset_encoding, col, false) },
	}
end

local function key_at(root, uri, row)
	local path = vim.fs.relpath(root, realpath(vim.uri_to_fname(uri)))
	return path and (path .. ":" .. row)
end

-- Through the server's call hierarchy; nil when no server has one.
local function by_hierarchy(node, root)
	for _, client in ipairs(vim.lsp.get_clients({ bufnr = node.buf, method = "textDocument/prepareCallHierarchy" })) do
		local prep = client:request_sync("textDocument/prepareCallHierarchy", params(node.buf, node.row, node.col, client), 3000, node.buf)
		local item = prep and prep.result and prep.result[1]
		if item then
			local out = client:request_sync("callHierarchy/outgoingCalls", { item = item }, 3000, node.buf)
			local keys = {}
			for _, call in ipairs(out and out.result or {}) do
				table.insert(keys, key_at(root, call.to.uri, call.to.selectionRange.start.line))
			end
			return keys
		end
	end
end

local CALL_TYPES = { function_call = true, call_expression = true, call = true, method_invocation = true }

-- The calls in the function's body whose last name part is one of `names` (`graph.build(...)`
-- → `build`): the name node of each.
local function call_sites(node, names)
	local sites = {}
	local function visit(n)
		if CALL_TYPES[n:type()] then
			local callee = n:field("name")[1] or n:field("function")[1]
			while callee and callee:named_child_count() > 0 do
				callee = callee:named_child(callee:named_child_count() - 1)
			end
			if callee and names[vim.treesitter.get_node_text(callee, node.buf)] then
				table.insert(sites, callee)
			end
		end
		for child in n:iter_children() do
			if child:named() then
				visit(child)
			end
		end
	end
	visit(node.fn)
	return sites
end

-- For servers without call hierarchy (lua-language-server): treesitter finds the call sites,
-- as code-atlas does, and go-to-definition says which function each reaches, where code-atlas
-- matches by name and goes wrong when files share one (`M.build`, `notify`). With no server,
-- a call counts only when the function of that name is in the same file. Returns the keys and
-- whether that was a guess.
local function by_definition(node, root, names)
	local client = vim.lsp.get_clients({ bufnr = node.buf, method = "textDocument/definition" })[1]
	local keys = {}
	for _, site in ipairs(call_sites(node, names)) do
		if client then
			local r, c = site:range()
			local res = client:request_sync("textDocument/definition", params(node.buf, r, c, client), 3000, node.buf)
			local locs = res and res.result or {}
			if locs.uri or locs.targetUri then
				locs = { locs }
			end
			for _, l in ipairs(locs) do
				local range = l.targetSelectionRange or l.range
				table.insert(keys, key_at(root, l.targetUri or l.uri, range.start.line))
			end
		else
			for _, key in ipairs(names[vim.treesitter.get_node_text(site, node.buf)]) do
				if key:sub(1, #node.path + 1) == node.path .. ":" then
					table.insert(keys, key)
				end
			end
		end
	end
	return keys, client == nil
end

-- Edges from `node` to the other changed functions it calls, and whether they are a guess.
local function callees(node, root, keys, names)
	if not node.fn then
		return {}
	end
	local found, guessed = by_hierarchy(node, root), false
	if not found then
		found, guessed = by_definition(node, root, names)
	end
	local edges = {}
	for _, key in ipairs(found) do
		if keys[key] and key ~= node.key then
			edges[key] = true
		end
	end
	return vim.tbl_keys(edges), guessed
end

-- Callees first: take nodes whose callees are all placed; on a cycle, the one with fewest
-- unplaced callees. Ties keep file and line order.
local function order(nodes, edges)
	local placed, out = {}, {}
	while #out < #nodes do
		local best, best_left
		for _, n in ipairs(nodes) do
			if not placed[n.key] then
				local left = 0
				for _, to in ipairs(edges[n.key] or {}) do
					left = left + (placed[to] and 0 or 1)
				end
				if not best or left < best_left then
					best, best_left = n, left
				end
			end
		end
		placed[best.key] = true
		table.insert(out, best)
	end
	return out
end

-- view: { root, base, files }. Returns the ordered nodes, edges (key → callee keys), and how
-- many functions had no LSP server, so their calls were matched by name.
function M.build(view)
	local nodes = {}
	for fi, f in ipairs(view.files) do
		if f.status ~= "deleted" then
			vim.list_extend(nodes, file_nodes(view.root, view.base, f, fi))
		end
	end
	local bufs = {}
	for _, n in ipairs(nodes) do
		if n.col then
			bufs[n.buf] = true
		end
	end
	-- Servers attach on FileType, asynchronously: give them a moment. Files with no function
	-- found (docs, config) are not waited for.
	vim.wait(3000, function()
		for buf in pairs(bufs) do
			if #vim.lsp.get_clients({ bufnr = buf, method = "textDocument/definition" }) == 0 then
				return false
			end
		end
		return true
	end, 50)
	local keys, names, edges, guessed = {}, {}, {}, 0
	for _, n in ipairs(nodes) do
		keys[n.key] = true
		if n.fn then
			names[n.name] = names[n.name] or {}
			table.insert(names[n.name], n.key)
		end
	end
	local root = realpath(view.root)
	for _, n in ipairs(nodes) do
		local e, guess = callees(n, root, keys, names)
		edges[n.key] = e
		guessed = guessed + (guess and 1 or 0)
	end
	table.sort(nodes, function(a, b)
		return a.file ~= b.file and a.file < b.file or (a.file == b.file and a.row < b.row)
	end)
	return order(nodes, edges), edges, guessed
end

-- Mermaid for the graph, numbered in review order. An edge reads "calls".
function M.mermaid(nodes, edges)
	local id, lines = {}, { "graph TD" }
	for i, n in ipairs(nodes) do
		id[n.key] = "n" .. i
		local label = ("%d %s %s:%d"):format(i, n.name, n.path, n.row + 1):gsub('"', "'")
		table.insert(lines, ('    n%d["%s"]'):format(i, label))
	end
	for _, n in ipairs(nodes) do
		for _, to in ipairs(edges[n.key] or {}) do
			table.insert(lines, ("    %s --> %s"):format(id[n.key], id[to]))
		end
	end
	return lines
end

return M
