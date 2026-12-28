-- ACP v1 adapter (Agent Client Protocol: GitHub Copilot via `copilot --acp
-- --stdio`, Gemini CLI, Claude Agent and the other built-in ACP profiles).
--
-- A prompt is one long-lived session/prompt request; session/update
-- notifications stream text, tool calls and status meanwhile. Settings are the
-- agent's session config options (plus legacy session modes and models),
-- changed on the agent immediately. Agents ask questions with form-mode
-- elicitation/create. Prompts join a running turn with _session/steering if
-- the agent offers it. Implements the client interface described in
-- boomer.init.
local adapter = require('boomer.adapter')
local util = require('boomer.util')
local M = {}

---@class boomer.Acp : boomer.Adapter
---@field caps table agentCapabilities from initialize.
---@field steers? boolean The agent advertised _session/steering.
---@field options? table[] The session's configOptions, as last reported.
---@field modes? table Legacy session modes: { currentModeId, availableModes }.
---@field models? table Legacy session models: { currentModelId, availableModels }.
---@field title? string
---@field loading? boolean A session/load is replaying history.
---@field early? table[] session/update params that arrived before session/new returned.
---@field tools table<string, string> Tool call titles by ID, for failure lines.
---@field shown table<string, boolean> Files (tool call ID .. "\0" .. path) whose diff was shown.
local Acp = adapter.class()

local cancelled = { outcome = { outcome = 'cancelled' } }

-- Start the agent and initialize it; cb(err) runs when it is ready. The
-- profile's args are the whole argument list.
---@param profile boomer.Profile
---@param on boomer.Callbacks
---@param cb fun(err: { message: string }?)
---@return boomer.Acp?, string?
function M.start(profile, on, cb)
    local cmd = vim.list_extend({ profile.command }, profile.args)
    local self, err = adapter.spawn(Acp, { on = on, profile = profile }, cmd, true)
    if not self then
        return nil, err
    end
    self.rpc:request('initialize', {
        protocolVersion = 1,
        -- Form elicitation lets agents ask questions (Copilot's ask_user).
        clientCapabilities = { elicitation = { form = vim.empty_dict() } },
        clientInfo = { name = 'boomer', version = '0.1.0' },
    }, function(e, r)
        if not e and r.protocolVersion ~= 1 then
            e = { message = 'unsupported ACP version ' .. tostring(r.protocolVersion) }
        end
        self.caps = not e and r.agentCapabilities or {}
        -- _session/steering, an extension shared by Copilot CLI (1.0.125 or
        -- later), codex-acp and claude-agent-acp.
        local meta = not e and type(r._meta) == 'table' and r._meta or {}
        self.steers = type(meta.steering) == 'table' and meta.steering.supported == true
        cb(e)
    end)
    return self
end

function Acp:reset_turn()
    self.tools, self.shown = {}, {}
end

function Acp:notification(method, params)
    if method ~= 'session/update' then
        return
    elseif params.sessionId == self.session then
        self:update(params.update or {})
    elseif self.early then
        -- Agents may announce a new session (such as its commands) before
        -- session/new returns its ID; open() replays these.
        self.early[#self.early + 1] = params
    end
end

-- Shared by session/new and session/load. A loaded session's history arrives
-- as session/update notifications before session/load returns.
function Acp:open(method, params, cb)
    self.session, self.options, self.modes, self.models = params.sessionId, nil, nil, nil
    self.title = nil
    self.loading = method == 'session/load'
    self.early = not params.sessionId and {} or nil
    self.rpc:request(method, params, function(err, r)
        self.loading = false
        local early = self.early or {}
        self.early = nil
        local id = r and r.sessionId or params.sessionId
        if err or type(id) ~= 'string' then
            self.session = nil
            cb(err or { message = 'missing session ID' })
            return
        end
        -- A loaded session may report its options while replaying history.
        self.session, self.options = id, r.configOptions or self.options
        self.modes = type(r.modes) == 'table' and r.modes or nil
        self.models = type(r.models) == 'table' and r.models or nil
        self:report()
        for _, p in ipairs(early) do
            if p.sessionId == id then
                self:update(p.update or {})
            end
        end
        cb()
    end)
end

-- Profile defaults (model, effort and mode, then raw `options`) apply to new
-- sessions only, one after another. Each is matched against the settings as
-- they are by then, as a model may change the efforts offered. A refused
-- default is reported and the session stays usable.
function Acp:new_session(cwd, cb)
    self:open('session/new', { cwd = cwd, mcpServers = {} }, function(err)
        if err then
            return cb(err)
        end
        local todo = {}
        for _, key in ipairs({ 'model', 'effort', 'mode' }) do
            if self.profile[key] then
                todo[#todo + 1] = { key = key, value = self.profile[key] }
            end
        end
        local raw = vim.tbl_keys(self.profile.options)
        table.sort(raw)
        for _, id in ipairs(raw) do
            todo[#todo + 1] = { id = id, value = self.profile.options[id] }
        end
        local function step(i)
            local t = todo[i]
            if not t then
                return cb()
            end
            local id, value = t.id, t.value
            if t.key then
                local setting = util.find(self:settings(), util.categories[t.key])
                local choice = setting and util.choice(setting, value)
                if not choice then
                    self.on.error(
                        ('default %s: %s is not offered by this agent'):format(t.key, value)
                    )
                    return step(i + 1)
                end
                id, value = setting.id, choice.value
            end
            self:configure(id, value, function(e)
                if e then
                    self.on.error('default ' .. id .. ': ' .. e.message)
                end
                step(i + 1)
            end)
        end
        step(1)
    end)
end

function Acp:load_session(id, cwd, cb)
    if not self.caps.loadSession then
        cb({ message = 'this agent cannot load sessions' })
        return
    end
    self:open('session/load', { cwd = cwd, mcpServers = {}, sessionId = id }, cb)
end

-- Saved sessions for cwd, or for every directory when nil (first page only).
function Acp:list_sessions(cwd, cb)
    if type((self.caps.sessionCapabilities or {}).list) ~= 'table' then
        cb({ message = 'this agent cannot list sessions' })
        return
    end
    self.rpc:request('session/list', { cwd = cwd }, function(err, r)
        if err then
            cb(err)
            return
        end
        local items = {}
        for _, s in ipairs(r.sessions or {}) do
            if type(s) == 'table' and type(s.sessionId) == 'string' then
                items[#items + 1] = {
                    id = s.sessionId,
                    title = tostring(s.title or s.sessionId),
                    cwd = type(s.cwd) == 'string' and s.cwd or nil,
                    -- ISO 8601 shortened to "YYYY-MM-DD HH:MM".
                    updated = type(s.updatedAt) == 'string' and s.updatedAt
                        :sub(1, 16)
                        :gsub('T', ' ') or nil,
                }
            end
        end
        cb(nil, items)
    end)
end

-- Text of a content block; other kinds (images, resources) show as "[type]".
local function content_text(content)
    if type(content) ~= 'table' then
        return ''
    end
    return content.type == 'text' and tostring(content.text or '')
        or ('[' .. tostring(content.type) .. ']')
end

-- The file changes of a tool call (a tool_call, tool_call_update or a
-- permission request's toolCall): its "diff" content, which has whole file
-- texts (no old text for new files), or else Copilot CLI's single-file
-- git-style diff in rawInput.diff, which its permission requests have instead.
---@return boomer.Diff[]
local function tool_diffs(t)
    local list = {}
    for _, c in ipairs(type(t.content) == 'table' and t.content or {}) do
        if
            type(c) == 'table'
            and c.type == 'diff'
            and type(c.path) == 'string'
            and type(c.newText) == 'string'
        then
            local old = type(c.oldText) == 'string' and c.oldText or ''
            list[#list + 1] = {
                from = old ~= '' and c.path or nil,
                to = (c.newText ~= '' or old == '') and c.path or nil,
                text = util.hunks(old, c.newText),
            }
        end
    end
    local raw = type(t.rawInput) == 'table' and t.rawInput or {}
    local at = #list == 0 and type(raw.diff) == 'string' and raw.diff:find('\n@@ ')
    local path = type(raw.fileName) == 'string' and raw.fileName
    if at and path then
        list[1] = {
            from = not raw.diff:find('\n%-%-%- a?/?dev/null\n') and path or nil,
            to = not raw.diff:find('\n%+%+%+ b?/?dev/null\n') and path or nil,
            text = raw.diff:sub(at + 1):gsub('\n+$', '') .. '\n',
        }
    end
    return list
end

-- The diffs of a tool call not shown yet; they count as shown from now on.
-- Agents may send one permission request per file under the same tool call
-- ID, then all files again when it completes, so files are tracked one by one.
---@return boomer.Diff[]?
function Acp:take_diffs(t)
    local function key(d)
        return tostring(t.toolCallId) .. '\0' .. (d.from or d.to)
    end
    local list = util.shown(vim.tbl_filter(function(d)
        return not self.shown[key(d)]
    end, tool_diffs(t)))
    for _, d in ipairs(t.toolCallId ~= nil and list or {}) do
        self.shown[key(d)] = true
    end
    return list
end

-- Handle one session/update for the current session.
function Acp:update(u)
    local kind = u.sessionUpdate
    if kind == 'usage_update' then
        local cost = type(u.cost) == 'table' and u.cost or nil
        self.on.status({
            context = { used = u.used, size = u.size },
            cost = cost and { amount = cost.amount, currency = cost.currency } or nil,
        })
    elseif kind == 'available_commands_update' then
        local list = {}
        for _, c in ipairs(u.availableCommands or {}) do
            if type(c) == 'table' and type(c.name) == 'string' then
                local input = type(c.input) == 'table' and c.input or {}
                list[#list + 1] = {
                    name = c.name,
                    desc = type(c.description) == 'string' and c.description or nil,
                    hint = type(input.hint) == 'string' and input.hint or nil,
                }
            end
        end
        self.on.commands(list)
    elseif kind == 'session_info_update' then
        if type(u.title) == 'string' then
            self.title = u.title
            self:report()
        end
    elseif kind == 'current_mode_update' then
        if self.modes then
            self.modes.currentModeId = u.currentModeId
            self:report()
        end
    elseif kind == 'config_option_update' then
        self.options = u.configOptions
        self:report()
    elseif kind == 'agent_message_chunk' then
        self.on.text('agent', content_text(u.content), u.messageId)
    elseif kind == 'user_message_chunk' and self.loading then
        -- Only replayed history: live user chunks echo what the prompt buffer
        -- already shows.
        self.on.text('user', content_text(u.content), u.messageId)
    elseif self.loading then
        -- Replayed history shows messages only.
        return
    elseif kind == 'tool_call' or kind == 'tool_call_update' then
        if kind == 'tool_call' then
            local title = tostring(u.title or u.kind or 'tool')
            self.tools[u.toolCallId or title] = title
            self.on.tool(title)
        elseif u.status == 'failed' then
            self.on.tool(tostring(u.title or self.tools[u.toolCallId] or 'tool') .. ' | failed')
        end
        -- A failed tool call may still have changed files.
        local diffs = self:take_diffs(u)
        if diffs then
            self.on.diff(diffs)
        end
    end
end

-- Send a prompt. cb(err, status) runs once when session/prompt returns (or
-- the agent exits); status is 'completed' or the agent's stop reason.
function Acp:prompt(text, cb)
    local turn = { cb = cb }
    self.turn = turn
    self.rpc:request(
        'session/prompt',
        { sessionId = self.session, prompt = { { type = 'text', text = text } } },
        function(err, r)
            if self.turn ~= turn then
                return
            end
            local reason = r and r.stopReason
            self:finish(err, (reason == nil or reason == 'end_turn') and 'completed' or reason)
        end,
        false
    )
end

-- Add text to the running turn with _session/steering. With idleBehavior
-- promptRequired, an agent with no turn to take it leaves it to the client to
-- send as a prompt (cb(nil, false)) instead of starting a turn of its own.
function Acp:steer(text, cb)
    if not self.steers or not self.turn then
        return false
    end
    self.rpc:request('_session/steering', {
        sessionId = self.session,
        prompt = { { type = 'text', text = text } },
        _meta = { steering = { idleBehavior = 'promptRequired' } },
    }, function(err, r)
        local outcome = type(r) == 'table' and r.outcome
        if err then
            cb(err)
        elseif outcome == 'promptRequired' then
            cb(nil, false)
        elseif outcome == 'injected' or outcome == 'startedNewTurn' then
            -- startedNewTurn should not follow promptRequired, but the agent
            -- has the prompt either way: never send it again.
            cb(nil, true)
        elseif outcome == 'failed' then
            cb({ message = 'the agent could not take it', remote = true })
        else
            cb({ message = 'unexpected answer: ' .. vim.inspect(outcome) })
        end
    end)
    return true
end

-- The spec requires pending permission requests to be answered as cancelled.
-- session/cancel is a notification, so there is no failure to report; the
-- turn ends when session/prompt returns with stopReason "cancelled".
function Acp:cancel()
    if self.turn then
        self:settle_requests()
        self.rpc:notify('session/cancel', { sessionId = self.session })
    end
end

-- Answer outstanding requests as cancelled (before a cancel, or after the
-- turn ended).
function Acp:settle_requests()
    for _, req in pairs(self.requests) do
        req.reply(req.cancel or cancelled)
    end
end

-- An elicitation/create form as a question (a boomer.Permission with
-- fields), or nil and why. A form without fields asks to allow the request.
-- With `other`, fields with string choices also take a typed answer.
local function form_question(p, other)
    local message = type(p.message) == 'string' and p.message or 'Question'
    local schema = p.requestedSchema
    if type(schema) == 'table' then
        -- ACP's ElicitationSchema defaults `type` to "object" and `properties` to {}.
        schema = vim.tbl_extend('keep', schema, { type = 'object', properties = {} })
    end
    local fields, err = util.form(message, schema)
    if not fields then
        return nil, err
    end
    for _, f in ipairs(fields) do
        f.other = other and f.choices ~= nil and type(f.choices[1].value) == 'string' or nil
    end
    local req = {
        title = message,
        details = {},
        deny = { action = 'decline' },
        cancel = { action = 'cancel' },
    }
    if #fields == 0 then
        req.choices = { { label = 'Allow', result = { action = 'accept' } } }
        return req
    end
    req.fields = fields
    req.submit = function(values)
        return { action = 'accept', content = util.content(fields, values) }
    end
    return req
end

-- Requests agents send us: session/request_permission, and form-mode
-- elicitation/create (we advertise no file system, terminal or URL
-- elicitation capabilities). Requests outside the current session's turn are
-- answered as cancelled.
function Acp:server_request(method, p, reply, id)
    if method == 'elicitation/create' then
        self:elicit(p, reply, id)
    elseif method == 'session/request_permission' then
        self:permission(p, reply, id)
    else
        reply({ code = -32601, message = 'Method not supported: ' .. method })
    end
end

function Acp:elicit(p, reply, id)
    if p.mode ~= 'form' then
        reply({ code = -32602, message = 'Unsupported elicitation mode: ' .. tostring(p.mode) })
        return
    elseif p.sessionId ~= self.session or not self.turn then
        reply(nil, { action = 'cancel' })
        return
    end
    local req, err = form_question(p, self.profile.other_answers)
    if not req then
        self.on.error(err)
        reply({ code = -32602, message = err })
        return
    end
    self:ask(id, req, reply)
end

-- The agent's reject-once option becomes "Deny"; without one, Deny answers
-- cancelled.
function Acp:permission(p, reply, id)
    if p.sessionId ~= self.session or not self.turn then
        reply(nil, cancelled)
        return
    end
    local tool = type(p.toolCall) == 'table' and p.toolCall or {}
    local req = { title = tostring(tool.title or 'Tool call'), details = {}, choices = {} }
    if tool.kind then
        req.details[1] = 'kind: ' .. tostring(tool.kind)
    end
    req.diffs = self:take_diffs(tool)
    for _, o in ipairs(p.options or {}) do
        local result = { outcome = { outcome = 'selected', optionId = o.optionId } }
        if o.kind == 'reject_once' and not req.deny then
            req.deny = result
        else
            req.choices[#req.choices + 1] =
                { label = tostring(o.name or o.optionId), result = result }
        end
    end
    req.deny = req.deny or cancelled
    self:ask(id, req, reply)
end

-- Select options may be grouped; flatten them to "Group / Name" labels.
local function flatten(options, prefix, out)
    for _, o in ipairs(options or {}) do
        if o.options then
            flatten(o.options, prefix .. tostring(o.name or '') .. ' / ', out)
        else
            out[#out + 1] = { label = prefix .. tostring(o.name or o.value), value = o.value }
        end
    end
    return out
end

-- Legacy session modes and models (from the session/new result), as `$mode`
-- and `$model` settings. `item` is the ID key of a list entry, `param` that
-- of the request changing it.
local legacy = {
    {
        id = '$mode',
        label = 'Mode',
        category = 'mode',
        field = 'modes',
        current = 'currentModeId',
        list = 'availableModes',
        item = 'id',
        method = 'session/set_mode',
        param = 'modeId',
    },
    {
        id = '$model',
        label = 'Model',
        category = 'model',
        field = 'models',
        current = 'currentModelId',
        list = 'availableModels',
        item = 'modelId',
        method = 'session/set_model',
        param = 'modelId',
    },
}

-- The session's settings. Legacy session modes and models appear when no
-- config option has their category.
---@return boomer.Setting[]
function Acp:settings()
    local list = {}
    for _, o in ipairs(self.options or {}) do
        local choices = o.type == 'boolean'
                and { { label = 'true', value = true }, { label = 'false', value = false } }
            or flatten(o.options, '', {})
        if #choices > 0 then
            list[#list + 1] = {
                id = o.id,
                label = o.name or o.id,
                category = o.category,
                current = o.currentValue,
                choices = choices,
            }
        end
    end
    for _, l in ipairs(legacy) do
        local state = self[l.field]
        if state and not util.find(list, l.category) and type(state[l.list]) == 'table' then
            local choices = {}
            for _, m in ipairs(state[l.list]) do
                if type(m) == 'table' and m[l.item] ~= nil then
                    choices[#choices + 1] =
                        { label = tostring(m.name or m[l.item]), value = m[l.item] }
                end
            end
            if #choices > 0 then
                list[#list + 1] = {
                    id = l.id,
                    label = l.label,
                    category = l.category,
                    current = state[l.current],
                    choices = choices,
                }
            end
        end
    end
    return list
end

-- Report title, model, effort and mode labels to the chat.
function Acp:report()
    local fields = { title = self.title or vim.NIL }
    local list = self:settings()
    for key, category in pairs(util.categories) do
        local setting = util.find(list, category)
        fields[key] = setting and util.current_label(setting) or vim.NIL
    end
    self.on.status(fields)
end

-- Change a setting on the agent; cb(err) when it answered. A reply for a
-- session that was replaced meanwhile changes nothing.
function Acp:configure(id, value, cb)
    local session = self.session
    for _, l in ipairs(legacy) do
        if id == l.id then
            self.rpc:request(
                l.method,
                { sessionId = self.session, [l.param] = value },
                function(err)
                    local state = self[l.field]
                    if not err and state and self.session == session then
                        state[l.current] = value
                        self:report()
                    end
                    cb(err)
                end
            )
            return
        end
    end
    -- A boolean value is tagged with its type; a value ID is the untagged default.
    self.rpc:request(
        'session/set_config_option',
        {
            sessionId = self.session,
            configId = id,
            type = type(value) == 'boolean' and 'boolean' or nil,
            value = value,
        },
        function(err, r)
            if not err and r.configOptions and self.session == session then
                self.options = r.configOptions
                self:report()
            end
            cb(err)
        end
    )
end

return M
