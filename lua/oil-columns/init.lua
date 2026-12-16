-- lf/ranger-style columns for oil.nvim: parent | current | preview
local M = {}

---@class oil-columns.Config
---@field ratios integer[] Column widths as in lf's `ratios`: parent, current, preview.
---@field preview boolean Open oil's preview on the right.
---@field image_preview boolean Render images in the preview pane via `vim.ui.img` (Nvim 0.13+).
---@field cell_aspect? number Override terminal cell width/height ratio (auto-detected via TIOCGWINSZ when nil).

---@type oil-columns.Config
local defaults = {
	ratios = { 1, 2, 3 },
	preview = true,
	image_preview = true,
	cell_aspect = nil,
}

---@type oil-columns.Config
M.config = vim.deepcopy(defaults)

local api = vim.api
local group = api.nvim_create_augroup("oil-columns", { clear = true })
local enabled = false

---@class oil-columns.TabState
---@field main? integer
---@field parent? integer
---@field preview? integer
---@field pending_buf? integer
---@field pending_name? string
---@field sync_scheduled? boolean
---@field opening_preview? boolean
---@field img_id? integer
---@field img_buf? integer
---@field img_path? string
---@field img_w? integer
---@field img_h? integer
---@field img_serial? integer
---@field img_proc? vim.SystemObj
---@field img_sync_scheduled? boolean

---@type table<integer, oil-columns.TabState>
local tabs = {}

local function get_state(tab)
	return tabs[tab or api.nvim_get_current_tabpage()]
end

local function state(tab)
	tab = tab or api.nvim_get_current_tabpage()
	local st = tabs[tab]
	if not st then
		st = {}
		tabs[tab] = st
	end
	return st
end

local function valid(win)
	return win and api.nvim_win_is_valid(win)
end

local function close_win(win)
	if valid(win) and #api.nvim_tabpage_list_wins(api.nvim_win_get_tabpage(win)) > 1 then
		api.nvim_win_close(win, true)
	end
end

local function preview_win(st, tab)
	if st and valid(st.preview) and vim.wo[st.preview].previewwindow then
		return st.preview
	end
	for _, win in ipairs(api.nvim_tabpage_list_wins(tab or 0)) do
		if vim.wo[win].previewwindow then
			if st then
				st.preview = win
			end
			return win
		end
	end
	if st then
		st.preview = nil
	end
end

local function close_parent(st)
	close_win(st.parent)
	st.parent = nil
	st.pending_buf = nil
	st.pending_name = nil
end

local function clear_image(st)
	if st and (st.img_id or st.img_proc or st.img_buf) then
		require("oil-columns.image").clear(st)
	end
end

local function cursor_entry(src_win)
	if not valid(src_win) then
		return nil
	end
	local buf = api.nvim_win_get_buf(src_win)
	if vim.bo[buf].filetype ~= "oil" then
		return nil
	end
	local lnum = api.nvim_win_get_cursor(src_win)[1]
	return require("oil").get_entry_on_line(buf, lnum)
end

local function update_preview_statusline(pw, entry)
	if not valid(pw) or api.nvim_win_get_config(pw).relative ~= "" then
		return
	end
	local label = entry and entry.name and (entry.name .. (entry.type == "directory" and "/" or ""))
	local stl = label and ("%<" .. label:gsub("%%", "%%%%") .. " %h%w%m%r%=%-14.(%l,%c%V%) %P") or ""
	if vim.wo[pw].statusline ~= stl then
		vim.wo[pw].statusline = stl
	end
end

local function sync_preview(st, src_win, pw)
	local entry = cursor_entry(src_win)
	if M.config.image_preview then
		require("oil-columns.image").sync(st, src_win, pw, entry)
	else
		clear_image(st)
	end
	update_preview_statusline(pw, entry)
end

local function schedule_preview_sync(st, src_win, pw)
	if not st or st.img_sync_scheduled then
		return
	end
	st.img_sync_scheduled = true
	vim.schedule(function()
		st.img_sync_scheduled = false
		if not enabled then
			return
		end
		local win = valid(pw) and pw or preview_win(st)
		local src = valid(src_win) and src_win or (win and vim.w[win].oil_source_win) or st.main
		sync_preview(st, src, win)
	end)
end

local function close_columns(st, tab)
	if not st then
		return
	end
	clear_image(st)
	close_parent(st)
	local pw = preview_win(st, tab)
	if pw and vim.w[pw].oil_preview then
		close_win(pw)
	end
	st.preview = nil
	if st.blank_buf and api.nvim_buf_is_valid(st.blank_buf) then
		pcall(api.nvim_buf_delete, st.blank_buf, { force = true })
	end
	st.blank_buf = nil
end

---Resize the columns of {st} to `ratios`; the main column takes what's left.
local function apply_ratios(st, pw)
	if not st or not valid(st.main) then
		return
	end
	local r = M.config.ratios
	pw = pw or preview_win(st)
	local total = r[2] + (valid(st.parent) and r[1] or 0) + (pw and r[3] or 0)
	local cols = vim.o.columns
	local function set(win, ratio)
		if valid(win) then
			local width = math.max(1, math.floor(cols * ratio / total))
			if api.nvim_win_get_width(win) ~= width then
				api.nvim_win_set_width(win, width)
			end
		end
	end
	set(st.parent, r[1])
	set(pw, r[3])
end

---Put the parent column's cursor on the entry named {name}.
local function focus_entry(win, name)
	local oil = require("oil")
	local buf = api.nvim_win_get_buf(win)
	local cur = api.nvim_win_get_cursor(win)[1]
	local cur_entry = oil.get_entry_on_line(buf, cur)
	if cur_entry and cur_entry.name == name then
		return
	end
	for lnum, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
		if line:find(name, 1, true) then
			local entry = oil.get_entry_on_line(buf, lnum)
			if entry and entry.name == name then
				api.nvim_win_set_cursor(win, { lnum, 0 })
				return
			end
		end
	end
end

---Show {buf}'s parent left of {win}, with the cursor on {buf}'s directory.
local function update_parent(st, win, buf)
	local buf_name = api.nvim_buf_get_name(buf)
	local scheme, ppath = buf_name:match("^([%w_-]+://)(.+)$")
	local trimmed = ppath and ppath:gsub("/$", "") or ""
	if not scheme or trimmed == "" then -- at /
		return close_parent(st)
	end
	local parent_posix, name = trimmed:match("^(.*)/([^/]+)$")
	if not parent_posix or not name then
		return close_parent(st)
	end
	local parent_url = scheme .. parent_posix .. "/"
	local target_buf = vim.fn.bufadd(parent_url)

	if not valid(st.parent) then
		st.parent = api.nvim_open_win(target_buf, false, { split = "left", win = win })
		vim.wo[st.parent].winfixwidth = true
		vim.wo[st.parent].cursorline = true
	elseif api.nvim_win_get_buf(st.parent) ~= target_buf then
		api.nvim_win_call(st.parent, function()
			api.nvim_win_set_buf(st.parent, target_buf)
		end)
	end

	if vim.b[target_buf].oil_ready then
		st.pending_buf = nil
		st.pending_name = nil
		focus_entry(st.parent, name)
	else
		st.pending_buf = target_buf
		st.pending_name = name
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
		local st = state()
		if M.config.preview and vim.bo[buf].filetype == "oil" and vim.b[buf].oil_ready then
			local pw = preview_win(st)
			if not pw and not st.opening_preview then
				st.opening_preview = true
				require("oil").open_preview(nil, function()
					st.opening_preview = false
					sync_preview(st, win, preview_win(st))
				end)
			elseif pw then
				sync_preview(st, win, pw)
			end
		end
		return
	end
	local st = get_state()
	if st and (win == st.parent or vim.wo[win].previewwindow) then
		return
	end
	local buf = api.nvim_win_get_buf(win)
	if vim.bo[buf].filetype ~= "oil" then
		if st and win == st.main then
			close_columns(st)
			st.main = nil
		end
		return
	end
	if not vim.b[buf].oil_ready then
		return -- OilEnter fires once it is
	end

	st = st or state()
	if st.main ~= win then
		close_parent(st)
		st.main = win
	end

	if require("oil").get_current_dir(buf) then
		update_parent(st, win, buf)
	else -- non-local adapter (ssh, trash): no parent column
		close_parent(st)
	end

	local pw = preview_win(st)
	-- Oil keeps an existing preview in sync with the cursor itself
	if M.config.preview and api.nvim_get_current_win() == win and not pw and not st.opening_preview then
		st.opening_preview = true
		require("oil").open_preview({ vertical = true, split = "botright" }, function()
			st.opening_preview = false
			local new_pw = preview_win(st)
			apply_ratios(st, new_pw)
			sync_preview(st, win, new_pw)
		end)
	else
		apply_ratios(st, pw)
		sync_preview(st, win, pw)
	end
end

local function schedule_sync()
	local st = state()
	if st.sync_scheduled then
		return
	end
	st.sync_scheduled = true
	vim.schedule(function()
		st.sync_scheduled = false
		sync(api.nvim_get_current_win())
	end)
end

-- Sync the current window, filtering out unrelated buffers and side-column churn
-- before scheduling work on the event loop.
local function on_oil_enter(args)
	local buf = args.data and args.data.buf
	if not buf then
		return
	end
	for _, st in pairs(tabs) do
		if st.pending_buf == buf then
			st.pending_buf = nil
			local name = st.pending_name
			st.pending_name = nil
			if valid(st.parent) and api.nvim_win_get_buf(st.parent) == buf then
				focus_entry(st.parent, name)
			end
		end
	end
	if api.nvim_win_get_buf(api.nvim_get_current_win()) == buf then
		schedule_sync()
	end
end

local function on_buf_win_enter(args)
	local win = api.nvim_get_current_win()
	local buf = args.buf
	if api.nvim_win_get_buf(win) ~= buf then
		return
	end
	if vim.wo[win].previewwindow and vim.w[win].oil_preview then
		local st = state()
		if buf ~= st.img_buf then
			clear_image(st)
			schedule_preview_sync(st, vim.w[win].oil_source_win or st.main, win)
		end
		return
	end
	local st = get_state()
	if st and (win == st.parent or vim.wo[win].previewwindow) then
		return
	end
	if vim.bo[buf].filetype == "oil" or (st and win == st.main) then
		schedule_sync()
	end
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

local function find_buf_by_name(name)
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == name then
			return buf
		end
	end
end

local function quiet_notify(msg, ...)
	local name, err
	if type(msg) == "string" then
		name, err = msg:match("^Error rendering oil buffer (.-): (.*)$")
	end
	local buf = name and find_buf_by_name(name)
	if buf and not shown_in_main(buf) then
		api.nvim_buf_clear_namespace(buf, ns, 0, -1)
		api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { err, "ErrorMsg" } } })
		return
	end
	return notify(msg, ...)
end

-- Prevent oil.nvim from reading binary image/PDF files as text when we render them.
local orig_disable_preview
local wrapped_disable_preview

local function unhook_disable_preview()
	if not wrapped_disable_preview then
		return
	end
	local ok, oil_cfg = pcall(require, "oil.config")
	if ok and oil_cfg.preview_win and oil_cfg.preview_win.disable_preview == wrapped_disable_preview then
		oil_cfg.preview_win.disable_preview = orig_disable_preview
	end
	orig_disable_preview = nil
	wrapped_disable_preview = nil
end

local function hook_disable_preview()
	if not M.config.image_preview then
		return unhook_disable_preview()
	end
	local ok, oil_cfg = pcall(require, "oil.config")
	if not ok or not oil_cfg.preview_win then
		return
	end
	local img = require("oil-columns.image")
	if not img.available() then
		return
	end
	if oil_cfg.preview_win.disable_preview ~= wrapped_disable_preview then
		orig_disable_preview = oil_cfg.preview_win.disable_preview
		wrapped_disable_preview = function(filename)
			if type(filename) == "string" and img.is_image(filename) then
				return true
			end
			return orig_disable_preview and orig_disable_preview(filename) or false
		end
		oil_cfg.preview_win.disable_preview = wrapped_disable_preview
	end
end

function M.enable()
	enabled = true
	if vim.notify ~= quiet_notify then
		notify = vim.notify
		vim.notify = quiet_notify
	end
	hook_disable_preview()
	api.nvim_clear_autocmds({ group = group })
	api.nvim_create_autocmd("User", { group = group, pattern = "OilEnter", callback = on_oil_enter })
	api.nvim_create_autocmd("BufWinEnter", { group = group, callback = on_buf_win_enter })
	-- The side columns are display-only: bounce focus back to the main column.
	api.nvim_create_autocmd("WinEnter", {
		group = group,
		callback = function()
			local st = get_state()
			if not st then
				return
			end
			local win = api.nvim_get_current_win()
			if valid(st.main) then
				if win == st.parent or vim.wo[win].previewwindow then
					vim.schedule(function()
						if valid(st.main) and api.nvim_get_current_win() == win then
							api.nvim_set_current_win(st.main)
						end
					end)
				elseif win == st.main then
					schedule_preview_sync(st, st.main, preview_win(st))
				else
					-- Focus moved to another split or floating picker: don't leave image over it.
					clear_image(st)
				end
			elseif st.img_id and not vim.wo[win].previewwindow and api.nvim_win_get_config(win).relative == "" then
				clear_image(st)
			end
		end,
	})
	-- Close the side columns first so :q acts on the last window.
	api.nvim_create_autocmd("QuitPre", {
		group = group,
		callback = function()
			local st = get_state()
			if st and api.nvim_get_current_win() == st.main and not vim.bo.modified then
				close_columns(st)
			end
		end,
	})
	api.nvim_create_autocmd("VimResized", {
		group = group,
		callback = function()
			local st = get_state()
			apply_ratios(st)
			if st and valid(st.main) and M.config.image_preview then
				require("oil-columns.image").refresh_cell_aspect()
				schedule_preview_sync(st, st.main, preview_win(st))
			end
		end,
	})
	api.nvim_create_autocmd("TabLeave", {
		group = group,
		callback = function()
			clear_image(get_state())
		end,
	})
	api.nvim_create_autocmd("TabEnter", {
		group = group,
		callback = function()
			local st = get_state()
			if st and valid(st.main) and api.nvim_get_current_win() == st.main and M.config.image_preview then
				schedule_preview_sync(st, st.main, preview_win(st))
			end
		end,
	})
	api.nvim_create_autocmd("TabClosed", {
		group = group,
		callback = function()
			for tab, st in pairs(tabs) do
				if not api.nvim_tabpage_is_valid(tab) then
					clear_image(st)
					tabs[tab] = nil
				end
			end
		end,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			local closed = tonumber(args.match)
			for tab, st in pairs(tabs) do
				if closed == st.main then
					vim.schedule(function()
						if api.nvim_tabpage_is_valid(tab) then
							close_columns(st, tab)
						else
							clear_image(st)
						end
						st.main = nil
					end)
					return
				elseif closed == st.preview then
					clear_image(st)
					st.preview = nil
					return
				end
			end
		end,
	})
	if vim.bo[api.nvim_get_current_buf()].filetype == "oil" then
		schedule_sync()
	end
end

function M.disable()
	enabled = false
	if vim.notify == quiet_notify then
		vim.notify = notify
	end
	unhook_disable_preview()
	api.nvim_clear_autocmds({ group = group })
	for tab, st in pairs(tabs) do
		if api.nvim_tabpage_is_valid(tab) then
			close_columns(st, tab)
		end
	end
	tabs = {}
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
