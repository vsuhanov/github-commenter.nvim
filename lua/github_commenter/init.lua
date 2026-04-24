local M = {}

local config = {
  token = nil,
}

-- ============================================================
-- 1. Config / setup
-- ============================================================

function M.setup(opts)
  opts = opts or {}
  config.token = opts.token or vim.env.GITHUB_TOKEN
end

local function get_token()
  return config.token or vim.env.GITHUB_TOKEN
end

-- ============================================================
-- 2. Git utilities
-- ============================================================

local function run_git(args, cwd)
  local cmd = { 'git', '-C', cwd or '.', unpack(args) }
  local result = vim.fn.systemlist(cmd)
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return result
end

local function get_repo_root(filepath)
  local dir = vim.fn.fnamemodify(filepath, ':h')
  local result = run_git({ 'rev-parse', '--show-toplevel' }, dir)
  if not result or #result == 0 then return nil end
  return result[1]
end

local function get_remote_owner_repo(root)
  local result = run_git({ 'remote', 'get-url', 'origin' }, root)
  if not result or #result == 0 then return nil, nil end
  local url = result[1]
  local owner, repo = url:match('github%.com[:/]([^/]+)/([^/%.]+)')
  if not owner then return nil, nil end
  repo = repo:gsub('%.git$', '')
  return owner, repo
end

local function get_file_last_commit(filepath, root)
  local rel = vim.fn.fnamemodify(filepath, ':p'):sub(#root + 2)
  local result = run_git({ 'log', '-1', '--format=%H', '--', rel }, root)
  if not result or #result == 0 then return nil end
  return result[1]
end

local function get_file_relative_path(filepath, root)
  local abs = vim.fn.fnamemodify(filepath, ':p')
  return abs:sub(#root + 2)
end

local function is_line_modified(filepath, root, line)
  local rel = vim.fn.fnamemodify(filepath, ':p'):sub(#root + 2)
  local result = run_git({ 'diff', 'HEAD', '--unified=0', '--', rel }, root)
  if not result then return false end
  for _, l in ipairs(result) do
    local new_start, new_count = l:match('^@@ %-%S+ %+(%d+),?(%d*) @@')
    if new_start then
      new_start = tonumber(new_start)
      new_count = new_count == '' and 1 or tonumber(new_count)
      if new_count > 0 and line >= new_start and line < new_start + new_count then
        return true
      end
    end
  end
  return false
end

-- ============================================================
-- 3. DB layer
-- ============================================================

local db_cache = {}

local function db_open(owner, repo)
  local key = owner .. '-' .. repo
  if db_cache[key] then return db_cache[key] end

  local sqlite = require('sqlite.db')
  local tbl = require('sqlite.tbl')

  local dir = vim.fn.stdpath('data') .. '/github-commenter'
  vim.fn.mkdir(dir, 'p')
  local path = dir .. '/' .. key .. '.db'

  local db = sqlite {
    uri = path,
    comments = tbl('comments', {
      id = { type = 'integer', primary = true },
      commit_id = 'text',
      path = 'text',
      line = 'integer',
      body = 'text',
      user = 'text',
      created_at = 'text',
      updated_at = 'text',
    }),
    meta = tbl('meta', {
      key = { type = 'text', primary = true, unique = true },
      value = 'text',
    }),
  }

  db_cache[key] = db
  return db
end

local function db_upsert_comments(db, comments)
  for _, c in ipairs(comments) do
    local row = {
      id = c.id,
      commit_id = c.commit_id or '',
      path = c.path or '',
      line = c.line,
      body = c.body or '',
      user = c.user and c.user.login or '',
      created_at = c.created_at or '',
      updated_at = c.updated_at or '',
    }
    if db.comments:where({ id = c.id }) then
      db.comments:update({ where = { id = c.id }, set = row })
    else
      db.comments:insert(row)
    end
  end
end

local function db_get_max_id(db)
  local row = db.meta:where({ key = 'max_id' })
  return row and tonumber(row.value) or 0
end

local function db_set_max_id(db, id)
  if db.meta:where({ key = 'max_id' }) then
    db.meta:update({ where = { key = 'max_id' }, set = { value = tostring(id) } })
  else
    db.meta:insert({ key = 'max_id', value = tostring(id) })
  end
end

local function db_get_comments_for_file(db, path)
  local rows = db.comments:get({ where = { path = path } })
  local by_line = {}
  if not rows then return by_line end
  table.sort(rows, function(a, b)
    if a.line ~= b.line then return a.line < b.line end
    return a.id < b.id
  end)
  for _, row in ipairs(rows) do
    if row.line then
      if not by_line[row.line] then by_line[row.line] = {} end
      table.insert(by_line[row.line], row)
    end
  end
  return by_line
end

-- ============================================================
-- 4. GitHub sync (async)
-- ============================================================

local function api_url(owner, repo, path)
  return 'https://api.github.com/repos/' .. owner .. '/' .. repo .. path
end

local function curl_get(url, token, on_done)
  local chunks = {}
  vim.fn.jobstart({
    'curl', '-s', '-H', 'Authorization: Bearer ' .. token,
    '-H', 'Accept: application/vnd.github+json',
    url
  }, {
    stdout_buffered = true,
    on_stdout = function(_, data)
      for _, chunk in ipairs(data) do
        if chunk ~= '' then table.insert(chunks, chunk) end
      end
    end,
    on_exit = function()
      local body = table.concat(chunks, '')
      local ok, decoded = pcall(vim.fn.json_decode, body)
      on_done(ok and decoded or nil)
    end,
  })
end

local function curl_post(url, token, payload, on_done)
  local body = vim.fn.json_encode(payload)
  local chunks = {}
  vim.fn.jobstart({
    'curl', '-s', '-X', 'POST',
    '-H', 'Authorization: Bearer ' .. token,
    '-H', 'Accept: application/vnd.github+json',
    '-H', 'Content-Type: application/json',
    '-d', body,
    url
  }, {
    stdout_buffered = true,
    on_stdout = function(_, data)
      for _, chunk in ipairs(data) do
        if chunk ~= '' then table.insert(chunks, chunk) end
      end
    end,
    on_exit = function()
      local resp_body = table.concat(chunks, '')
      local ok, decoded = pcall(vim.fn.json_decode, resp_body)
      on_done(ok and decoded or nil)
    end,
  })
end

local function sync_page(owner, repo, db, page, max_id, new_max_id, on_done)
  local token = get_token()
  if not token then
    vim.notify('github-commenter: GITHUB_TOKEN not set', vim.log.levels.WARN)
    on_done()
    return
  end

  local url = api_url(owner, repo, '/comments?per_page=100&page=' .. page)
  curl_get(url, token, function(comments)
    if not comments or type(comments) ~= 'table' or #comments == 0 then
      if new_max_id > 0 then db_set_max_id(db, new_max_id) end
      on_done()
      return
    end

    local to_upsert = {}
    local stop = false
    for _, c in ipairs(comments) do
      if c.id <= max_id then
        stop = true
        break
      end
      if c.id > new_max_id then new_max_id = c.id end
      table.insert(to_upsert, c)
    end

    if #to_upsert > 0 then
      db_upsert_comments(db, to_upsert)
    end

    if stop then
      if new_max_id > 0 then db_set_max_id(db, new_max_id) end
      on_done()
    else
      sync_page(owner, repo, db, page + 1, max_id, new_max_id, on_done)
    end
  end)
end

local function sync_comments(owner, repo, db, on_done)
  local max_id = db_get_max_id(db)
  sync_page(owner, repo, db, 1, max_id, 0, on_done)
end

-- ============================================================
-- 5. Gutter signs
-- ============================================================

local comment_sign_text = { '1️⃣', '2️⃣', '3️⃣', '4️⃣', '5️⃣', '6️⃣', '7️⃣', '8️⃣', '9️⃣', '🔟' }
vim.fn.sign_define('GithubCommentMany', { text = '🔢', texthl = 'DiagnosticInfo' })
for i, emoji in ipairs(comment_sign_text) do
  vim.fn.sign_define('GithubComment' .. i, { text = emoji, texthl = 'DiagnosticInfo' })
end

local function update_signs(bufnr, comments_by_line)
  vim.fn.sign_unplace('github_commenter', { buffer = bufnr })
  for line, comments in pairs(comments_by_line) do
    local count = #comments
    local sign_name = count <= 10 and ('GithubComment' .. count) or 'GithubCommentMany'
    vim.fn.sign_place(0, 'github_commenter', sign_name, bufnr, { lnum = line, priority = 10 })
  end
end

local function clear_signs(bufnr)
  vim.fn.sign_unplace('github_commenter', { buffer = bufnr })
end

-- ============================================================
-- 6. Comment window
-- ============================================================

local function make_winbar(current_idx, total)
  if total == 0 or current_idx == 0 then
    if total == 0 then
      return '  New comment'
    else
      return '  New comment  [1/' .. total .. ' comments]'
    end
  else
    return '  [' .. current_idx .. '/' .. total .. ' comments]'
  end
end

local function open_float_win(bufnr)
  local width = math.floor(vim.o.columns * 0.6)
  local height = math.floor(vim.o.lines * 0.4)

  local win = vim.api.nvim_open_win(bufnr, true, {
    relative = 'cursor',
    width = width,
    height = height,
    row = 1,
    col = 0,
    style = 'minimal',
    border = 'rounded',
  })
  return win
end

function M.open_comment_window()
  local token = get_token()
  if not token then
    vim.notify('github-commenter: GITHUB_TOKEN not set', vim.log.levels.WARN)
    return
  end

  local filepath = vim.api.nvim_buf_get_name(0)
  if filepath == '' then
    vim.notify('github-commenter: no file open', vim.log.levels.WARN)
    return
  end

  local line = vim.api.nvim_win_get_cursor(0)[1]
  local root = get_repo_root(filepath)
  if not root then
    vim.notify('github-commenter: not in a git repo', vim.log.levels.WARN)
    return
  end

  local owner, repo = get_remote_owner_repo(root)
  if not owner then
    vim.notify('github-commenter: could not parse GitHub remote', vim.log.levels.WARN)
    return
  end

  local sha = get_file_last_commit(filepath, root)
  if not sha then
    vim.notify('github-commenter: file has no commits', vim.log.levels.WARN)
    return
  end

  local rel_path = get_file_relative_path(filepath, root)
  local db = db_open(owner, repo)
  local comments_by_line = db_get_comments_for_file(db, rel_path)
  local existing = comments_by_line[line] or {}
  local total = #existing
  local current_idx = 0

  local float_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(float_buf, 'github-comment://' .. float_buf)
  vim.bo[float_buf].buftype = 'acwrite'
  vim.bo[float_buf].filetype = 'markdown'

  local win = open_float_win(float_buf)
  vim.wo[win].winbar = make_winbar(current_idx, total)
  vim.wo[win].wrap = true

  local function close_win()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if vim.api.nvim_buf_is_valid(float_buf) then
      vim.api.nvim_buf_delete(float_buf, { force = true })
    end
  end

  local function show_existing(idx)
    current_idx = idx
    local c = existing[idx]
    vim.bo[float_buf].modifiable = true
    vim.api.nvim_buf_set_lines(float_buf, 0, -1, false, vim.split(c.body or '', '\n'))
    vim.bo[float_buf].modifiable = false
    vim.bo[float_buf].modified = false
    vim.wo[win].winbar = make_winbar(current_idx, total)
  end

  local function show_new_pane()
    current_idx = 0
    vim.bo[float_buf].modifiable = true
    vim.api.nvim_buf_set_lines(float_buf, 0, -1, false, {})
    vim.bo[float_buf].modified = false
    vim.wo[win].winbar = make_winbar(0, total)
  end

  vim.api.nvim_create_autocmd('BufWriteCmd', {
    buffer = float_buf,
    callback = function()
      if is_line_modified(filepath, root, line) then
        vim.notify('github-commenter: cannot comment on a modified line that has not been committed and pushed', vim.log.levels.WARN)
        vim.bo[float_buf].modified = false
        return
      end
      local lines = vim.api.nvim_buf_get_lines(float_buf, 0, -1, false)
      local body = table.concat(lines, '\n'):gsub('^%s+', ''):gsub('%s+$', '')
      if body == '' then
        vim.notify('github-commenter: comment body is empty', vim.log.levels.WARN)
        return
      end
      local url = api_url(owner, repo, '/commits/' .. sha .. '/comments')
      curl_post(url, token, { body = body, path = rel_path, line = line }, function(resp)
        if resp and resp.id then
          db_upsert_comments(db, { resp })
          local max_id = db_get_max_id(db)
          if resp.id > max_id then db_set_max_id(db, resp.id) end
          vim.schedule(function()
            close_win()
            local bufnr = vim.fn.bufnr(filepath)
            if bufnr ~= -1 then
              local updated = db_get_comments_for_file(db, rel_path)
              update_signs(bufnr, updated)
            end
            vim.notify('github-commenter: comment posted', vim.log.levels.INFO)
          end)
        else
          vim.schedule(function()
            local detail = resp and resp.message or vim.inspect(resp)
            vim.notify('github-commenter: failed to post comment: ' .. tostring(detail), vim.log.levels.ERROR)
          end)
        end
      end)
      vim.bo[float_buf].modified = false
    end,
  })

  local map_opts = { noremap = true, silent = true, buffer = float_buf }

  vim.keymap.set('n', 'q', close_win, map_opts)
  vim.keymap.set('n', '<Esc>', close_win, map_opts)

  if total > 0 then
    vim.keymap.set('n', '<Tab>', function()
      if current_idx == 0 then
        show_existing(1)
      elseif current_idx < total then
        show_existing(current_idx + 1)
      else
        show_new_pane()
      end
    end, map_opts)

    vim.keymap.set('n', '<S-Tab>', function()
      if current_idx == 0 then
        show_existing(total)
      elseif current_idx == 1 then
        show_new_pane()
      else
        show_existing(current_idx - 1)
      end
    end, map_opts)

    show_existing(1)
  end
end

-- ============================================================
-- 7. Public refresh (called from autocmds)
-- ============================================================

function M.refresh_buf(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local filepath = vim.api.nvim_buf_get_name(bufnr)
  if filepath == '' then return end

  local root = get_repo_root(filepath)
  if not root then return end

  local owner, repo = get_remote_owner_repo(root)
  if not owner then return end

  local token = get_token()
  if not token then return end

  local ok, db = pcall(db_open, owner, repo)
  if not ok then return end

  local rel_path = get_file_relative_path(filepath, root)

  sync_comments(owner, repo, db, function()
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(bufnr) then return end
      local comments_by_line = db_get_comments_for_file(db, rel_path)
      update_signs(bufnr, comments_by_line)
    end)
  end)
end

return M
