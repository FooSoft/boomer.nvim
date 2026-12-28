-- Minimal config for recording the demo against the test suite's fake agent.
local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
vim.opt.runtimepath:prepend(root)
-- record.py builds the C++ tree-sitter parser and its queries here.
vim.opt.runtimepath:append(root .. '/demo/.runtime')
vim.o.termguicolors = true
vim.o.number = true
vim.o.signcolumn = 'yes'
vim.o.showmode = false
vim.o.ruler = false
vim.o.laststatus = 0
vim.o.swapfile = false
vim.o.linebreak = true

vim.api.nvim_create_autocmd('FileType', {
    pattern = 'cpp',
    callback = function(ev)
        pcall(vim.treesitter.start, ev.buf)
    end,
})

require('boomer').setup({
    agent = 'copilot',
    agents = { copilot = { command = root .. '/tests/support/fake' } },
    -- Below the 11-line example in record.py's 36-row terminal.
    window = { position = 'bottom', height = 23 },
})
