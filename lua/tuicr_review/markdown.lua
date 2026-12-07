-- Comment bodies as virtual lines: enough markdown for review comments. Fenced code blocks
-- are syntax-highlighted with treesitter and never wrapped; `code`, **bold**, *italic* and
-- links are styled; images (which a terminal cannot draw here) become "🖼 alt" and, with
-- links, are listed for opening in the browser.
local M = {}

-- Inline patterns, tried at each position; the earliest match wins.
local INLINE = {
	{ "image", "!%[([^%]]*)%]%(([^%)%s]+)[^%)]*%)" },
	{ "link", "%[([^%]]+)%]%(([^%)%s]+)[^%)]*%)" },
	{ "code", "`([^`]+)`" },
	{ "bold", "%*%*(.-)%*%*" },
	{ "italic", "%*([^%*%s][^%*]-)%*" },
	{ "url", "(https?://[%w%-%._~:/%?#%[%]@!%$&'%*%+,;=%%]+)" },
}

local STYLE_HL = {
	code = "ReviewInlineCode",
	bold = "ReviewBold",
	italic = "ReviewItalic",
	link = "ReviewLink",
	url = "ReviewLink",
	image = "ReviewLink",
}

local function absolute(url, base)
	if url:sub(1, 1) == "/" and base then
		return base .. url -- GitLab uploads are relative to the project
	end
	return url
end

-- Segments { text, style? } of one line, plus the links found in it.
local function inline(line, base, links)
	local segs, pos = {}, 1
	while pos <= #line do
		local best
		for _, p in ipairs(INLINE) do
			local s, e, a, b = line:find(p[2], pos)
			if s and (not best or s < best.s) then
				best = { s = s, e = e, a = a, b = b, kind = p[1] }
			end
		end
		if not best then
			table.insert(segs, { line:sub(pos) })
			break
		end
		if best.s > pos then
			table.insert(segs, { line:sub(pos, best.s - 1) })
		end
		local k = best.kind
		if k == "image" then
			local url = absolute(best.b, base)
			table.insert(links, { label = "image: " .. (best.a ~= "" and best.a or url), url = url })
			table.insert(segs, { "🖼 " .. (best.a ~= "" and best.a or "image"), k })
		elseif k == "link" then
			table.insert(links, { label = best.a, url = absolute(best.b, base) })
			table.insert(segs, { best.a, k })
		elseif k == "url" then
			table.insert(links, { label = best.a, url = best.a })
			table.insert(segs, { best.a, k })
		else
			table.insert(segs, { best.a, k })
		end
		pos = best.e + 1
	end
	return segs
end

-- Word-wrap styled segments to `width`; each line a list of chunks.
local function wrap(segs, width, hl, lead)
	local words = {}
	for _, seg in ipairs(segs) do
		local text, style = seg[1], seg[2]
		local first = true
		for space, word in text:gmatch("(%s*)(%S+)") do
			table.insert(words, { word, style, gap = space ~= "" or not first })
			first = false
		end
		if text:match("%s$") and words[#words] then
			words[#words].trailing = true
		end
	end
	local lines, line, used = {}, {}, 0
	local function push(text, group)
		local last = line[#line]
		if last and last.group == group then
			last.text = last.text .. text
		else
			table.insert(line, { text = text, group = group })
		end
	end
	for i, w in ipairs(words) do
		local group = w[2] and { hl, STYLE_HL[w[2]] } or hl
		local gap = i > 1 and (w.gap or words[i - 1].trailing) and used > 0
		local need = vim.fn.strdisplaywidth(w[1]) + (gap and 1 or 0)
		if used > 0 and used + need > width then
			table.insert(lines, line)
			line, used, gap = {}, 0, false
			need = vim.fn.strdisplaywidth(w[1])
		end
		if gap then
			push(" ", hl)
		end
		push(w[1], group)
		used = used + need
	end
	table.insert(lines, line)
	local out = {}
	for n, l in ipairs(lines) do
		local chunks = {}
		if lead then -- a bullet's text hangs under its first word
			chunks[1] = { n == 1 and lead or (" "):rep(vim.fn.strdisplaywidth(lead)), hl }
		end
		for _, c in ipairs(l) do
			table.insert(chunks, { c.text, c.group })
		end
		table.insert(out, chunks)
	end
	return out
end

-- Treesitter-highlighted chunks for lines of code in `lang` (nil: no syntax), each character
-- on the background bg(line, col) gives (a group, or nil for none). Without a treesitter
-- query, fallback(line) may give the groups per column instead (vim's regex syntax).
function M.highlight(lines, lang, bg, fallback)
	local groups = {}
	for i, l in ipairs(lines) do
		groups[i] = {}
		for c = 1, #l do
			groups[i][c] = false
		end
	end
	local code = table.concat(lines, "\n")
	local ok, parser = pcall(vim.treesitter.get_string_parser, code, lang or "")
	local query = lang and ok and vim.treesitter.query.get(lang, "highlights")
	if not query and fallback then
		for i in ipairs(lines) do
			for c, g in pairs(fallback(i) or {}) do
				groups[i][c] = g
			end
		end
	end
	if query then
		local tree = parser:parse()[1]
		for id, node in query:iter_captures(tree:root(), code, 0, -1) do
			local name = query.captures[id]
			if name ~= "spell" and name ~= "nospell" and not name:find("^_") then
				local sr, sc, er, ec = node:range()
				for r = sr, er do
					local row = groups[r + 1]
					if row then
						for c = (r == sr and sc or 0) + 1, (r == er and ec or #lines[r + 1]) do
							row[c] = "@" .. name .. "." .. lang
						end
					end
				end
			end
		end
	end
	local out = {}
	for i, l in ipairs(lines) do
		local chunks, from = {}, 1
		local function key(c)
			return tostring(groups[i][c]) .. "|" .. tostring(bg(i, c))
		end
		for c = 2, #l + 1 do
			if c > #l or key(c) ~= key(from) then
				local g, b = groups[i][from], bg(i, from)
				local hl = b and (g and { b, g } or b) or (g or "Normal")
				table.insert(chunks, { l:sub(from, c - 1), hl })
				from = c
			end
		end
		table.insert(out, chunks)
	end
	return out
end

-- A code block in a comment: on its own background, a space of padding either side.
local function code_lines(lines, lang)
	local out = M.highlight(lines, lang, function()
		return "ReviewCode"
	end)
	for _, chunks in ipairs(out) do
		table.insert(chunks, 1, { " ", "ReviewCode" })
		table.insert(chunks, { " ", "ReviewCode" })
	end
	return out
end

-- The treesitter language for a fence tag or filetype, when its parser is installed.
function M.language(tag, ft)
	tag = (tag or ""):match("^[%w_+%-]*")
	if tag == "" or tag == "suggestion" then
		tag = ft or ""
	end
	local lang = vim.treesitter.language.get_lang(tag) or tag
	return (lang ~= "" and pcall(vim.treesitter.language.add, lang)) and lang or nil
end

-- Lines of chunks for a comment body. opts: { ft = language for untagged blocks and
-- suggestions, base = project URL for relative links }. Returns lines, links.
function M.render(text, width, hl, opts)
	opts = opts or {}
	local out, links = {}, {}
	local src = vim.split(text or "", "\n", { plain = true })
	local i = 1
	while i <= #src do
		local line = src[i]
		local fence, tag = line:match("^(%s*```+)%s*(.*)$")
		if fence then
			local block = {}
			i = i + 1
			while i <= #src and not src[i]:match("^%s*```") do
				table.insert(block, src[i])
				i = i + 1
			end
			local lang = M.language(tag, opts.ft)
			if tag:match("^suggestion") then
				table.insert(out, { { "suggested change:", { hl, "ReviewItalic" } } })
			end
			vim.list_extend(out, code_lines(block, lang))
		elseif line:match("^%s*$") then
			table.insert(out, { { "", hl } })
		else
			local heading = line:match("^#+%s+(.*)$")
			local bullet, rest = line:match("^(%s*)[%-%*%+]%s+(.*)$")
			local quote = line:match("^>%s?(.*)$")
			if heading then
				vim.list_extend(out, wrap({ { heading, "bold" } }, width, hl))
			elseif bullet then
				vim.list_extend(out, wrap(inline(rest, opts.base, links), width - 2 - #bullet, hl, bullet .. "• "))
			elseif quote then
				vim.list_extend(out, wrap(inline(quote, opts.base, links), width - 2, "ReviewMeta", "▏ "))
			else
				vim.list_extend(out, wrap(inline(line, opts.base, links), width, hl))
			end
		end
		i = i + 1
	end
	return out, links
end

-- Just the links and images of a body.
function M.links(text, base)
	local links = {}
	for _, line in ipairs(vim.split(text or "", "\n", { plain = true })) do
		inline(line, base, links)
	end
	return links
end

return M
