-- The chat: one at a time, made of an agent client (boomer.codex or
-- boomer.acp), its current session, and the prompt buffer showing it
-- (boomer.view). Switching sessions keeps the client and swaps in a fresh
-- buffer; switching agents, or restarting one that exited, replaces both.
--
-- Data flow: <CR> in the prompt and :Boomer commands call into this module,
-- which drives the client; the client talks JSON-RPC to the agent
-- (boomer.rpc) and reports back through the `on` callbacks set up in start().
-- All callbacks run on the main loop, so no locking is needed.

---Callbacks an adapter reports through.
---@class boomer.Callbacks
---@field text fun(role: 'user'|'agent', text: string, id: string?) Message text (streamed).
---@field tool fun(title: string) A tool call started (or failed).
---@field diff fun(diffs: boomer.Diff[]) A tool call's file changes; once per tool call.
---@field error fun(msg: string)
---@field permission fun(req: boomer.Permission) The agent asks before acting, or asks a question.
---@field settled fun() The agent withdrew a request (set its `done`).
---@field exit fun(msg: string) The agent process exited.
---@field status fun(fields: table) Status fields to merge; vim.NIL clears one.
---@field commands fun(list: { name: string, desc: string?, hint: string? }[]) Agent slash commands.

---A permission request, or a question if it has `fields`. Answered at most
---once: by the user, or by the adapter (cancel, turn end), which sets `done`.
---@class boomer.Permission
---@field title string
---@field details string[]
---@field choices? { label: string, result: any }[] Everything but Deny (permissions only).
---@field fields? boomer.Field[] A question's fields, answered one at a time.
---@field submit? fun(values: table<string, any>): any A question's result, given its answers.
---@field deny any Result sent for Deny, a dismissed picker or a declined question.
---@field cancel? any Result the adapter sends when the turn is cancelled or ends.
---@field diffs? boomer.Diff[] File changes to approve, unless already shown.
---@field reply fun(result: any)
---@field done? boolean
---@field values? table<string, any> Answers so far (kept by the chat).
---@field shown? table<string, string> Answer labels so far (kept by the chat).
---@field at? integer Index of the field to answer next (kept by the chat).
---@field marks? table<integer, boolean> Choices marked in a `multi` field (kept by the chat).
---@field typed? string Other answer of a `multi` field (kept by the chat).
---@field draft? string Invalid text typed, to edit (kept by the chat).
---@field gen? integer Picker generation (kept by the chat).

---A question field. With `choices` it is answered with a picker, else by
---typing. Its value is the chosen `value` (a list of them if `multi`), or the
---typed text (a number for `input` number and integer); nil if skipped.
---@class boomer.Field
---@field id string
---@field label string Names it in the transcript.
---@field prompt string The picker's or input's prompt.
---@field choices? { label: string, value: any, desc: string? }[]
---@field multi? boolean Several choices may be picked.
---@field other? boolean An extra choice is answered by typing (one more value if `multi`).
---@field input? 'string'|'number'|'integer' What is typed (default string).
---@field secret? boolean Typed without echo.
---@field optional? boolean May be skipped.
---@field default? any
---@field min? number Minimum value, length or number of choices.
---@field max? number Maximum value, length or number of choices.

---The adapter interface, implemented by boomer.codex and boomer.acp. Errors
---are { message = string } tables; `session` is set while a session is open.
---@class boomer.Client
---@field session? string
---@field close fun(self, force: boolean?)
---@field new_session fun(self, cwd: string, cb: fun(err: table?))
---@field load_session fun(self, id: string, cwd: string, cb: fun(err: table?))
---@field list_sessions fun(self, cwd: string?, cb: fun(err: table?, items: { id: string, title: string, updated: string?, cwd: string? }[]?)) All directories when cwd is nil.
---@field prompt fun(self, text: string, cb: fun(err: table?, status: string?))
---@field steer? fun(self, text: string, cb: fun(err: table?, joined: boolean?)): boolean Add text to the running turn; false if the agent cannot (cb never runs). `joined` is false if no turn could take it, leaving it to be sent as a prompt; an error with `remote` set is the agent's answer, so it did not take the text.
---@field cancel fun(self, cb: fun(err: table)?)
---@field compact? fun(self, cb: fun(err: table?, status: string?)) Native compaction, if supported.
---@field rate_limits? fun(self, cb: fun()) Refresh the `limits` status before /usage.
---@field settings fun(self): boomer.Setting[]
---@field configure fun(self, id: string, value: any, cb: fun(err: table?)) Codex: from the next turn.

local config = require('boomer.config')
local util = require('boomer.util')
local commands = require('boomer.commands')
local status_mod = require('boomer.status')
local M = {}

---@class boomer.Chat
---@field opts boomer.Profile
---@field cwd string Working directory of the current session (see config.cwd()).
---@field client? boomer.Client nil if the agent failed to start.
---@field view boomer.View Shows the current session.
---@field state boomer.Status
---@field session? string Open session ID (set once it is ready).
---@field agent_commands table<string, table> Slash commands advertised by the agent.
---@field sessions? table[] Last listed saved sessions (for their titles).
---@field requests boomer.Permission[] Permission requests and questions waiting to be shown.
---@field prompts boomer.Queued[] Prompts waiting for the turn or session to be ready.
---@field asking? boomer.Permission The request or question being shown.
---@field loading? boolean Starting the agent or opening a session.
---@field busy? boolean A turn is running.
---@field cancelling? boolean
---@field dead? boolean The agent exited or failed to start.
---@field closed? boolean Closed by the user; callbacks are ignored.
---@field picks? integer Picker generation; see pick().
---@field announce? 'agent'|'session' Confirm the switch once the session is ready.

---A queued prompt.
---@class boomer.Queued
---@field text string Sent to the agent.
---@field line string As typed: shown when sent, or put back into the draft.
---@field draft? string Put back into the draft instead of `line`.
---@field command? boolean An agent command: never steered into a turn.
---@field steering? boolean Being steered into the running turn (see hurry()).
---@field steered? boolean Steered and not taken; queued ahead of the prompts queued before it.

---@type boomer.Chat?
local chat
-- Profile name of the agent last started; a new chat starts it again.
---@type string?
local last_agent
-- Generation of the picker of the agent to start: setup(), close(), starting
-- a chat or a newer such picker makes an open one stale; its answer is dropped.
local agent_picks = 0
local group = vim.api.nvim_create_augroup('Boomer', { clear = true })

-- Validate and apply options; see :help boomer-config.
---@param opts? table
function M.setup(opts)
    config.set(opts)
    last_agent, agent_picks = nil, agent_picks + 1
end

-- Merge status fields (vim.NIL clears one) and announce the change.
local function update(c, fields)
    for k, v in pairs(fields) do
        if v == vim.NIL then
            c.state[k] = nil
        else
            c.state[k] = v
        end
    end
    c.view:set_busy(status_mod.busy(c.state.state))
    status_mod.changed(c)
end

local function set_state(c, s)
    update(c, { state = s })
end

-- Write a warning or error into the chat's transcript; also notify while the
-- chat is hidden, and only notify without a chat.
local function say(c, kind, msg, level)
    msg = msg:gsub('%s+$', '')
    if c and not c.closed and c.view:valid() then
        c.view:write(kind .. ': ' .. msg, 'Boomer' .. kind)
        if c.view:visible() then
            return
        end
    end
    vim.notify(msg, level, { title = 'Boomer' })
end

-- Warn in chat `c` (default: the current chat) and return nil, so command
-- functions can `return warn(...)`.
local function warn(msg, c)
    say(c or chat, 'Warning', msg, vim.log.levels.WARN)
    return nil
end

-- Write an error into the chat. After the agent exits, later errors only
-- repeat the exit message, so they are dropped.
local function report(c, msg)
    if not c.dead then
        say(c, 'Error', msg, vim.log.levels.ERROR)
    end
end

-- Whether `view` still shows chat `c`, the current one: answers that arrive
-- after the chat closed or its session was replaced are dropped.
local function current(c, view)
    return c ~= nil and chat == c and c.view == view
end

-- `/name args` as typed; `args` may be nil or ''.
local function command_line(name, args)
    return '/' .. name .. ((args or '') ~= '' and (' ' .. args) or '')
end

-- Prompt queue ------------------------------------------------------------------
--
-- Prompts submitted while a turn runs or the session loads wait in c.prompts
-- and are sent one per turn, in order (drain). They are shown as virtual
-- lines until sent. One steered into the running turn skips them (hurry).
-- A cancel, a failed turn or the loss of the session puts them back into the
-- draft (restore); one being steered waits for the agent's answer first.

-- Whether new prompts must wait in the queue.
local function occupied(c)
    return c.busy or c.loading or #c.prompts > 0
end

local function sync_queue(c)
    c.view:set_queued(vim.tbl_map(function(e)
        return e.line
    end, c.prompts))
    update(c, { queued = #c.prompts > 0 and #c.prompts or vim.NIL })
end

-- Put text back into the draft, before what is being typed.
local function unshift(view, text)
    if text == '' or not view:valid() then
        return
    end
    local typed = view:draft()
    view:set_draft(typed ~= '' and (text .. '\n\n' .. typed) or text)
end

-- Move the queued prompts into the draft. Unless `all`, prompts steered into
-- the turn stay queued while the agent has yet to answer for any of them (see
-- hurry): they may have been sent, and the rest go into the draft with them,
-- in order.
local function restore(c, all)
    local pending = false
    for _, e in ipairs(c.prompts) do
        pending = pending or e.steering == true
    end
    local parts, kept = {}, {}
    for _, e in ipairs(c.prompts) do
        if pending and e.steered and not all then
            e.restored = true
            table.insert(kept, e)
        else
            table.insert(parts, e.draft or e.line)
        end
    end
    if #parts == 0 then
        return
    end
    c.prompts = kept
    sync_queue(c)
    unshift(c.view, table.concat(parts, '\n\n'))
end

-- The agent exited or failed to start: report why, return the queue to the
-- draft and stop the process (a no-op once it has exited).
local function fail(c, msg)
    report(c, msg)
    c.dead, c.loading, c.requests = true, false, {}
    set_state(c, 'exited')
    restore(c, true)
    if c.client then
        c.client:close()
    end
end

local function close(c)
    if chat == c then
        chat = nil
    end
    c.closed, c.requests, c.prompts = true, {}, {}
    if c.client then
        c.client:close()
    end
end

-- Pickers --------------------------------------------------------------------
--
-- vim.ui.select pickers leave Insert mode. A picker opened from Insert mode in
-- the chat (typing /model, or a permission request while typing) returns
-- there once it is answered and Normal mode is back in the chat window. A
-- picker opened while another's answer is handled (the next permission
-- request) inherits this, and only the last one returns to Insert mode. A
-- picker answered after a newer one opened (shown again by :Boomer) leaves
-- that to the newer one.

-- The picker whose answer is being handled, if any, and the last one opened.
local answering, latest

-- Start Insert mode at the end of the draft if `win` is the current chat window.
local function insert(win)
    if win ~= vim.api.nvim_get_current_win() or vim.bo.filetype ~= 'boomer' then
        return
    end
    local count = vim.api.nvim_buf_line_count(0)
    local line = vim.api.nvim_buf_get_lines(0, count - 1, count, false)[1]
    vim.api.nvim_win_set_cursor(0, { count, #line })
    vim.cmd.startinsert({ bang = true })
end

-- Return to Insert mode in `win` once in Normal mode. Some pickers answer
-- before leaving their own mode (fzf-lua's terminal is still in Terminal
-- mode), so then wait for the next mode change.
local function resume(win)
    local mode = vim.api.nvim_get_mode().mode
    if mode == 'n' then
        insert(win)
    elseif mode:sub(1, 1) ~= 'i' then
        vim.api.nvim_create_autocmd('ModeChanged', {
            once = true,
            callback = function()
                if vim.v.event.new_mode == 'n' then
                    vim.schedule(function()
                        insert(win)
                    end)
                end
            end,
        })
    end
end

-- Open a picker or input with open(done), where done(answer) takes the
-- answer, and call cb(answer) scheduled, once; cb(nil, err) if the UI throws.
-- It opens on the next tick, after the mapping that opened it. If wanted() is
-- false by then, it is not opened and cb(nil) runs.
local function ui_call(open, cb, wanted)
    local picker = {}
    latest = picker
    if answering then
        picker.win, answering.chained = answering.win, true
    elseif vim.api.nvim_get_mode().mode:sub(1, 1) == 'i' and vim.bo.filetype == 'boomer' then
        picker.win = vim.api.nvim_get_current_win()
    end
    local answered = false
    local function answer(item, err)
        if not answered then
            answered = true
            vim.schedule(function()
                local outer = answering
                answering = picker
                local ok, e = pcall(cb, item, err)
                answering = outer
                if picker.win and not picker.chained and latest == picker then
                    resume(picker.win)
                end
                if not ok then
                    error(e, 0)
                end
            end)
        end
    end
    vim.schedule(function()
        if wanted and not wanted() then
            return answer()
        end
        local ok, err = pcall(open, answer)
        if not ok then
            answer(nil, 'UI error: ' .. tostring(err))
        end
    end)
end

-- vim.ui.select through ui_call().
local function ui_select(items, opts, cb, wanted)
    opts.format_item = opts.format_item or function(item)
        return item.label
    end
    ui_call(function(done)
        -- on_choice gets (item, idx); idx must not be taken for an error.
        vim.ui.select(items, opts, function(item)
            done(item)
        end)
    end, cb, wanted)
end

-- vim.ui.input through ui_call(); `secret` reads with inputsecret() instead.
-- inputsecret() returns '' for <Esc> and CTRL-C, so an empty secret is taken
-- as dismissing it.
local function ui_input(opts, cb, wanted, secret)
    ui_call(function(done)
        if not secret then
            return vim.ui.input(opts, done)
        end
        local ok, text = pcall(vim.fn.inputsecret, opts.prompt)
        done(ok and text ~= '' and text or nil)
    end, cb, wanted)
end

-- A chat's picker. Some UIs close without calling back (fzf-lua on <Esc>), so
-- nothing waits on a picker; a newer picker or a session change makes it
-- stale, and a stale answer is dropped.
local function pick(c, items, opts, cb)
    c.picks = (c.picks or 0) + 1
    local token = c.picks
    local function live()
        return c.picks == token and not c.closed and not c.dead
    end
    ui_select(items, opts, function(item, err)
        if live() then
            cb(item, err)
        end
    end, live)
end

-- Preconditions ----------------------------------------------------------------

local function pending(c)
    return c.asking and not c.asking.done and c.asking
end

local no_session = 'No session; use /new or /resume'

-- Why a command with precondition `gate` cannot run now, or nil. Gates:
--   none     always runs
--   session  needs an open session; may run during a turn
--   queue    prompt text: needs a session, or one loading; queued while busy
--   idle     needs an open session with nothing in progress
--   switch   replaces the session: needs nothing in progress; starts a chat
--            if there is none, or restarts an agent that exited
local function blocked(c, gate)
    if gate == 'none' or gate == 'switch' and (not c or c.dead) then
        return nil
    elseif not c then
        return 'Open a conversation with :Boomer first'
    elseif c.dead then
        return 'The agent has exited; :Boomer restarts it'
    elseif gate == 'queue' then
        return not c.loading and not c.session and no_session or nil
    elseif c.loading then
        return 'The conversation is still loading'
    elseif gate == 'session' then
        return not c.session and no_session or nil
    elseif pending(c) then
        return (c.asking.fields and 'A question' or 'A permission request')
            .. ' is waiting; :Boomer shows it again'
    elseif occupied(c) then
        return 'A turn is still active; wait or use /cancel'
    elseif gate == 'idle' then
        return not c.session and no_session or nil
    end
end

-- Warn and return false if the command cannot run.
local function check(c, gate)
    local msg = blocked(c, gate)
    if msg then
        warn(msg, c)
        return false
    end
    return true
end

local function can_send(c, text)
    if not check(c, 'queue') then
        return false
    elseif not text:find('%S') then
        warn('The prompt is empty', c)
        return false
    end
    return true
end

-- Permissions and questions ---------------------------------------------------
--
-- Requests are queued and shown one at a time. A request the agent settled
-- (cancel, turn end) is skipped, also while its picker is open; a late answer
-- to it is ignored. Dismissing the picker denies.
--
-- A question's fields are answered one at a time, with a picker if it has
-- choices, else by typing. Answers are kept on the request, so a question
-- shown again by :Boomer goes on with the field it stopped at. Dismissing a
-- picker or input declines the whole question.

local ask, question

local function live(c, req)
    return not req.done and not c.closed
end

-- Answer `req` with `result` (writing `line`) unless the agent settled it
-- meanwhile, then show the next request. Without a result, only show the next.
local function settle(c, req, result, line)
    if c.asking == req then
        c.asking = nil
    end
    if result ~= nil and live(c, req) then
        req.reply(result)
        c.view:write(line)
    end
    ask(c)
end

-- A picker shown again by :Boomer replaces the last one: a late answer from
-- that is ignored.
local function permit(c, req)
    req.gen = (req.gen or 0) + 1
    local gen = req.gen
    local items = { { label = 'Deny', result = req.deny } }
    vim.list_extend(items, req.choices)
    ui_select(items, { prompt = 'Boomer: ' .. req.title }, function(item, err)
        if req.gen ~= gen then
            return
        elseif err then
            report(c, 'Permission ' .. err)
        end
        item = item or items[1]
        settle(c, req, item.result, 'Permission: ' .. item.label)
    end, function()
        return live(c, req) and req.gen == gen
    end)
end

-- Why `n` (a value, length or count) is out of the field's range, or nil.
local function out_of_range(field, n)
    if field.min and n < field.min then
        return 'at least ' .. field.min
    elseif field.max and n > field.max then
        return 'at most ' .. field.max
    end
end

-- A typed answer as the field's value; nil and why if it is invalid.
local function parse(field, text)
    if field.input == 'number' or field.input == 'integer' then
        local n = tonumber(text)
        -- JSON has no NaN or infinity.
        if n and (n ~= n or n == math.huge or n == -math.huge) then
            n = nil
        end
        if not n or field.input == 'integer' and n % 1 ~= 0 then
            return nil,
                ('Not %s: %s'):format(field.input == 'integer' and 'an integer' or 'a number', text)
        end
        local why = out_of_range(field, n)
        return not why and n or nil, why and ('The answer must be %s'):format(why)
    end
    local why = out_of_range(field, vim.fn.strchars(text))
    return not why and text or nil, why and ('The answer must have %s characters'):format(why)
end

-- Picker label of a choice: with its description, and marked if it is the
-- field's default.
local function choice_label(field, choice)
    return choice.label
        .. (choice.desc and (': ' .. choice.desc) or '')
        .. (
            field.default ~= nil
                and vim.deep_equal(field.default, choice.value)
                and ' (default)'
            or ''
        )
end

-- Show question `req` from the field at `req.at`; once all are answered,
-- reply with their values.
function question(c, req)
    req.values, req.shown, req.at = req.values or {}, req.shown or {}, req.at or 1
    req.gen = (req.gen or 0) + 1
    local gen = req.gen
    local field = req.fields[req.at]
    if not field then
        local lines = {}
        for _, f in ipairs(req.fields) do
            lines[#lines + 1] = ('Answer: %s: %s'):format(f.label, req.shown[f.id] or '(skipped)')
        end
        return settle(c, req, req.submit(req.values), table.concat(lines, '\n'))
    end
    local function wanted()
        return live(c, req) and req.gen == gen
    end
    -- Run fn(answer) for a picker's or input's answer, unless a newer one
    -- shows the question; a dismissed one declines it.
    local function handle(fn)
        return function(answer, err)
            if req.gen ~= gen then
                return
            elseif err then
                report(c, 'Question ' .. err)
            end
            if not live(c, req) then
                return settle(c, req)
            elseif answer == nil then
                return settle(c, req, req.deny, 'Answer: declined')
            end
            fn(answer)
        end
    end
    -- Store the field's value (nil skips it) and go on with the next field.
    local function answered(value, shown)
        req.values[field.id], req.shown[field.id] = value, shown
        req.at, req.marks, req.typed, req.draft = req.at + 1, nil, nil, nil
        question(c, req)
    end
    -- Ask the field again after warning why.
    local function again(why)
        warn(why, c)
        question(c, req)
    end
    local prompt = 'Boomer: ' .. field.prompt
    local function typed()
        local default = req.draft
            or (field.default ~= nil and not field.secret and tostring(field.default) or nil)
        ui_input(
            { prompt = prompt .. ' ', default = default },
            handle(function(text)
                if text == '' then
                    if field.optional then
                        return answered(nil, nil)
                    end
                    return again('An answer is required')
                end
                local value, why = parse(field, text)
                if value == nil then
                    req.draft = text
                    return again(why)
                end
                answered(value, field.secret and '(hidden)' or text)
            end),
            wanted,
            field.secret
        )
    end
    if not field.choices then
        return typed()
    end
    local items = {}
    if field.multi then
        if not req.marks then
            req.marks = {}
            for i, choice in ipairs(field.choices) do
                req.marks[i] = type(field.default) == 'table'
                    and vim.list_contains(field.default, choice.value)
            end
        end
        for i, choice in ipairs(field.choices) do
            items[i] = {
                label = (req.marks[i] and '[x] ' or '[ ] ') .. choice_label(field, choice),
                index = i,
            }
        end
        if field.other then
            items[#items + 1] = {
                label = req.typed and ('[x] Other: ' .. req.typed) or '[ ] Other (type an answer)',
                other = true,
            }
        end
        items[#items + 1] = { label = 'Done', done = true }
        return ui_select(
            items,
            { prompt = prompt },
            handle(function(item)
                if item.other then
                    -- An empty answer unmarks it.
                    return ui_input(
                        { prompt = prompt .. ' ', default = req.typed },
                        handle(function(text)
                            req.typed = text ~= '' and text or nil
                            question(c, req)
                        end),
                        wanted
                    )
                elseif not item.done then
                    req.marks[item.index] = not req.marks[item.index]
                    return question(c, req)
                end
                local values, labels = {}, {}
                for i, choice in ipairs(field.choices) do
                    if req.marks[i] then
                        values[#values + 1], labels[#labels + 1] = choice.value, choice.label
                    end
                end
                if req.typed then
                    values[#values + 1], labels[#labels + 1] = req.typed, req.typed
                end
                if #values == 0 and field.optional then
                    return answered(nil, nil)
                end
                local why = out_of_range(field, #values) or (#values == 0 and 'at least 1' or nil)
                if why then
                    return again(('Choose %s'):format(why))
                end
                answered(values, table.concat(labels, ', '))
            end),
            wanted
        )
    end
    for i, choice in ipairs(field.choices) do
        items[i] = { label = choice_label(field, choice), choice = choice }
    end
    if field.other then
        items[#items + 1] = { label = 'Other (type an answer)', other = true }
    end
    if field.optional then
        items[#items + 1] = { label = 'Skip', skip = true }
    end
    ui_select(
        items,
        { prompt = prompt },
        handle(function(item)
            if item.other then
                return typed()
            elseif item.skip then
                return answered(nil, nil)
            end
            answered(item.choice.value, item.choice.label)
        end),
        wanted
    )
end

local function show(c, req)
    if req.fields then
        question(c, req)
    else
        permit(c, req)
    end
end

-- Show the next queued request unless one is already shown.
function ask(c)
    if c.closed or pending(c) then
        return
    end
    c.asking = nil
    local req = table.remove(c.requests, 1)
    if not req then
        return
    elseif req.done then
        return ask(c)
    end
    c.asking = req
    if req.diffs then
        c.view:diff(req.diffs)
    end
    local lines = { (req.fields and 'Question: ' or 'Permission: ') .. req.title }
    vim.list_extend(lines, req.details)
    c.view:write(table.concat(lines, '\n'))
    show(c, req)
end

-- Turns -----------------------------------------------------------------------

local drain

-- Run one agent turn; start(cb) issues it. `done` labels a completed turn
-- (default "completed"); other results are the agent's (e.g. "cancelled").
-- A finished turn sends the next queued prompt; a failed one returns the
-- queue to the draft.
local function turn(c, start, done)
    c.busy = true
    set_state(c, 'running')
    local buf = c.view.buf
    start(function(err, result)
        c.busy, c.cancelling = false, false
        if result == nil or result == 'completed' then
            result = done or 'completed'
        end
        if err then
            report(c, err.message)
            restore(c)
        else
            c.view:write('[' .. result .. ']')
        end
        if not c.dead then
            set_state(c, 'ready')
        end
        vim.schedule(function()
            vim.api.nvim_exec_autocmds('User', {
                pattern = 'BoomerTurnDone',
                modeline = false,
                data = {
                    buf = buf,
                    result = not err and result or nil,
                    error = err and err.message,
                },
            })
        end)
        if not err then
            drain(c)
        end
    end)
end

-- Each user message gets a unique ID, so each starts its own block in the
-- view.
local echo_id = 0

-- Show a prompt or command line as the user's message.
local function echo(c, line)
    echo_id = echo_id + 1
    c.view:message('user', line, 'boomer-echo-' .. echo_id)
end

-- Send text as a prompt, shown as `line`.
local function send(c, text, line)
    echo(c, line)
    turn(c, function(cb)
        c.client:prompt(text, cb)
    end)
end

-- Whether a queued prompt waits for the agent's answer to steering it.
local function steering(c)
    for _, e in ipairs(c.prompts) do
        if e.steering then
            return true
        end
    end
    return false
end

-- Send the next queued prompt if the session is ready for it. Prompts being
-- steered into the turn come first, and hold the queue until the agent has
-- answered for all of them, so none can join a later turn.
function drain(c)
    if c.busy or c.loading or c.dead or c.closed or not c.session then
        return
    elseif steering(c) then
        return
    end
    local e = table.remove(c.prompts, 1)
    if e then
        sync_queue(c)
        send(c, e.text, e.line)
    end
end

-- Ask the agent to stop the running turn; the turn ends once it has.
local function interrupt(c)
    if c.cancelling then
        return
    end
    c.cancelling = true
    set_state(c, 'cancelling')
    c.client:cancel(function(err)
        c.cancelling = false
        report(c, 'cancel failed: ' .. err.message)
        set_state(c, 'running')
    end)
end

-- Index of the first queued prompt not steered into a turn: steered prompts
-- keep the order they were sent in, ahead of the others.
local function head(c)
    local i = 1
    while c.prompts[i] and c.prompts[i].steered do
        i = i + 1
    end
    return i
end

-- Steer queued prompt `e`, at head(), into the running turn; it is shown as
-- sent once the agent has taken it. If no turn could take it, or the agent
-- refused it (with a warning), it stays queued ahead of the prompts queued
-- before it. If steering failed otherwise (with a warning: it may still have
-- reached the agent) or the queue was restored meanwhile, it goes into the
-- draft, in queue order once all steers are answered. If the agent cannot
-- steer now, it goes last in the queue.
local function hurry(c, e)
    local client = c.client
    e.steering, e.steered = true, true
    local steered = client:steer(e.text, function(err, joined)
        if c.closed or c.dead or c.client ~= client then
            return
        end
        e.steering = nil
        if err and err.remote and not e.restored then
            warn(
                'The agent did not add the prompt to the running turn ('
                    .. err.message
                    .. '); it is sent next',
                c
            )
        elseif err then
            warn('Could not add the prompt to the running turn: ' .. err.message, c)
            e.restored = true
        elseif joined then
            for i, q in ipairs(c.prompts) do
                if q == e then
                    table.remove(c.prompts, i)
                    break
                end
            end
            echo(c, e.line)
        end
        if not steering(c) then
            local parts, kept = {}, {}
            for _, q in ipairs(c.prompts) do
                if q.restored then
                    table.insert(parts, q.draft or q.line)
                else
                    table.insert(kept, q)
                end
            end
            c.prompts = kept
            unshift(c.view, table.concat(parts, '\n\n'))
        end
        sync_queue(c)
        drain(c)
    end)
    if not steered then
        e.steering, e.steered = nil, nil
        table.remove(c.prompts, head(c))
        table.insert(c.prompts, e)
    end
end

-- Send prompt `e` now, or queue it while a turn runs or the session loads
-- (callers check the `queue` gate). `e.line` is shown as the user's message.
-- Unless `queue`, it is added to the running turn instead if the agent can
-- (see hurry); agent commands are always queued.
---@param e boomer.Queued
local function submit(c, e, queue)
    if not occupied(c) then
        return send(c, e.text, e.line)
    end
    local steer = not queue and c.busy and not c.cancelling and not e.command and c.client.steer
    table.insert(c.prompts, steer and head(c) or #c.prompts + 1, e)
    if steer then
        hurry(c, e)
    end
    sync_queue(c)
    drain(c)
end

-- Send `/name args` to the agent as prompt text (an agent command), like
-- submit().
local function send_command(c, name, args)
    local line = command_line(name, args)
    submit(c, { text = line, line = line, command = true })
end

-- Commands --------------------------------------------------------------------

local function unknown(name)
    return warn(
        ('Unknown command /%s; use /help, or start with // to send it as text'):format(name)
    )
end

-- Warn and return true if `args` were given to a builtin that takes none
-- (one without a `hint`).
local function extra_args(item, args)
    if item.source == 'builtin' and not item.spec.hint and args ~= '' then
        warn(('/%s takes no arguments'):format(item.name))
        return true
    end
    return false
end

-- Context passed to user `run` commands (see :help boomer-user-commands);
-- `queue` makes send() queue its prompt (see submit). Once the session (and
-- so the view) is replaced, send() and write() do nothing.
local function context(args, queue)
    local c = chat
    local view = c and c.view
    return {
        args = args,
        buf = view and view.buf,
        status = M.status(),
        send = function(text)
            if current(c, view) and can_send(c, text) then
                submit(c, { text = text, line = text }, queue)
                return true
            end
        end,
        write = function(text)
            if current(c, view) then
                c.view:write(text)
            end
        end,
    }
end

-- Run a slash command: a builtin (M[name]), an agent command (sent as text)
-- or a user command (`run` or a `prompt` template). Returns true if it ran,
-- was sent or was queued. `queue` queues a prompt it makes (see submit).
local function run_command(c, name, args, queue)
    local item = commands.find(config.options.commands, c and c.agent_commands or {}, name)
    if not item then
        return unknown(name)
    elseif extra_args(item, args) then
        return
    elseif item.source == 'builtin' then
        return M[name](args ~= '' and args or nil)
    end
    local line = command_line(name, args)
    local spec = item.spec
    if item.source == 'user' and spec.run then
        if c then
            echo(c, line)
        end
        local ok, err = pcall(spec.run, args, context(args, queue))
        if not ok then
            return warn('/' .. name .. ': ' .. tostring(err))
        end
        return true
    elseif not check(c, 'queue') then
        return
    end
    local text = item.source == 'user' and commands.expand(spec, args) or line
    if not text:find('%S') then
        return warn('/' .. name .. ' produced an empty prompt')
    end
    submit(c, { text = text, line = line, command = item.source == 'agent' }, queue)
    return true
end

-- Submit a draft typed in the prompt; one that cannot be submitted now goes
-- back into the draft, after a warning saying why. A blank draft is ignored.
-- `queue` queues a prompt rather than steering it (see submit).
local function enter(c, view, text, queue)
    if not text:find('%S') then
        return unshift(view, text)
    end
    local cmd = commands.parse(text)
    local ok
    if cmd and cmd.name then
        ok = run_command(c, cmd.name, cmd.args, queue)
    elseif can_send(c, cmd and cmd.text or text) then
        submit(c, { text = cmd and cmd.text or text, line = text }, queue)
        ok = true
    end
    if not ok then
        unshift(view, text)
    end
end

-- Cancel the running turn and return the queued prompts to the draft, also
-- when no turn runs yet (queued while the session loads). `line` is echoed
-- first if there is something to cancel.
local function cancel(c, line)
    if not c or #c.prompts == 0 and not c.busy then
        return warn('Nothing to cancel', c)
    end
    if line then
        echo(c, line)
    end
    restore(c)
    if c.busy then
        interrupt(c)
    end
    return true
end

-- Chat buffer -------------------------------------------------------------------

local next_mode

local function attach(c, view)
    local buf = view.buf
    -- <CR> takes the draft itself, so Neovim never commits it: every user
    -- message is written when it is sent.
    vim.keymap.set('i', '<CR>', function()
        if vim.fn.pumvisible() == 1 and vim.fn.complete_info({ 'selected' }).selected ~= -1 then
            vim.api.nvim_feedkeys(vim.keycode('<C-y>'), 'n', false)
            return
        end
        local text = view:draft()
        if not text:find('%S') then
            return
        end
        view:set_draft('')
        enter(c, view, text)
    end, { buffer = buf, desc = 'Submit Boomer prompt' })
    -- i_CTRL-R puts a linewise register above the cursor line, ahead of the
    -- text typed: insert its lines at the cursor instead, as if typed.
    vim.keymap.set('i', '<C-R>', function()
        local ok, reg = pcall(vim.fn.getcharstr)
        local literal = ok and reg:match('^[\15\16\18]$') and reg or ''
        if literal ~= '' then
            ok, reg = pcall(vim.fn.getcharstr)
        end
        if not ok then
            return
        end
        if reg:match('^[%w"*+]$') and vim.fn.getregtype(reg) == 'V' then
            local lines = vim.fn.getreg(reg, 1, true)
            lines[#lines + 1] = ''
            vim.api.nvim_put(lines, 'c', false, true)
        else
            vim.api.nvim_feedkeys(vim.keycode('<C-R>') .. literal .. reg, 'ni', false)
        end
    end, { buffer = buf, desc = 'Insert register at the cursor' })
    -- Keys such as <C-j> and <kEnter> commit the draft without the mapping.
    vim.fn.prompt_setcallback(buf, function(text)
        view:uncommit(text)
        vim.schedule(function()
            if view:valid() then
                enter(c, view, text)
            end
        end)
    end)
    vim.fn.prompt_setinterrupt(buf, function()
        cancel(c)
    end)
    vim.keymap.set('n', '<C-c>', function()
        cancel(c)
    end, { buffer = buf, desc = 'Cancel Boomer turn' })
    -- Queue the draft rather than steering it into the running turn.
    vim.keymap.set('n', '<S-CR>', function()
        local text = view:draft()
        if text:find('%S') then
            view:set_draft('')
            enter(c, view, text, true)
        end
    end, { buffer = buf, desc = 'Queue Boomer prompt' })
    -- Agents' own UIs switch modes with <S-Tab>. The completion menu keeps it;
    -- the change waits for the expr mapping's textlock to end.
    vim.keymap.set({ 'i', 'n', 'x' }, '<S-Tab>', function()
        if vim.fn.pumvisible() == 1 then
            return '<C-p>'
        end
        vim.schedule(next_mode)
        return ''
    end, { buffer = buf, expr = true, desc = 'Next Boomer mode' })
    -- Slash commands complete with <C-x><C-o>, and through 'complete' with
    -- <C-n> and 'autocomplete' (the omnifunc declines outside a command).
    vim.bo[buf].omnifunc = "v:lua.require'boomer'.omnifunc"
    vim.bo[buf].complete = 'o,' .. vim.go.complete
    -- :bd only unloads; wipe so no dead chat buffer lingers (deleting inside
    -- BufUnload is E937, hence the schedule).
    vim.api.nvim_create_autocmd('BufUnload', {
        group = group,
        buffer = buf,
        once = true,
        callback = function()
            if c.view == view and not c.closed then
                close(c)
            end
            vim.schedule(function()
                if vim.api.nvim_buf_is_valid(buf) then
                    vim.api.nvim_buf_delete(buf, { force = true })
                end
            end)
        end,
    })
end

-- A fresh buffer for the chat, with `draft` carried over from the last one.
local function new_view(c, draft)
    c.view = require('boomer.view').new({
        winbar = config.options.winbar ~= false and "%{%v:lua.require'boomer'.winbar()%}",
        labels = { user = config.options.labels.prompt, agent = c.opts.label },
        signs = config.options.signs
            and { user = config.options.signs.prompt, agent = config.options.signs.agent },
        window = config.options.window,
        cwd = c.cwd,
        diff_lines = config.options.diff_lines,
    })
    attach(c, c.view)
    unshift(c.view, draft or '')
    status_mod.changed(c)
end

-- Show the chat's buffer in `wins` (replacing another buffer), or open it.
local function place(c, wins)
    for _, win in ipairs(wins or {}) do
        vim.api.nvim_win_set_buf(win, c.view.buf)
    end
    if not wins or #wins == 0 then
        c.view:open()
    end
end

-- Sessions ----------------------------------------------------------------------

-- Status fields that belong to a session, cleared when another one opens.
local session_fields = {
    session = vim.NIL,
    title = vim.NIL,
    model = vim.NIL,
    effort = vim.NIL,
    mode = vim.NIL,
    permissions = vim.NIL,
    context = vim.NIL,
    tokens = vim.NIL,
    cost = vim.NIL,
}

-- A session title on one line; nil if it is blank.
local function one_line(title)
    if type(title) == 'string' and title:find('%S') then
        return (title:gsub('[\r\n]+', ' '))
    end
end

-- The open session as /resume names it: its title (reported, or listed by
-- /resume), or its ID.
local function session_name(c)
    local title = c.state.title
    for _, s in ipairs(not title and c.sessions or {}) do
        if s.id == c.session then
            title = s.title
        end
    end
    return one_line(title) or c.session
end

-- Open a session (a new one when id is nil) for working directory `cwd`
-- (default: the chat's) in the chat's current view. Once it is ready, a
-- pending c.announce ('agent' or 'session', set by the command that switched)
-- is confirmed in the transcript.
local function load(c, id, cwd)
    c.loading, c.session, c.agent_commands = true, nil, {}
    -- Pickers for the previous session are now stale.
    c.picks = (c.picks or 0) + 1
    c.cwd = cwd or c.cwd
    c.view.cwd = c.cwd
    update(c, vim.tbl_extend('force', session_fields, { cwd = c.cwd }))
    set_state(c, id and 'loading' or 'starting')
    local function done(err)
        if c.dead or c.closed then
            return
        end
        local announce = c.announce
        c.loading, c.announce = false, nil
        if err then
            report(c, err.message)
            set_state(c, 'no session')
            restore(c)
            return
        end
        c.session = c.client.session
        update(c, { session = c.session, state = 'ready' })
        if announce == 'agent' then
            c.view:write('[Agent: ' .. c.opts.name .. ']')
        elseif announce == 'session' then
            c.view:write('[Session: ' .. (id and session_name(c) or 'new') .. ']')
        end
        drain(c)
    end
    if id then
        c.client:load_session(id, c.cwd, done)
    else
        c.client:new_session(c.cwd, done)
    end
end

-- Swap a fresh buffer, with the draft, into the chat's windows and wipe the
-- old one. The client stays; only its current session changes, to session
-- `id` (a new one when nil) for working directory `cwd`.
local function switch(c, id, cwd)
    local old = c.view
    new_view(c, old:draft())
    place(c, vim.fn.win_findbuf(old.buf))
    vim.api.nvim_buf_delete(old.buf, { force = true })
    c.announce = 'session'
    load(c, id, cwd)
end

-- Focus the chat and confirm that what a command selects, `what`, is already
-- active.
local function already(c, line, what)
    echo(c, line)
    c.view:open()
    c.view:write('[' .. what .. ' (current)]')
end

-- The directory of session `id` in chat `c`'s last listing, if it is there.
local function listed_cwd(c, id)
    for _, s in ipairs(c and c.sessions or {}) do
        if s.id == id then
            return s.cwd
        end
    end
end

-- The last item of the /resume picker: list the sessions of every directory.
local all_dirs = {}

-- A session's directory for its label, shortened with ~.
local function dir_label(dir)
    return vim.fn.fnamemodify(vim.fs.normalize(dir), ':~')
end

-- Pick a saved session for Neovim's current working directory, or, through
-- its last item, for any directory. fresh: the chat has no session yet, so
-- dismissing the picker starts a new session. A picker that closes silently
-- leaves it without one; /new and /resume still work.
local function choose(c, fresh)
    -- Read once: listing and loading agree even after a :cd meanwhile. A fresh
    -- chat uses the directory its command ran in, before the agent started.
    local cwd = fresh and c.cwd or config.cwd()
    local function dismiss(msg)
        if msg then
            warn(msg, c)
        end
        if fresh then
            load(c, nil, cwd)
        end
    end
    local view, shown = c.view, false
    -- filter: the directory to list, or nil for all of them. Each listing
    -- takes a picker generation, so a newer picker, listing or session drops
    -- its answer.
    local function list(filter)
        c.picks = (c.picks or 0) + 1
        local token = c.picks
        c.client:list_sessions(filter, function(err, items)
            if c.dead or not current(c, view) or c.picks ~= token then
                return
            elseif err then
                return dismiss(err.message)
            elseif #items == 0 and not filter then
                return dismiss('No saved sessions')
            end
            c.sessions = items
            if fresh and not shown then
                c.loading = false
                set_state(c, 'no session')
                restore(c)
            end
            shown = true
            local choices = items
            if filter then
                choices = vim.list_extend({}, items)
                choices[#choices + 1] = all_dirs
            end
            pick(c, choices, {
                prompt = ('Boomer sessions (%s | %s%s):'):format(
                    c.opts.name,
                    filter or 'all directories',
                    #items == 0 and ', none saved' or ''
                ),
                format_item = function(item)
                    if item == all_dirs then
                        return 'All directories…'
                    end
                    return (one_line(item.title) or item.id)
                        .. (item.updated and (' | ' .. item.updated) or '')
                        .. (not filter and item.cwd and (' | ' .. dir_label(item.cwd)) or '')
                        .. (item.id == c.session and ' [current]' or '')
                end,
            }, function(item, e)
                if not item then
                    return dismiss(e)
                elseif item == all_dirs then
                    return list(nil)
                end
                local dir = filter or item.cwd or cwd
                if fresh then
                    load(c, item.id, dir)
                elseif item.id == c.session then
                    already(c, command_line('resume', item.id), 'Session: ' .. session_name(c))
                elseif check(c, 'switch') then
                    switch(c, item.id, dir)
                end
            end)
        end)
    end
    list(cwd)
end

-- Start a chat. o.agent: profile name; o.pick: choose a saved session; o.id:
-- load that session, in directory o.cwd (default: Neovim's); o.wins: windows
-- to show it in; o.draft: initial draft; o.announce: confirm it once ready
-- (see load()).
local function start(o)
    local profile, perr = config.resolve(o.agent)
    if not profile then
        warn(perr)
        return
    end
    last_agent, agent_picks = profile.name, agent_picks + 1
    ---@type boomer.Chat
    local c = {
        opts = profile,
        cwd = profile.cwd,
        requests = {},
        prompts = {},
        loading = true,
        announce = o.announce,
        agent_commands = {},
        state = { agent = profile.name, protocol = profile.protocol, cwd = profile.cwd },
    }
    chat = c
    new_view(c, o.draft)
    set_state(c, 'starting')
    place(c, o.wins)
    ---@type boomer.Callbacks
    local on = {
        text = function(role, text, id)
            c.view:message(role, text, id)
        end,
        tool = function(title)
            c.view:write('[Tool: ' .. title .. ']')
        end,
        diff = function(diffs)
            c.view:diff(diffs)
        end,
        error = function(msg)
            report(c, msg)
        end,
        permission = function(req)
            c.requests[#c.requests + 1] = req
            ask(c)
        end,
        -- The request shown may be gone: show the next one.
        settled = function()
            ask(c)
        end,
        exit = function(msg)
            fail(c, msg)
        end,
        status = function(fields)
            if not c.closed then
                update(c, fields)
            end
        end,
        commands = function(list)
            c.agent_commands = {}
            for _, cmd in ipairs(list) do
                c.agent_commands[cmd.name] = cmd
            end
        end,
    }
    local client, err = require(config.protocols[profile.protocol]).start(profile, on, function(e)
        if c.dead or c.closed then
            return
        elseif e then
            fail(c, e.message)
        elseif o.pick then
            choose(c, true)
        else
            load(c, o.id, o.cwd)
        end
    end)
    c.client = client
    if not client then
        fail(c, err)
    end
end

-- Start a chat in place of `c`, in its windows and with its draft; or the
-- first one.
local function restart(c, o)
    if not c then
        start(o)
        return
    end
    local old = c.view.buf
    o.wins, o.draft = vim.fn.win_findbuf(old), c.view:draft()
    close(c)
    start(o)
    vim.api.nvim_buf_delete(old, { force = true })
end

-- Picker options for agent profile names, marking `active`.
local function agent_picker(active)
    return {
        prompt = 'Boomer agent:',
        format_item = function(n)
            return ('%s (%s)%s'):format(
                n,
                config.options.agents[n].protocol,
                n == active and ' [current]' or ''
            )
        end,
    }
end

local no_agent = 'No agent is installed; see :help boomer-agents'

-- The agent to (re)start in place of chat `c`: its own; without a chat, the
-- `agent` option, the agent last started or the only one installed. Else
-- returns nil after warning that none is installed, or nil, true while the
-- user picks one; the choice is then remembered and retry() runs, unless the
-- picker went stale (see agent_picks).
---@param c? boomer.Chat
---@param retry fun()
---@return string?, boolean?
local function agent_for(c, retry)
    local name = c and c.opts.name or config.options.agent or last_agent
    if name then
        return name
    end
    local names = config.installed_agent_names()
    if #names == 1 then
        return names[1]
    elseif #names == 0 then
        return warn(no_agent)
    end
    agent_picks = agent_picks + 1
    local token = agent_picks
    local function live()
        return agent_picks == token
    end
    ui_select(names, agent_picker(), function(choice)
        if choice and live() then
            last_agent = choice
            retry()
        end
    end, live)
    return nil, true
end

-- Start the agent in place of the chat, which is missing or has exited,
-- with start() options `o` (but the agent, see agent_for()). Returns true
-- once started; nil if no agent is installed, or nil, true while the agent
-- is picked (then retry() runs).
---@param o table
---@param retry fun()
---@return true?, boolean?
local function revive(o, retry)
    local name, picking = agent_for(chat, retry)
    if not name then
        return nil, picking
    end
    o.agent = name
    restart(chat, o)
    return true
end

-- The chat, started if there is none or restarted if its agent exited; nil
-- if it could not start, or nil, true while the agent is picked (see
-- revive()).
---@param retry fun()
---@return boomer.Chat?, boolean?
local function ensure(retry)
    if not chat or chat.dead then
        local ok, picking = revive({}, retry)
        if not ok then
            return nil, picking
        end
    end
    return chat
end

-- Public API (see :help boomer-api) --------------------------------------------
--
-- Command functions return true when they ran (or started running), and nil
-- after warning otherwise. One that runs shows its line as the user's
-- message, then its result; /new, /resume and /agent write their result in
-- the new buffer once it is ready.

-- Open or focus the chat, starting one if needed, or restarting an agent that
-- exited; shows a permission request again if its picker was closed without
-- an answer. Returns the chat buffer; nil if no chat could start, or nil, true
-- while the agent to start is picked (then retry() runs).
---@param retry fun()
---@return integer?, boolean?
local function open(retry)
    local c, picking = ensure(retry)
    if not c then
        return nil, picking
    end
    c.view:open()
    local req = pending(c)
    if req then
        show(c, req)
    else
        insert(vim.api.nvim_get_current_win())
    end
    return c.view.buf
end

-- See open(); returns the chat buffer, nil while the agent to start is picked.
---@return integer?
function M.open()
    return (open(M.open))
end

-- Hide the chat's windows if it is shown (the session keeps running), else
-- open() it. Returns the chat buffer once shown, nil once hidden.
---@return integer?
function M.toggle()
    local c = chat
    if not (c and not c.closed and c.view:visible()) then
        return M.open()
    end
    if vim.api.nvim_get_current_buf() == c.view.buf then
        vim.cmd.stopinsert()
    end
    c.view:hide()
    return nil
end

-- Settings ----------------------------------------------------------------------
--
-- /model, /effort, /mode and /permissions change the setting at once, also
-- during a turn (Codex applies it from its next turn). Without such a setting,
-- the line goes to the agent's own command of that name, if it has one. An
-- agent's own /permissions always wins: Copilot's presets (allow-all, ...)
-- say more than its on/off permissions option.

local nouns =
    { model = 'model', effort = 'reasoning effort', mode = 'mode', permissions = 'permissions' }

-- The session's setting for command `name`, if it has choices.
local function setting_of(c, name)
    local s = util.find(c.client:settings(), util.categories[name])
    return s and #s.choices > 0 and s or nil
end

-- The agent's own command that handles setting command `name`, if any.
local function agent_setting(c, name)
    local cmd = c.agent_commands[name]
    if cmd and (name == 'permissions' or not setting_of(c, name)) then
        return cmd
    end
end

-- Show `/{name} {choice}` and change the setting.
local function apply(c, name, setting, choice)
    echo(c, command_line(name, util.argument(choice)))
    local view = c.view
    c.client:configure(setting.id, choice.value, function(err)
        if c.dead or not current(c, view) then
            return
        elseif err then
            report(c, err.message)
        else
            c.view:write('[Setting: ' .. name .. ' = ' .. choice.label .. ']')
        end
    end)
end

-- A picker callback for chat `c`: reports a UI error, and runs fn(choice)
-- for a choice made while the session is still open.
local function on_choice(c, fn)
    return function(choice, err)
        if err then
            report(c, err)
        elseif choice and check(c, 'session') then
            fn(choice)
        end
    end
end

-- Set the setting of command `name` to `value`, or pick it.
local function choose_setting(name, value)
    local c = chat
    if not check(c, 'session') then
        return
    end
    local prompt = 'Boomer ' .. nouns[name] .. ':'
    local cmd = agent_setting(c, name)
    if cmd then
        local values = not value and commands.hint_values(cmd.hint) or {}
        if #values == 0 then
            send_command(c, name, value)
            return true
        end
        local chosen = on_choice(c, function(choice)
            send_command(c, name, choice)
        end)
        pick(c, values, { prompt = prompt, format_item = tostring }, chosen)
        return true
    end
    local s = setting_of(c, name)
    if not s then
        return warn('This agent offers no ' .. nouns[name] .. ' setting', c)
    elseif value then
        local choice = util.choice(s, value)
        if not choice then
            return warn('Unknown ' .. nouns[name] .. ': ' .. value, c)
        end
        apply(c, name, s, choice)
        return true
    end
    local function format(item)
        return item.label .. (item.value == s.current and ' [current]' or '')
    end
    local chosen = on_choice(c, function(choice)
        apply(c, name, s, choice)
    end)
    pick(c, s.choices, { prompt = prompt, format_item = format }, chosen)
    return true
end

-- <S-Tab>: switch to the mode after the current one.
function next_mode()
    local c = chat
    if not check(c, 'session') then
        return
    end
    local s = setting_of(c, 'mode')
    if not s then
        return warn('This agent offers no mode setting', c)
    end
    local i = 1
    for j, choice in ipairs(s.choices) do
        if choice.value == s.current then
            i = j
        end
    end
    apply(c, 'mode', s, s.choices[i % #s.choices + 1])
end

-- M.model(), M.effort(), M.mode() and M.permissions(): set the value (an ID
-- or name), or pick it when nil. /mode is the only way out of Copilot's plan
-- mode: the model cannot leave it.
for name in pairs(util.categories) do
    ---@param value? string
    M[name] = function(value)
        return choose_setting(name, value)
    end
end

-- Sessions and agents ------------------------------------------------------------

-- Load session `id`, or pick a saved one.
---@param id? string
function M.resume(id)
    local c = chat
    if not check(c, 'switch') then
        return
    elseif not c or c.dead then
        local ok, picking = revive(
            { pick = not id, id = id, cwd = listed_cwd(c, id), announce = 'session' },
            function()
                M.resume(id)
            end
        )
        return ok or picking
    elseif not id then
        choose(c, false)
    elseif id == c.session then
        already(c, command_line('resume', id), 'Session: ' .. session_name(c))
    else
        switch(c, id, listed_cwd(c, id) or config.cwd())
    end
    return true
end

-- Start a new session with the same agent.
function M.new()
    local c = chat
    if not check(c, 'switch') then
        return
    elseif not c or c.dead then
        local ok, picking = revive({ announce = 'session' }, M.new)
        return ok or picking
    else
        switch(c, nil, config.cwd())
    end
    return true
end

-- Replace the chat with one for another agent profile, in the same windows,
-- or pick the agent.
---@param name? string
function M.agent(name)
    local c = chat
    if not check(c, 'switch') then
        return
    elseif not name then
        local active = c and c.opts.name
        local opts = agent_picker(active)
        local function chosen(choice)
            if choice and chat == c then
                M.agent(choice)
            end
        end
        local names = config.installed_agent_names(active)
        if #names == 0 then
            return warn(no_agent)
        elseif c and not c.dead then
            pick(c, names, opts, chosen)
        else
            ui_select(names, opts, chosen)
        end
        return true
    elseif not config.options.agents[name] then
        return warn('Unknown agent: ' .. name)
    elseif c and c.opts.name == name and not c.dead then
        already(c, command_line('agent', name), 'Agent: ' .. name)
        return true
    end
    restart(c, { agent = name, announce = 'agent' })
    return true
end

-- Write context, token, cost and rate-limit usage into the chat. Agents with
-- rate limits are asked for fresh ones first.
function M.usage()
    local c = chat
    if not check(c, 'session') then
        return
    end
    echo(c, '/usage')
    local view = c.view
    local function write()
        if current(c, view) then
            view:write(table.concat(status_mod.usage(c.state), '\n'))
        end
    end
    if c.client.rate_limits then
        c.client:rate_limits(write)
    else
        write()
    end
    return true
end

-- Compact the conversation natively (as a turn, so only between turns), or
-- through the agent's own command, which also takes focus instructions.
---@param focus? string
function M.compact(focus)
    local c = chat
    if not check(c, 'session') then
        return
    elseif c.client.compact and not focus then
        if not check(c, 'idle') then
            return
        end
        echo(c, '/compact')
        turn(c, function(cb)
            c.client:compact(cb)
        end, 'compacted')
    elseif c.agent_commands.compact then
        send_command(c, 'compact', focus)
    elseif c.client.compact then
        return warn('This agent takes no compaction instructions', c)
    else
        return warn('This agent cannot compact the conversation', c)
    end
    return true
end

-- List the commands in the chat, or open the help without one.
function M.help()
    local c = chat
    local lines =
        commands.help(commands.list(config.options.commands, c and c.agent_commands or {}))
    if c then
        echo(c, '/help')
        c.view:write(table.concat(lines, '\n'))
    elseif not pcall(vim.cmd.help, 'boomer-commands') then
        vim.notify(table.concat(lines, '\n'), vim.log.levels.INFO, { title = 'Boomer' })
    end
    return true
end

-- Cancel the running turn; queued prompts return to the draft (like CTRL-C).
function M.cancel()
    return cancel(chat, '/cancel')
end

-- Stop the agent and wipe the chat buffer.
function M.close()
    agent_picks = agent_picks + 1
    local c = chat
    if c then
        close(c)
        if vim.api.nvim_buf_is_valid(c.view.buf) then
            vim.api.nvim_buf_delete(c.view.buf, { force = true })
        end
    end
    return true
end

-- Lines line1..line2 of a buffer, unsaved edits included, with its name and
-- filetype.
---@param range { buf: integer, line1: integer, line2: integer }
local function capture(range)
    local buf = range.buf
    return {
        name = vim.api.nvim_buf_get_name(buf),
        filetype = vim.bo[buf].filetype,
        line1 = range.line1,
        line2 = range.line2,
        lines = vim.api.nvim_buf_get_lines(buf, range.line1 - 1, range.line2, false),
    }
end

-- Captured lines (see capture()) as a fenced code block headed by their
-- location, relative to `cwd` when inside it; also returns the location.
local function snippet(sel, cwd)
    local name, line1, line2 = sel.name, sel.line1, sel.line2
    local path = name == '' and '[No Name]' or vim.fs.relpath(cwd, name) or name
    local ref = path .. ':' .. line1 .. (line2 ~= line1 and ('-' .. line2) or '')
    local fence = util.fence(sel.lines)
    local block = { ref, fence .. sel.filetype }
    vim.list_extend(block, sel.lines)
    block[#block + 1] = fence
    return table.concat(block, '\n'), ref
end

-- The chat, started (or restarted) if needed and shown without leaving the
-- current window; nil if it could not start, or nil, true while the agent to
-- start is picked (then retry() runs).
local function reveal(retry)
    local win = vim.api.nvim_get_current_win()
    local c, picking = ensure(retry)
    if not c then
        return nil, picking
    end
    chat.view:open(true)
    if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_set_current_win(win)
    end
    return chat
end

-- Send prompt `line` (cmd: its parse) with the captured lines `sel` (see
-- capture()), or add them to the draft without text; see M.run(). Runs again
-- once the agent to start is picked.
local function send_line(line, cmd, sel)
    local function retry()
        send_line(line, cmd, sel)
    end
    if line == '' and not sel then
        local buf, picking = open(retry)
        return buf and true or picking
    end
    local c, picking = reveal(retry)
    if not c then
        return picking
    end
    local block, ref
    if sel then
        block, ref = snippet(sel, c.cwd)
    end
    if line == '' then
        local draft = c.view:draft()
        c.view:set_draft(draft:find('%S') and (draft .. '\n\n' .. block) or block)
        return M.open() and true
    end
    local text = cmd and cmd.text or line
    if not can_send(c, text) then
        return
    end
    if not block then
        submit(c, { text = text, line = line })
    else
        submit(c, {
            text = text .. '\n\n' .. block,
            line = line .. ' [' .. ref .. ']',
            draft = line .. '\n\n' .. block,
        })
    end
    return true
end

-- Run a line typed after :Boomer as if submitted in the chat: `/name args`
-- runs a command, `//text` sends `/text`, other text is sent as a prompt,
-- starting the chat if needed. The current window stays current. An empty
-- line opens the chat. `range` adds lines of a buffer: to the prompt, or to
-- the draft without text. A line that cannot run now only warns.
---@param line? string
---@param range? { buf: integer, line1: integer, line2: integer }
function M.run(line, range)
    line = vim.trim(line or '')
    local cmd = commands.parse(line)
    if range and cmd and cmd.name then
        return warn('A range takes a prompt, not a command', chat)
    elseif range and vim.bo[range.buf].filetype == 'boomer' then
        return warn('Select lines in another buffer', chat)
    elseif cmd and cmd.name then
        return run_command(chat, cmd.name, cmd.args)
    end
    return send_line(line, cmd, range and capture(range))
end

-- A copy of the chat status, with the chat buffer (nil without a chat).
---@return boomer.Status?
function M.status()
    return chat and status_mod.snapshot(chat) or nil
end

-- The status as plain text for a 'statusline' ('' without a chat).
function M.statusline()
    return chat and status_mod.statusline(chat.state) or ''
end

-- 'winbar' expression for chat windows; a function `winbar` option formats it.
function M.winbar()
    -- nvim_eval_statusline() does not set g:statusline_winid.
    local c, win = chat, vim.g.statusline_winid or vim.api.nvim_get_current_win()
    if
        not c
        or not vim.api.nvim_win_is_valid(win)
        or vim.api.nvim_win_get_buf(win) ~= c.view.buf
    then
        return ''
    end
    local fmt = config.options.winbar
    if type(fmt) == 'function' then
        local ok, s = pcall(fmt, M.status())
        return ok and tostring(s or '') or ''
    end
    return status_mod.winbar(c.state)
end

-- Completion ------------------------------------------------------------------

-- Completion items for commands typed in the prompt.
local function command_items(c, base)
    local items = {}
    for _, item in ipairs(commands.list(config.options.commands, c.agent_commands)) do
        local word = '/' .. item.name
        if vim.startswith(word, base) then
            items[#items + 1] = {
                word = word,
                menu = item.hint,
                info = item.desc,
                kind = item.source:sub(1, 1),
            }
        end
    end
    return items
end

-- Values for a command's argument: setting choices, agent names, user
-- `complete` lists, or the choices in an agent command's hint.
local function arg_candidates(name)
    local c = chat
    local item = commands.find(config.options.commands, c and c.agent_commands or {}, name)
    if not item then
        return {}
    end
    local spec = item.spec
    if item.source == 'agent' then
        return commands.hint_values(spec.hint)
    elseif item.source == 'user' then
        if type(spec.complete) == 'function' then
            local ok, list = pcall(spec.complete, c and M.status())
            return ok and type(list) == 'table' and list or {}
        end
        return spec.complete or {}
    elseif name == 'agent' then
        return config.installed_agent_names(c and c.opts.name)
    elseif not util.categories[name] or not c or c.dead or not c.client then
        return {}
    end
    local cmd = agent_setting(c, name)
    local s = not cmd and setting_of(c, name)
    if not s then
        return cmd and commands.hint_values(cmd.hint) or {}
    end
    -- Copilot's mode IDs are URIs; their names are what anyone types. It also
    -- lists some models twice.
    local out, seen = {}, {}
    for _, choice in ipairs(s.choices) do
        local value = util.argument(choice)
        if not seen[value] then
            seen[value] = true
            out[#out + 1] = value
        end
    end
    return out
end

local function prefixed(list, lead)
    return vim.tbl_filter(function(s)
        return vim.startswith(s, lead)
    end, list)
end

-- :Boomer completion: `/command` names, then their arguments. Prompt text
-- completes nothing.
function M.complete(lead, cmdline, pos)
    local before = cmdline:sub(1, pos):gsub('^%s*%S+%s*', '', 1)
    local name = before:match('^/(%S+)%s')
    if name then
        return prefixed(arg_candidates(name), lead)
    elseif before ~= '' and not before:match('^/%S*$') then
        return {}
    end
    local names = vim.tbl_map(function(item)
        return '/' .. item.name
    end, commands.list(config.options.commands, chat and chat.agent_commands or {}))
    return prefixed(names, lead)
end

-- 'omnifunc' for the chat buffer: a command name at the start of the draft,
-- then its argument. Elsewhere it returns -3, which ends <C-x><C-o> quietly
-- and lets 'complete' move on to its other sources.
local completing
function M.omnifunc(findstart, base)
    local c = chat
    if not c or c.view.buf ~= vim.api.nvim_get_current_buf() then
        return findstart == 1 and -3 or {}
    end
    if findstart == 1 then
        local row, col = c.view:row()
        local cursor = vim.api.nvim_win_get_cursor(0)
        if cursor[1] - 1 ~= row then
            return -3
        end
        local text = vim.api.nvim_get_current_line():sub(col + 1, cursor[2])
        if text:match('^/[^%s/]*$') then
            completing = nil
            return col
        end
        local name, arg = text:match('^/([^%s/]+)%s+(%S*)$')
        if name then
            completing = name
            return cursor[2] - #arg
        end
        return -3
    end
    if completing then
        return vim.tbl_map(function(s)
            return { word = s }
        end, prefixed(arg_candidates(completing), base))
    end
    return command_items(c, base)
end

-- Don't block exit: SIGTERM now, the agent's own shutdown does the rest.
vim.api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    callback = function()
        if chat and chat.client then
            chat.client:close(true)
        end
    end,
})

return M
