-- Helpers shared by the adapters and the chat.
--
-- Adapters describe their session settings in one backend-neutral shape, so
-- the chat can list, complete and change them without knowing the protocol.

---@class boomer.Choice
---@field label string Shown to the user; nested ACP groups read "Group / Name".
---@field value any Sent back to the agent (string, or boolean for toggles).

---@class boomer.Setting
---@field id string Adapter-specific ID passed to `client:configure()`.
---@field label string
---@field category? string One of the values of `M.categories`, or another agent-defined one.
---@field current any Current value (matches a choice's `value`).
---@field choices boomer.Choice[]

---A file the agent changes (or asks to change), shown as a unified diff.
---@class boomer.Diff
---@field from? string Path before the change; nil for an added file.
---@field to? string Path after the change; nil for a deleted file.
---@field text string Hunks ("@@" lines and their bodies), without file headers.

local M = {}

-- Setting categories by the name Boomer uses for them. The names on the right
-- are ACP's config option categories; the Codex adapter reports the same ones.
M.categories = {
    model = 'model',
    effort = 'thought_level',
    mode = 'mode',
    permissions = 'permissions',
}

---@param list boomer.Setting[]?
---@param category string
---@return boomer.Setting?
function M.find(list, category)
    for _, s in ipairs(list or {}) do
        if s.category == category then
            return s
        end
    end
end

-- Match what the user typed against choice values first, then labels
-- (case-insensitive; "Two" also matches the grouped label "Family / Two").
---@param setting boomer.Setting
---@param input string
---@return boomer.Choice?
function M.choice(setting, input)
    for _, c in ipairs(setting.choices) do
        if tostring(c.value) == input then
            return c
        end
    end
    local lower = input:lower()
    for _, c in ipairs(setting.choices) do
        local label = c.label:lower()
        if label == lower or label:match(' / (.-)$') == lower then
            return c
        end
    end
end

-- What to type to select `choice` (the argument of /model, /mode, ...):
-- its value, or its label where the value is a URI (Copilot's mode IDs).
---@param choice boomer.Choice
---@return string
function M.argument(choice)
    local value = tostring(choice.value)
    return value:find('://', 1, true) and choice.label:lower() or value
end

-- Display label of the current value (without its group), or the raw value.
---@param setting boomer.Setting
---@return string?
function M.current_label(setting)
    for _, c in ipairs(setting.choices) do
        if c.value == setting.current then
            return (c.label:gsub('^.* / ', ''))
        end
    end
    return setting.current ~= nil and tostring(setting.current) or nil
end

-- Hunks turning the file text `old` into `new`; '' when they are equal.
---@param old string
---@param new string
---@return string
function M.hunks(old, new)
    return vim.text.diff(old, new, { ctxlen = 3 }) --[[@as string]]
end

-- The diffs that show something: an edit without hunks is dropped (added,
-- deleted and moved files are worth a header). nil when none is left.
---@param list boomer.Diff[]
---@return boomer.Diff[]?
function M.shown(list)
    local out = vim.tbl_filter(function(d)
        return d.from ~= d.to or d.text:find('%S') ~= nil
    end, list)
    return #out > 0 and out or nil
end

-- A Markdown code fence that `lines` cannot close: longer than any run of
-- backticks in them, and at least three.
---@param lines string[]
---@return string
function M.fence(lines)
    local ticks = 2
    for _, l in ipairs(lines) do
        for run in l:gmatch('`+') do
            ticks = math.max(ticks, #run)
        end
    end
    return ('`'):rep(ticks + 1)
end

-- Compact token counts: 950, 12.3k, 1.2M. Thresholds are taken after
-- rounding, so 999,999 is 1.0M rather than 1000.0k.
---@param n any
---@return string
function M.tokens(n)
    if type(n) ~= 'number' then
        return '?'
    elseif n >= 999950 then
        return ('%.1fM'):format(n / 1e6)
    elseif n >= 999.5 then
        return ('%.1fk'):format(n / 1e3)
    end
    return tostring(math.floor(n + 0.5))
end

-- Rounded share of the context window in use, or nil if the size is unknown.
---@param ctx { used: number?, size: number? }
---@return integer?
function M.percent(ctx)
    if type(ctx.used) == 'number' and type(ctx.size) == 'number' and ctx.size > 0 then
        return math.floor(ctx.used / ctx.size * 100 + 0.5)
    end
end

-- `v` if it is a string (JSON null is not), else nil.
local function str(v)
    return type(v) == 'string' and v or nil
end

-- Choices of an enum schema: `enum` (labeled by the legacy `enumNames`) or
-- titled `oneOf`/`anyOf` constants (`key`); nil unless all are strings.
local function enum_choices(s, key)
    local choices = {}
    if type(s.enum) == 'table' then
        local names = type(s.enumNames) == 'table' and s.enumNames or {}
        for i, v in ipairs(s.enum) do
            if type(v) ~= 'string' then
                return nil
            end
            choices[i] = { label = str(names[i]) or v, value = v }
        end
    elseif type(s[key]) == 'table' then
        for _, o in ipairs(s[key]) do
            if type(o) ~= 'table' or type(o.const) ~= 'string' then
                return nil
            end
            choices[#choices + 1] = { label = str(o.title) or o.const, value = o.const }
        end
    end
    return #choices > 0 and choices or nil
end

-- A form schema property as a boomer.Field; nil if its type is unsupported.
---@return boomer.Field?
local function form_field(id, s, required)
    if type(s) ~= 'table' then
        return nil
    end
    local label, desc = str(s.title) or id, str(s.description)
    ---@type boomer.Field
    local f = {
        id = id,
        label = label,
        prompt = desc and desc ~= '' and (label .. ': ' .. desc) or label,
        optional = not required,
        default = s.default ~= vim.NIL and s.default or nil,
    }
    local items = type(s.items) == 'table' and s.items or {}
    if s.type == 'string' and (s.enum or s.oneOf) then
        f.choices = enum_choices(s, 'oneOf')
        if not f.choices then
            return nil
        end
    elseif s.type == 'string' then
        f.min, f.max = tonumber(s.minLength), tonumber(s.maxLength)
    elseif s.type == 'number' or s.type == 'integer' then
        f.input, f.min, f.max = s.type, tonumber(s.minimum), tonumber(s.maximum)
    elseif s.type == 'boolean' then
        f.choices = { { label = 'Yes', value = true }, { label = 'No', value = false } }
    elseif s.type == 'array' then
        f.multi, f.choices = true, enum_choices(items, 'anyOf')
        f.min, f.max = tonumber(s.minItems), tonumber(s.maxItems)
        if not f.choices then
            return nil
        end
    else
        return nil
    end
    return f
end

-- The fields of a form elicitation's `requestedSchema` (ACP elicitation/create,
-- and MCP servers' through Codex), or nil and why if it is not an object
-- schema, requires an undeclared property or has an unsupported one. JSON
-- objects have no order in Lua: required properties come first, in the
-- order listed, then the others by name. A lone field without a description
-- is prompted with the form's message.
---@param message string
---@param schema any
---@return boomer.Field[]?, string?
function M.form(message, schema)
    local props = type(schema) == 'table' and schema.properties
    if type(props) ~= 'table' or schema.type ~= 'object' or vim.islist(props) and #props > 0 then
        return nil, 'unsupported form schema'
    end
    local ids, seen, rest = {}, {}, {}
    for _, id in ipairs(type(schema.required) == 'table' and schema.required or {}) do
        if props[id] == nil then
            return nil, 'unsupported form schema'
        elseif not seen[id] then
            ids[#ids + 1], seen[id] = id, true
        end
    end
    for id in pairs(props) do
        if not seen[id] then
            rest[#rest + 1] = id
        end
    end
    table.sort(rest)
    local required = #ids
    vim.list_extend(ids, rest)
    local fields = {}
    for i, id in ipairs(ids) do
        local f = form_field(id, props[id], i <= required)
        if not f then
            return nil, 'unsupported question field: ' .. id
        end
        fields[i] = f
    end
    if #fields == 1 and fields[1].prompt == fields[1].label then
        fields[1].prompt = message
    end
    return fields
end

-- A form's answers as the `content` object of its accept result; skipped
-- fields are left out.
---@param fields boomer.Field[]
---@param values table<string, any>
function M.content(fields, values)
    local content = vim.empty_dict()
    for _, f in ipairs(fields) do
        content[f.id] = values[f.id]
    end
    return content
end

return M
