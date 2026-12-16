-- lf/ranger-style columns for oil.nvim: parent | current | preview
local M = {}

---@class oil-columns.Config
---@field ratios integer[] Column widths as in lf's `ratios`: parent, current, preview.
---@field preview boolean Open oil's preview on the right.

---@type oil-columns.Config
local defaults = {
	ratios = { 1, 2, 3 },
	preview = true,
}

---@type oil-columns.Config
M.config = vim.deepcopy(defaults)

local api = vim.api
local group = api.nvim_create_augroup("oil-columns", { clear = true })
local enabled = false

---@type table<integer, { main: integer?, parent: integer? }>
local tabs = {}

local function state()
	local tab = api.nvim_get_current_tabpage()
	tabs[tab] = tabs[tab] or {}
	return tabs[tab]
end

local function valid(win)
	return win and api.nvim_win_is_valid(win)
end

local function close_win(win)
	if valid(win) and #api.nvim_tabpage_list_wins(0) > 1 then
		api.nvim_win_close(win, true)
	end
end

local function preview_win()
	for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
		if vim.wo[win].previewwindow then
			return win
		end
	end
end

local function close_parent(st)
	close_win(st.parent)
	st.parent = nil
end

local function close_columns(st)
	close_parent(st)
	local pw = preview_win()
	if pw and vim.w[pw].oil_preview then
		close_win(pw)
	end
end

---Resize the columns of {st} to `ratios`; the main column takes what's left.
local function apply_ratios(st)
	local r = M.config.ratios
	local pw = preview_win()
	local total = r[2] + (valid(st.parent) and r[1] or 0) + (pw and r[3] or 0)
	local function set(win, ratio)
		if valid(win) then
			api.nvim_win_set_width(win, math.max(1, math.floor(vim.o.columns * ratio / total)))
		end
	end
	set(st.parent, r[1])
	set(pw, r[3])
end

---Put the parent column's cursor on the entry named {name}.
local function focus_entry(win, name)
	local oil = require("oil")
	local buf = api.nvim_win_get_buf(win)
	for lnum = 1, api.nvim_buf_line_count(buf) do
		local entry = oil.get_entry_on_line(buf, lnum)
		if entry and entry.name == name then
			api.nvim_win_set_cursor(win, { lnum, 0 })
			return
		end
	end
end

---Show {dir}'s parent left of {win}, with the cursor on {dir}.
local function update_parent(st, win, dir)
	local oil = require("oil")
	local path = dir:gsub("/$", "")
	if path == "" then -- at /
		return close_parent(st)
	end
	local parent, name = vim.fs.dirname(path), vim.fs.basename(path)

	if not valid(st.parent) then
		local scratch = api.nvim_create_buf(false, true)
		vim.bo[scratch].bufhidden = "wipe"
		st.parent = api.nvim_open_win(scratch, false, { split = "left", win = win })
		vim.wo[st.parent].winfixwidth = true
		vim.wo[st.parent].cursorline = true
	end

	local pbuf = api.nvim_win_get_buf(st.parent)
	local shown = vim.bo[pbuf].filetype == "oil" and oil.get_current_dir(pbuf)
	if shown and shown:gsub("/$", "") == parent:gsub("/$", "") and vim.b[pbuf].oil_ready then
		focus_entry(st.parent, name)
	else
		local pwin = st.parent
		api.nvim_win_call(pwin, function()
			oil.open(parent, nil, function()
				if valid(pwin) then
					focus_entry(pwin, name)
				end
			end)
		end)
	end
end

---Lay out columns around {win} if it shows a ready oil directory.
local function sync(win)
	if not enabled or not valid(win) then
		return
	end
	if api.nvim_win_get_config(win).relative ~= "" then
		-- Floating oil: no parent column, but oil can place a preview beside it
		local buf = api.nvim_win_get_buf(win)
		if M.config.preview and vim.bo[buf].filetype == "oil" and vim.b[buf].oil_ready and not preview_win() then
			require("oil").open_preview()
		end
		return
	end
	local st = state()
	if win == st.parent or vim.wo[win].previewwindow then
		return
	end
	local buf = api.nvim_win_get_buf(win)
	if vim.bo[buf].filetype ~= "oil" then
		if win == st.main then
			close_columns(st)
			st.main = nil
		end
		return
	end
	if not vim.b[buf].oil_ready then
		return -- OilEnter fires once it is
	end

	if st.main ~= win then
		close_parent(st)
		st.main = win
	end

	local dir = require("oil").get_current_dir(buf)
	if dir then
		update_parent(st, win, dir)
	else -- non-local adapter (ssh, trash): no parent column
		close_parent(st)
	end

	-- Oil keeps an existing preview in sync with the cursor itself
	if M.config.preview and api.nvim_get_current_win() == win and not preview_win() then
		require("oil").open_preview({ vertical = true, split = "botright" }, function()
			apply_ratios(st)
		end)
	end
	apply_ratios(st)
end

-- Sync the current window, but only if it still shows the buffer the event was
-- for: oil's preview and our parent column load oil buffers in other windows.
local function on_event(args)
	local buf = args.data and args.data.buf or args.buf
	vim.schedule(function()
		local win = api.nvim_get_current_win()
		if not buf or api.nvim_win_get_buf(win) == buf then
			sync(win)
		end
	end)
end

-- Oil reports unreadable directories (e.g. EACCES) with an error message even
-- when they are only being previewed. Show those in the pane instead.
local notify
local ns = api.nvim_create_namespace("oil-columns")

local function shown_in_main(buf)
	for _, st in pairs(tabs) do
		if valid(st.main) and api.nvim_win_get_buf(st.main) == buf then
			return true
		end
	end
	return false
end

local function quiet_notify(msg, ...)
	local name, err
	if type(msg) == "string" then
		name, err = msg:match("^Error rendering oil buffer (%S+): (.*)$")
	end
	local buf = name and vim.fn.bufnr(name)
	if buf and buf > 0 and not shown_in_main(buf) then
		api.nvim_buf_clear_namespace(buf, ns, 0, -1)
		api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { err, "ErrorMsg" } } })
		return
	end
	return notify(msg, ...)
end

function M.enable()
	enabled = true
	if vim.notify ~= quiet_notify then
		notify = vim.notify
		vim.notify = quiet_notify
	end
	api.nvim_clear_autocmds({ group = group })
	api.nvim_create_autocmd("User", { group = group, pattern = "OilEnter", callback = on_event })
	api.nvim_create_autocmd("BufWinEnter", { group = group, callback = on_event })
	-- The side columns are display-only: bounce focus back to the main column.
	api.nvim_create_autocmd("WinEnter", {
		group = group,
		callback = function()
			local st = state()
			local win = api.nvim_get_current_win()
			if (win == st.parent or win == preview_win()) and valid(st.main) then
				vim.schedule(function()
					if valid(st.main) then
						api.nvim_set_current_win(st.main)
					end
				end)
			end
		end,
	})
	-- Close the side columns first so :q acts on the last window.
	api.nvim_create_autocmd("QuitPre", {
		group = group,
		callback = function()
			local st = state()
			if api.nvim_get_current_win() == st.main and not vim.bo.modified then
				close_columns(st)
			end
		end,
	})
	api.nvim_create_autocmd("VimResized", {
		group = group,
		callback = function()
			apply_ratios(state())
		end,
	})
	api.nvim_create_autocmd("TabClosed", {
		group = group,
		callback = function()
			for tab in pairs(tabs) do
				if not api.nvim_tabpage_is_valid(tab) then
					tabs[tab] = nil
				end
			end
		end,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			local st = state()
			if tonumber(args.match) == st.main then
				vim.schedule(function()
					close_columns(st)
					st.main = nil
				end)
			end
		end,
	})
	on_event({})
end

function M.disable()
	enabled = false
	if vim.notify == quiet_notify then
		vim.notify = notify
	end
	api.nvim_clear_autocmds({ group = group })
	close_columns(state())
end

function M.toggle()
	if enabled then M.disable() else M.enable() end
end

---@param opts? oil-columns.Config|{}
function M.setup(opts)
	M.config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
	M.enable()
end

return M
