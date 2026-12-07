-- Merge request picker: Telescope with a preview when it is installed, else vim.ui.select.
-- <C-s> cycles the list: all open MRs, MRs waiting for your review, MRs you opened.
local gitlab = require("tuicr_review.gitlab")
local threads = require("tuicr_review.threads")

local M = {}

local SCOPES = { { "all", "open merge requests" }, { "review", "waiting for your review" }, { "mine", "opened by you" } }

local function flags(mr)
	local f = {}
	if mr.draft then
		table.insert(f, "draft")
	end
	if mr.has_conflicts then
		table.insert(f, "conflicts")
	end
	if (mr.user_notes_count or 0) > 0 then
		table.insert(f, "💬" .. mr.user_notes_count)
	end
	if (mr.upvotes or 0) > 0 then
		table.insert(f, "👍" .. mr.upvotes)
	end
	return table.concat(f, " ")
end

local function preview_lines(mr)
	local lines = {
		"# !" .. mr.iid .. " " .. mr.title,
		"",
		("@%s · %s → %s · updated %s"):format(mr.author.username, mr.source_branch, mr.target_branch, threads.ago(mr.updated_at) or "?"),
	}
	local status = { mr.detailed_merge_status, flags(mr) }
	if #(mr.labels or {}) > 0 then
		table.insert(status, "labels: " .. table.concat(mr.labels, ", "))
	end
	if #(mr.reviewers or {}) > 0 then
		table.insert(status, "reviewers: " .. table.concat(vim.tbl_map(function(r)
			return "@" .. r.username
		end, mr.reviewers), ", "))
	end
	table.insert(lines, table.concat(vim.tbl_filter(function(x)
		return x and x ~= ""
	end, status), " · "))
	vim.list_extend(lines, { mr.web_url or "", "" })
	vim.list_extend(lines, vim.split(mr.description ~= "" and mr.description or "_No description._", "\n", { plain = true }))
	return lines
end

-- Telescope pickers here open in normal mode: j/k move, <CR> picks, / starts the search,
-- q or <Esc> closes.
local function normal_mode_keys(bufnr, map)
	local actions = require("telescope.actions")
	map("n", "/", function()
		vim.cmd("startinsert!")
	end)
	map("n", "q", function()
		actions.close(bufnr)
	end)
end

-- vim.ui.select through Telescope when it is installed (j/k, filtering), else vim.ui.select.
function M.select(items, opts, on_choice)
	if not pcall(require, "telescope") then
		return vim.ui.select(items, opts, on_choice)
	end
	local format = opts.format_item or tostring
	local actions = require("telescope.actions")
	local action_state = require("telescope.actions.state")
	require("telescope.pickers")
		.new(require("telescope.themes").get_dropdown({ initial_mode = "normal" }), {
			prompt_title = opts.prompt or "Choose",
			finder = require("telescope.finders").new_table({
				results = items,
				entry_maker = function(item)
					local text = format(item):gsub("\n", " ")
					return { value = item, display = text, ordinal = text }
				end,
			}),
			sorter = require("telescope.config").values.generic_sorter({}),
			attach_mappings = function(bufnr, map)
				actions.select_default:replace(function()
					local entry = action_state.get_selected_entry()
					actions.close(bufnr)
					on_choice(entry and entry.value)
				end)
				normal_mode_keys(bufnr, map)
				return true
			end,
		})
		:find()
end

-- Calls on_choice(mr) with the list entry of the chosen MR.
function M.pick_mr(root, on_choice)
	local scope = 1
	local me
	local function load()
		local name = SCOPES[scope][1]
		if name == "review" and not me then
			me = gitlab.me(root)
		end
		vim.notify("Loading " .. SCOPES[scope][2] .. " ...", vim.log.levels.INFO, { title = "review" })
		vim.cmd.redraw()
		local list, err = gitlab.list(root, name, me)
		if not list then
			vim.notify("GitLab: " .. err, vim.log.levels.ERROR, { title = "review" })
		end
		return list or {}
	end

	local ok = pcall(require, "telescope")
	if not ok then
		local list = load()
		if #list == 0 then
			return vim.notify("No open merge requests", vim.log.levels.INFO, { title = "review" })
		end
		return M.select(list, {
			prompt = "Review merge request",
			format_item = function(mr)
				return ("!%d %s (@%s) %s → %s %s"):format(mr.iid, mr.title, mr.author.username, mr.source_branch, mr.target_branch, flags(mr))
			end,
		}, function(mr)
			if mr then
				on_choice(mr)
			end
		end)
	end

	local pickers = require("telescope.pickers")
	local finders = require("telescope.finders")
	local previewers = require("telescope.previewers")
	local actions = require("telescope.actions")
	local action_state = require("telescope.actions.state")
	local entry_display = require("telescope.pickers.entry_display")
	local conf = require("telescope.config").values

	local displayer = entry_display.create({
		separator = " ",
		items = { { width = 6 }, { remaining = true }, { width = 18 }, { width = 14 } },
	})
	local function finder(list)
		return finders.new_table({
			results = list,
			entry_maker = function(mr)
				return {
					value = mr,
					ordinal = ("!%d %s %s %s %s"):format(mr.iid, mr.title, mr.author.username, mr.source_branch, mr.target_branch),
					display = function()
						return displayer({
							{ "!" .. mr.iid, "Number" },
							mr.title,
							{ "@" .. mr.author.username, "Comment" },
							{ flags(mr), "Special" },
						})
					end,
				}
			end,
		})
	end
	local function title()
		return "Merge requests: " .. SCOPES[scope][2] .. "  (<C-s> next list)"
	end
	pickers
		.new({ initial_mode = "normal" }, {
			prompt_title = title(),
			finder = finder(load()),
			sorter = conf.generic_sorter({}),
			previewer = previewers.new_buffer_previewer({
				title = "Merge request",
				define_preview = function(self, entry)
					vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, preview_lines(entry.value))
					vim.bo[self.state.bufnr].filetype = "markdown"
					vim.api.nvim_win_call(self.state.winid, function()
						vim.wo.wrap = true
					end)
				end,
			}),
			attach_mappings = function(bufnr, map)
				actions.select_default:replace(function()
					local entry = action_state.get_selected_entry()
					actions.close(bufnr)
					if entry then
						on_choice(entry.value)
					end
				end)
				normal_mode_keys(bufnr, map)
				map({ "i", "n" }, "<C-s>", function()
					scope = scope % #SCOPES + 1
					local picker = action_state.get_current_picker(bufnr)
					picker.prompt_border:change_title(title())
					picker:refresh(finder(load()), { reset_prompt = false })
				end)
				return true
			end,
		})
		:find()
end

return M
