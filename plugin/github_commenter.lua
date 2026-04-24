local gc = require('github_commenter')

vim.api.nvim_create_autocmd('BufReadPost', {
  group = vim.api.nvim_create_augroup('GithubCommenter', { clear = true }),
  callback = function(ev)
    gc.refresh_buf(ev.buf)
  end,
})

vim.api.nvim_create_user_command('GithubComment', function()
  gc.open_comment_window()
end, {})
