-- Every file of a review in one buffer: a header per file, then its code, with the removed
-- lines as lines of their own. No real file can hold that, so each row is mapped to the
-- file, side and line it shows, and LSP keys go to the file itself (see press_in_file).
local markdown = require("tuicr_review.markdown")

local M = {}
local diff_text = vim.text and vim.text.diff or vim.diff
local syntax_ns = vim.api.nvim_create_namespace("tuicr_review_syntax")

-- Hunks between two lists of lines, as vim.diff indices { start_old, count_old, start_new, count_new }.
function M.hunks(old, new)
	local function text(lines)
		return #lines > 0 and table.concat(lines, "\n") .. "\n" or ""
	end
	local algorithm = vim.o.diffopt:match("algorithm:(%a+)") or "myers"
	return diff_text(text(old), text(new), { result_type = "indices", algorithm = algorithm })
end

local function binary(lines)
	local text = table.concat(lines)
	return text:find("\0", 1, true) ~= nil or text:find("\n", 1, true) ~= nil -- readfile() reads a NUL as a newline
end

-- code(f): a file's old and new lines. Returns
--   files, lines = the buffer's text
--   rows = { [row] = { file = i, side = "old" | "new", line = n, changed } }; a header has no line
--   at = { [path] = { head, last = its rows, old / new = { [line] = row }, text = { old, new },
--     hunks = { { from, to = rows, h = indices } }, binary } }
function M.build(files, code)
	local lines, rows, at = {}, {}, {}
	for i, f in ipairs(files) do
		local old, new = code(f)
		local a = { old = {}, new = {}, hunks = {}, text = { old = old, new = new }, old_path = f.old_path, binary = binary(old) or binary(new) }
		if a.binary then
			old, new = {}, {}
		end
		local function add(text, row)
			table.insert(lines, text)
			table.insert(rows, row)
			if row.line then
				a[row.side][row.line] = #lines
			end
		end
		add(f.path, { file = i })
		a.head = #lines
		local o, n = 1, 1
		local function unchanged(to) -- up to and including new line `to`
			while n <= to do
				a.old[o] = #lines + 1
				add(new[n], { file = i, side = "new", line = n })
				o, n = o + 1, n + 1
			end
		end
		for _, h in ipairs(M.hunks(old, new)) do
			unchanged(h[4] > 0 and h[3] - 1 or h[3])
			local from = #lines + 1
			for _ = 1, h[2] do
				add(old[o], { file = i, side = "old", line = o, changed = true })
				o = o + 1
			end
			for _ = 1, h[4] do
				add(new[n], { file = i, side = "new", line = n, changed = true })
				n = n + 1
			end
			table.insert(a.hunks, { from = from, to = #lines, h = h })
		end
		unchanged(#new)
		a.last = #lines
		at[f.path] = a
	end
	return { files = files, lines = lines, rows = rows, at = at }
end

-- Colour one side of a file's rows (0-based source lines first .. last - 1) with treesitter.
local function colour(buf, rows, src, lang, query, root, first, last)
	for id, node in query:iter_captures(root, src, first, last) do
		local name = query.captures[id]
		if name ~= "spell" and name ~= "nospell" and not name:find("^_") then
			local sr, sc, er, ec = node:range()
			for r = math.max(sr, first), math.min(er, last - 1) do
				vim.api.nvim_buf_set_extmark(buf, syntax_ns, rows[r + 1] - 1, r == sr and sc or 0, {
					end_row = r < er and rows[r + 1] or nil,
					end_col = r < er and 0 or ec,
					hl_group = "@" .. name .. "." .. lang,
					priority = 100,
					strict = false,
				})
			end
		end
	end
end

local function colour_file(buf, path, a)
	local lang = markdown.language("", vim.filetype.match({ filename = path }) or "")
	local query = lang and vim.treesitter.query.get(lang, "highlights")
	if not query or a.binary then
		return
	end
	local function side(lines, rows, spans)
		local src = table.concat(lines, "\n")
		local root = vim.treesitter.get_string_parser(src, lang):parse()[1]:root()
		for _, s in ipairs(spans) do
			colour(buf, rows, src, lang, query, root, s[1], s[2])
		end
	end
	side(a.text.new, a.new, { { 0, #a.text.new } })
	local removed = {}
	for _, hunk in ipairs(a.hunks) do
		if hunk.h[2] > 0 then
			table.insert(removed, { hunk.h[1] - 1, hunk.h[1] - 1 + hunk.h[2] })
		end
	end
	side(a.text.old, a.old, removed)
end

-- Files are coloured as they first come into view: parsing all of a large review up front is
-- slow. current(): what M.build returned for the review on screen, with its buf.
function M.syntax(current)
	vim.api.nvim_set_decoration_provider(syntax_ns, {
		on_win = function(_, _, buf, top, bottom)
			local all = current()
			if not all or all.buf ~= buf then
				return false
			end
			for _, f in ipairs(all.files) do
				local a = all.at[f.path]
				if not a.coloured and a.head <= bottom + 1 and a.last > top then
					a.coloured = true
					colour_file(buf, f.path, a)
				end
			end
			return false
		end,
	})
end

return M
