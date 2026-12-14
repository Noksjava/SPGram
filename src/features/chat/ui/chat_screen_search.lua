local ui = require("src.shared.ui.ui_kit")

local FILTERS = {
    {label = "All messages"},
    {label = "Media", type = "searchMessagesFilterPhotoAndVideo"},
    {label = "Links", type = "searchMessagesFilterUrl"},
    {label = "Files", type = "searchMessagesFilterDocument"},
}

return function(screen)
    function screen:is_message_search_view()
        return self.search_active and (self.search_scope == "chat" or self.search_scope == "messages")
    end

    function screen:submit_message_search(query)
        local global = self.search_scope == "messages"
        local id = not global and self.tg.current_chat_id or nil
        self.tg:search_chat_messages(id, query, {global = global,
            all_topics = self.search_all_topics, sender = self.search_sender,
            filter = FILTERS[self.search_filter or 1].type})
    end

    function screen:has_message_search_filter()
        return (self.search_filter or 1) ~= 1 or self.search_sender ~= nil
    end

    function screen:change_search_scope(direction)
        if self.search_scope == "chat" then
            local forum = self.tg.forum
            if not forum or not forum.active then return end
            self.search_all_topics = not self.search_all_topics
        else
            local scopes = {"local", "public", "messages"}
            local index = self.search_scope == "public" and 2 or self.search_scope == "messages" and 3 or 1
            self.search_scope = scopes[(index - 1 + direction) % #scopes + 1]
            self.search_filter, self.search_sender = 1, nil
        end
        self:set_search_query(self.search_query, true)
        self:submit_search()
    end

    function screen:search_filter_menu()
        local items = {}
        for index, filter in ipairs(FILTERS) do
            items[#items + 1] = {label = filter.label, action = "message_search_filter",
                filter = index, checked = index == (self.search_filter or 1)}
        end
        if self.search_scope == "chat" and self.tg.me then
            items[#items + 1] = {label = "From me", action = "message_search_sender", sender = self.tg.me.id,
                checked = self.search_sender == self.tg.me.id}
            if self.search_origin_sender and self.search_origin_sender ~= self.tg.me.id then
                local id = self.search_origin_sender
                items[#items + 1] = {label = "From " .. self.tg:user_name(id), action = "message_search_sender",
                    sender = id, checked = self.search_sender == id}
            end
        end
        if self.search_scope == "chat" and not self.tg.forum then
            items[#items + 1] = {label = "Jump to date", action = "message_search_date"}
        end
        self.context_menu, self.menu_anim = {title = "Search filters", x = 140, y = 65, index = 1, items = items}, 0
    end

    function screen:close_message_search()
        self.search_active, self.search_open_target, self.search_scope, self.search_date = false, nil, nil, nil
        self:set_search_query("", false)
        self.keyboard.visible = false
    end

    function screen:message_search_open_selected()
        if self.search_submitted_query ~= self.search_query then self:submit_search(); return end
        local search = self.tg.message_search
        if not search or self.search_open_target then return end
        if search.error and #search.results == 0 then self.tg:load_message_search_page(search); return end
        local message = search.results[self.search_result_index or 1]
        if message then
            self.search_open_error = nil
            self.search_open_target = self.tg:open_message_search_result(message)
        end
    end

    function screen:update_message_search()
        local target = self.search_open_target
        if not target then return end
        if target.date_message then
            self.search_open_target = self.tg:open_message_search_result(target.date_message)
            return
        end
        if not target.error and not (target.page and (not target.topic_id or target.topic)) then
            if love.timer.getTime() < target.deadline then return end
            target.error = "Could not load this message"
        end
        self.search_open_target, self.tg.search_result_target = nil, nil
        if target.error then self.search_open_error = target.error; return end
        local tg, id = self.tg, self.tg.current_chat_id
        local forum = tg.forum
        local context = {chat_id = id, forum = forum, topic = forum and forum.active,
            history = id and tg.history_state[id], messages = id and tg.messages[id],
            scroll = self.model.scroll, smooth = self.smooth_scroll, cursor = self.message_cursor_id}
        self.search_active, self.keyboard.visible = false, false
        if target.chat_id ~= id then self:select_chat(target.chat_id, true) end
        self.search_context = context
        if target.topic then
            if not tg.forum or tg.forum.chat_id ~= target.chat_id then tg:show_forum_topics(target.chat_id) end
            tg.forum.active = target.topic
        end
        tg.history_state[target.chat_id] = nil
        tg:focus_quoted_message(target)
        self.composer_focus, self.sponsor_focus = nil, nil
    end

    function screen:restore_message_search()
        local context, tg = self.search_context, self.tg
        self.search_context = nil
        if context.chat_id then
            if tg.current_chat_id ~= context.chat_id then self:select_chat(context.chat_id, true) end
            tg.forum = context.forum
            if tg.forum then tg.forum.active = context.topic end
            tg.history_state[context.chat_id], tg.messages[context.chat_id] = context.history, context.messages
        elseif tg.current_chat_id then
            tg:close_chat()
        end
        self.model.scroll, self.smooth_scroll = context.scroll, context.smooth
        self.message_cursor_id, self.display_cursor_id = context.cursor, context.cursor
        self.search_active = true
    end

    function screen:message_search_keypressed(key)
        if self.context_menu then self:context_keypressed(key); return end
        if self.search_date then
            local pick = self.search_date
            local fields = {"year", "month", "day"}
            if key == "escape" or key == "b" then self.search_date = nil
            elseif key == "left" or key == "right" then
                pick.field = (pick.field - 1 + (key == "left" and -1 or 1)) % #fields + 1
            elseif key == "up" or key == "down" then
                local field = fields[pick.field]
                local delta = key == "up" and 1 or -1
                local candidate = {year = pick.year, month = pick.month, day = pick.day, hour = 12}
                candidate[field] = candidate[field] + delta
                if field ~= "day" then
                    local next_month = os.time({year = candidate.year, month = candidate.month + 1, day = 0, hour = 12})
                    candidate.day = math.min(candidate.day, tonumber(os.date("%d", next_month)))
                end
                local normalized = os.date("*t", os.time(candidate))
                if normalized.year >= 2013 and os.date("%Y%m%d", os.time(normalized)) <= os.date("%Y%m%d") then
                    pick.year, pick.month, pick.day = normalized.year, normalized.month, normalized.day
                end
            elseif key == "return" or key == "kpenter" then
                local date = os.time({year = pick.year, month = pick.month, day = pick.day, hour = 23, min = 59, sec = 59})
                self.search_date, self.search_open_error = nil, nil
                self.search_open_target = self.tg:find_search_date(self.tg.current_chat_id, date)
            end
            return
        end
        if (key == "escape" or key == "b") and not self.keyboard.language_menu then self:close_message_search(); return end
        if self.keyboard.visible and self:handle_virtual_keyboard(key) then return end
        if key == "left" or key == "right" or key == "l1" or key == "r1" then
            self:change_search_scope((key == "left" or key == "l1") and -1 or 1)
        elseif key == "options" or key == "y" then
            self:search_filter_menu()
        elseif key == "x" or key == "tab" then
            self.keyboard.visible = true
        elseif key == "return" or key == "kpenter" then
            self:message_search_open_selected()
        elseif key == "up" or key == "down" or key == "pageup" or key == "pagedown" then
            local search = self.tg.message_search
            if not search then return end
            local delta = key == "up" and -1 or key == "down" and 1 or key == "pageup" and -6 or 6
            local index = self.search_result_index or 1
            self.search_result_index = math.max(1, math.min(#search.results, index + delta))
            if delta > 0 and self.search_result_index >= #search.results - 3
                and (not search.error or index >= #search.results) then
                self.tg:load_message_search_page(search)
            end
        end
    end

    function screen:draw_message_search(w, h)
        local f, colors = self.fonts, ui.colors
        ui.rect(0, 0, w, h, colors.bg)
        ui.rect(0, 0, w, 66, colors.header)
        if self.search_date then
            local pick = self.search_date
            ui.text("Jump to date", 12, 14, f.subtitle, colors.accent)
            for i, item in ipairs({tostring(pick.year), ("%02d"):format(pick.month), ("%02d"):format(pick.day)}) do
                local x = w / 2 + (i - 2) * 90 - 35
                ui.rect(x, h / 2 - 26, 70, 52, i == pick.field and colors.accent_dark or colors.panel, 4)
                ui.text(item, x + (70 - f.normal:getWidth(item)) / 2, h / 2 - 7, f.normal, colors.text)
            end
            ui.button_hint("←→ Field   ↑↓ Adjust   {confirm} Jump   {back} Back",
                8, h - 22, f.tiny, colors.muted, w - 16)
            return
        end
        local forum = self.tg.forum
        local scope = self.search_scope == "messages" and "Messages"
            or (forum and (forum.active and not self.search_all_topics and "This topic" or "All topics") or "This chat")
        ui.text(scope, 12, 9, f.subtitle, colors.accent)
        local query = self.search_query or ""
        ui.text(ui.fit(query ~= "" and query or "Type a search", f.normal, w - 200), 12, 39, f.normal, colors.text)
        ui.text(FILTERS[self.search_filter or 1].label, w - 152, 39, f.small, colors.muted)
        local search = self.tg.message_search
        local results = search and search.results or {}
        local status = self.search_open_target and "Opening message…" or self.search_open_error
            or (search and search.error and (search.error .. (#results > 0 and " · Down at end to retry" or " · Select to retry")))
            or (search and search.token and (#results > 0 and "Loading more…" or "Searching…"))
            or (#results == 0 and search and search.complete and "No matches")
        local row_h, top = 45, 73
        local bottom = self.keyboard.visible and math.min(h - 260, 190) or h - 45
        local visible = math.max(1, math.floor((bottom - top) / row_h))
        local selected = self.search_result_index or 1
        self.search_result_offset = math.max(0, selected - visible, math.min(self.search_result_offset or 0, selected - 1))
        self.search_result_hits = {}
        for index = self.search_result_offset + 1, math.min(#results, self.search_result_offset + visible) do
            local y = top + (index - self.search_result_offset - 1) * row_h
            local message = results[index]
            local focused = index == selected
            ui.rect(8, y, w - 16, row_h - 3, focused and colors.accent_dark or colors.panel, 4)
            if focused then ui.focus_corners(8, y, w - 16, row_h - 3, colors.accent) end
            local from = self.tg:sender_name(message)
            if self.search_scope == "messages" then from = self.tg:chat_title(message.chat_id) .. " · " .. from end
            ui.text(ui.fit(from, f.small, w - 134), 17, y + 3, f.small, colors.accent)
            local date = (message.date and message.date > 0) and os.date("%d %b %Y", message.date) or ""
            ui.text(date, w - 16 - f.tiny:getWidth(date), y + 4, f.tiny, colors.muted)
            local caption = message.content and message.content.caption
            local snippet = (caption and caption.text ~= "" and caption.text or self.tg:message_text(message)):gsub("%s+", " ")
            local needle = query:match("^%s*(.-)%s*$"):lower()
            local match = #needle > 0 and snippet:lower():find(needle, 1, true)
            if match and match > 28 then
                local start = match - 24
                while snippet:byte(start) >= 128 and snippet:byte(start) < 192 do start = start + 1 end
                snippet = "…" .. snippet:sub(start)
            end
            local shown = ui.fit(snippet, f.small, w - 38)
            local first = #needle > 0 and shown:lower():find(needle, 1, true)
            if first then
                local last = first + #needle - 1
                local prefix, hit = shown:sub(1, first - 1), shown:sub(first, last)
                local x = 17 + f.small:getWidth(prefix)
                ui.rect(x, y + 22, f.small:getWidth(hit), f.small:getHeight(), colors.panel_alt, 2)
            end
            ui.text(shown, 17, y + 22, f.small, colors.text)
            self.search_result_hits[#self.search_result_hits + 1] = {index = index, y = y, h = row_h - 3}
        end
        if status then ui.text(ui.fit(status, f.small, w - 24), 12, bottom + 1, f.small, colors.muted) end
        local switch = (self.search_scope == "messages" or (forum and forum.active)) and "←→ Scope   " or ""
        ui.button_hint(switch .. "↑↓ Results   {confirm} Open   {options} Filters   {search} Edit   {back} Back",
            8, h - 22, f.tiny, colors.muted, w - 16)
        if self.keyboard.visible then self.keyboard:draw(query, "Search messages…") end
        if self.context_menu then self:draw_context_menu(f, colors, w, h) end
    end
end
