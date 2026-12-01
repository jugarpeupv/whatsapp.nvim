local client = require("whatsapp.client")
local S = require("whatsapp.state")
local list = require("whatsapp.ui.list")
local chat = require("whatsapp.ui.chat")
local compose = require("whatsapp.ui.compose")
local display = require("whatsapp.text")

local M = {}
local ensure_chat_win
local ns_status = vim.api.nvim_create_namespace("whatsapp_status")

local function plugin_root()
  local src = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(src, ":h:h:h")
end

local defaults = {
  bin = nil, -- defaults to <plugin>/bin/wa-bridge
  store = vim.fn.stdpath("data") .. "/whatsapp",
  fixture = nil, -- path to a synthetic account to replay instead of connecting, see docs/development.md
  list_width = 32,
  unread_count = false, -- show how many messages are unread, left of the time
  compose_height = 3,
  page_size = 100,
  notify = true,
  mark_read_on_view = true,
  default_reaction = "👍",
  reactions = { "👍", "❤️", "😂", "😮", "😢", "🙏" },
  layout = "bubbles", -- or "lines"
  keymaps = {
    paste_image = "<leader>ov", -- false disables it
  },
  images = {
    mode = "auto", -- "auto" | "tag" | "kitty", see docs/configuration.md
    max_width = 60, -- cells; pictures fill the bubble up to this
    max_height = 20, -- rows, also capped at half the pane
    crop = true, -- centre-crop pictures taller than max_height rather than shrink them
    auto_download = true, -- fetch pictures and stickers in the open chat as they show
  },
}

local function define_highlights()
  local hl = function(name, opts)
    opts.default = true
    vim.api.nvim_set_hl(0, name, opts)
  end
  hl("WhatsAppUnread", { bold = true })
  hl("WhatsAppFilter", { bold = true })
  hl("WhatsAppCurrent", { link = "Visual" })
  hl("WhatsAppTime", { link = "Comment" })
  hl("WhatsAppSender", { link = "Identifier" })
  hl("WhatsAppMe", { link = "String" })
  hl("WhatsAppRead", { fg = "#53bdeb" })
  hl("WhatsAppReaction", { link = "Comment" })
  -- Underlined like a link: the tag responds to keys.
  local special = vim.api.nvim_get_hl(0, { name = "Special", link = false })
  hl("WhatsAppMedia", { fg = special.fg, underline = true })
  hl("WhatsAppLink", { link = "Underlined" })
  hl("WhatsAppSeparator", { link = "Comment" })
  -- The phone tints the unread divider green. String is the colourscheme's
  -- green, and bold separates it from the day separators.
  local string_hl = vim.api.nvim_get_hl(0, { name = "String", link = false })
  hl("WhatsAppUnreadMessages", { fg = string_hl.fg, bold = true })
  hl("WhatsAppQuote", { link = "Comment" })
  hl("WhatsAppBubble", { link = "Normal" })
  hl("WhatsAppBubbleMe", { link = "DiffAdd" })
end

local function notify(msg, level)
  vim.notify("WhatsApp: " .. msg, level or vim.log.levels.INFO)
end

-- Incoming-message notifications are coalesced into one line: several
-- echoes in one redraw would stack into a hit-enter prompt.
local pending = { count = 0, names = {}, seen = {}, timer = nil }

local function flush_notifications()
  pending.timer = nil
  local line = "WhatsApp ● " .. pending.count .. " new · " .. table.concat(pending.names, ", ")
  local max = math.max(20, vim.o.columns - 12)
  if vim.fn.strdisplaywidth(line) > max then
    line = display.fit(line, max - 1) .. "…"
  end
  pending.count, pending.names, pending.seen = 0, {}, {}
  vim.notify(line, vim.log.levels.INFO, { title = "WhatsApp" })
end

local function queue_notification(chat_name)
  chat_name = display.name(chat_name)
  pending.count = pending.count + 1
  if not pending.seen[chat_name] then
    pending.seen[chat_name] = true
    table.insert(pending.names, chat_name)
  end
  if not pending.timer then
    pending.timer = vim.defer_fn(flush_notifications, 300)
  end
end

-- Presence and typing -------------------------------------------------------

-- Online while a chat is open and the terminal is focused, like the phone
-- with a chat on screen. WhatsApp only sends typing notifications to
-- devices that are online.
local function set_presence(available)
  if S.available == available or not client.running() then
    return
  end
  S.available = available
  client.request("presence", { available = available }, function() end)
end

local typing_timer = nil

local function stop_typing()
  if typing_timer then
    typing_timer:stop()
    typing_timer:close()
    typing_timer = nil
  end
  S.typing = nil
  chat.render_typing(false)
end

local function start_typing(d)
  S.typing = { jid = d.chat, sender = d.sender, who = d.sender_name, media = d.media, since = vim.uv.now() }
  chat.render_typing(true)
  if not typing_timer then
    typing_timer = vim.uv.new_timer()
    typing_timer:start(0, 400, vim.schedule_wrap(function()
      -- WhatsApp sometimes never sends "paused"; drop a stale indicator.
      if not S.typing or vim.uv.now() - S.typing.since > 15000 then
        stop_typing()
        return
      end
      chat.render_typing(true)
    end))
  end
end

-- The bridge wipes its store on logout; the editor's copy has to go too,
-- or reopening shows the last chat of an account that is no longer linked.
local function forget_session()
  stop_typing()
  S.current = nil
  S.messages = {}
  S.set_chats({})
  for _, draft in pairs(S.drafts) do
    if draft.buf and vim.api.nvim_buf_is_valid(draft.buf) then
      vim.api.nvim_buf_delete(draft.buf, { force = true })
    end
  end
  S.drafts = {}
  S.wins.compose = nil
  require("whatsapp.ui.images").reset()
  chat.render()
  list.render()
end

-- Bridge events ------------------------------------------------------------

local function wire_events()
  client.clear_listeners()
  client.on("ready", function(data)
    S.status = data
    S.fatal = nil
    S.replaced = false
    chat.render()
  end)
  client.on("unpaired", function()
    S.status.paired = false
    chat.render()
    notify("not paired yet, run :WhatsApp login", vim.log.levels.WARN)
  end)
  client.on("connected", function()
    S.status.connected = true
    S.replaced = false
    chat.render()
    M.refresh_chats()
    -- Contacts may have synced after history on a previous run.
    client.request("names.refresh", nil, function() end)
  end)
  client.on("disconnected", function(d)
    S.status.connected = false
    if d and d.reason == "replaced" then
      S.replaced = true
      notify("another client took over this session, run :WhatsApp stop then :WhatsApp", vim.log.levels.WARN)
    end
    chat.render()
  end)
  client.on("logged_out", function(d)
    S.status.paired = false
    S.status.connected = false
    S.synced = false
    forget_session()
    if d and d.reason == "user" then
      return
    end
    notify("logged out (" .. (d and d.reason or "?") .. "), run :WhatsApp login", vim.log.levels.ERROR)
  end)
  client.on("pair.qr", function(d)
    S.pairing = false
    S.qr = d.lines
    if not S.layout_valid() then
      M.open()
    end
    chat.render()
  end)
  local function end_pairing()
    S.pairing = false
    S.qr = nil
    chat.render()
  end
  client.on("pair.ok", function()
    end_pairing()
    S.status.paired = true
    S.just_paired = true
    notify("paired, syncing history")
  end)
  client.on("pair.timeout", function()
    end_pairing()
    notify("pairing timed out, run :WhatsApp login again", vim.log.levels.WARN)
  end)
  client.on("pair.error", function(d)
    end_pairing()
    notify("pairing failed: " .. d.error, vim.log.levels.ERROR)
  end)
  client.on("sync.progress", function(d)
    S.sync = d
    list.update_bar()
    if not S.current then
      chat.render()
    end
  end)
  client.on("sync.done", function()
    S.synced = true
    S.sync = nil
    M.refresh_chats()
    if S.just_paired then
      S.just_paired = false
      notify("history synced")
    end
    chat.render()
  end)
  -- A collection waiting on the phone stops syncing until the phone answers,
  -- and nothing here can cure it, so say so rather than fail quietly.
  client.on("appstate.waiting", function(d)
    if not S.out_of_sync[d.name] then
      S.out_of_sync[d.name] = true
      notify(S.out_of_sync_label(d.name) .. " are out of sync, open WhatsApp on your phone to repair them", vim.log.levels.WARN)
    end
    chat.render()
  end)
  client.on("appstate.synced", function(d)
    if S.out_of_sync[d.name] then
      S.out_of_sync[d.name] = nil
      notify(S.out_of_sync_label(d.name) .. " back in sync")
    end
    chat.render()
  end)
  client.on("chats.changed", function()
    M.refresh_chats_soon()
  end)
  client.on("typing", function(d)
    if d.chat ~= S.current then
      return
    end
    if d.state == "composing" then
      start_typing(d)
    else
      stop_typing()
    end
  end)
  client.on("message", function(d)
    local m = d.message
    if S.messages[m.chat_jid] then
      table.insert(S.messages[m.chat_jid], m)
    end
    if S.typing and S.typing.jid == m.chat_jid and S.typing.sender == m.sender then
      stop_typing()
    end
    local visible = S.current == m.chat_jid
      and S.layout_valid()
      and vim.api.nvim_get_current_tabpage() == S.tab
    if visible then
      chat.render()
    end
    -- The phone only reads a message while WhatsApp is on screen, so one
    -- that lands while the terminal is in the background stays unread
    -- until focus comes back.
    if visible and S.focused then
      if S.opts.mark_read_on_view and not m.from_me then
        client.request("chat.read", { jid = m.chat_jid })
      end
    elseif S.current == m.chat_jid and not m.from_me then
      S.unseen = m.chat_jid
    end
    if not visible and S.opts.notify and S.synced and not m.from_me then
      -- Messages replayed at startup are already marked unread in the list.
      queue_notification(d.chat_name)
    end
    M.refresh_chats_soon()
  end)
  client.on("message.edited", function(d)
    for _, m in ipairs(S.messages[d.chat_jid] or {}) do
      if m.id == d.id then
        m.text = d.text
        m.edited = true
      end
    end
    if S.current == d.chat_jid and S.layout_valid() then
      chat.render()
    end
    M.refresh_chats_soon()
  end)
  client.on("message.receipt", function(d)
    local ids = {}
    for _, id in ipairs(d.ids or {}) do
      ids[id] = true
    end
    for _, m in ipairs(S.messages[d.chat_jid] or {}) do
      if ids[m.id] then
        m.receipt = d.receipt
      end
    end
    if S.current == d.chat_jid and S.layout_valid() then
      chat.render()
    end
  end)
  client.on("message.reaction", function(d)
    for _, m in ipairs(S.messages[d.chat_jid] or {}) do
      if m.id == d.message_id then
        local list = m.reactions or {}
        local found = false
        for i, r in ipairs(list) do
          if r.sender == d.sender then
            found = true
            if d.emoji == "" then
              table.remove(list, i)
            else
              r.emoji = d.emoji
              r.ts = d.ts
              r.from_me = d.from_me
            end
            break
          end
        end
        if not found and d.emoji ~= "" then
          list[#list + 1] = { sender = d.sender, emoji = d.emoji, ts = d.ts, from_me = d.from_me }
        end
        m.reactions = list
        break
      end
    end
    if S.current == d.chat_jid and S.layout_valid() then
      chat.render()
    end
  end)
  client.on("fatal", function(d)
    S.fatal = d.error
    notify(d.error, vim.log.levels.ERROR)
  end)
  client.on("exit", function(d)
    -- A refused start already explained itself through "fatal".
    if d.code ~= 0 and not S.fatal then
      notify("bridge exited with code " .. d.code .. "\n" .. table.concat(d.stderr, "\n"), vim.log.levels.ERROR)
    end
    chat.render()
  end)
end

-- Data ---------------------------------------------------------------------

function M.refresh_names()
  client.request("names.refresh", nil, function(err, res)
    if err then
      notify(err, vim.log.levels.ERROR)
      return
    end
    notify("renamed " .. res.renamed .. " chats")
    M.refresh_chats()
    if S.current then
      M.open_chat(S.current)
    end
  end)
end

-- Set the unread flag on a chat, mirrored to the phone like the app's
-- "Mark as unread". Marking the open chat unread also closes it, otherwise
-- the next incoming message would read it again.
function M.set_unread(jid, unread)
  local c = jid and S.chat_by_jid[jid]
  if not c then
    return
  end
  if not unread then
    c.unread = 0
    client.request("chat.read", { jid = jid })
  else
    c.unread = 1
    client.request("chat.unread", { jid = jid })
    if S.current == jid then
      S.current = nil
      stop_typing()
      set_presence(false)
      if S.win_valid("compose") then
        vim.api.nvim_win_close(S.wins.compose, true)
        S.wins.compose = nil
      end
      chat.render()
      compose.update_winbar()
      if S.win_valid("list") then
        vim.api.nvim_set_current_win(S.wins.list)
      end
    end
  end
  list.render()
end

function M.toggle_unread(jid)
  local c = jid and S.chat_by_jid[jid]
  if c then
    M.set_unread(jid, c.unread == 0)
  end
end

-- Cycle focus list, chat, compose (when open), like Tab in diffview or
-- lazygit. dir is 1 or -1.
function M.focus_next(dir)
  local order = {}
  for _, name in ipairs({ "list", "chat", "compose" }) do
    if S.win_valid(name) then
      order[#order + 1] = name
    end
  end
  if #order == 0 then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  local idx = 0
  for i, name in ipairs(order) do
    if S.wins[name] == cur then
      idx = i
    end
  end
  local nxt = order[((idx - 1 + dir) % #order) + 1]
  vim.api.nvim_set_current_win(S.wins[nxt])
end

-- Coalesce bursts into one list redraw. At startup the bridge replays every
-- missed message and each one changes the list; redrawing per message
-- made the rows flicker. While a sync reports progress, redraw at most
-- once a second and let the winbar show how far it is.
local refresh_timer
function M.refresh_chats_soon()
  if refresh_timer then
    return
  end
  if not S.visible() then
    S.stale.chats = true
    return
  end
  refresh_timer = vim.defer_fn(function()
    refresh_timer = nil
    M.refresh_chats()
  end, S.sync_percent() and 1000 or 150)
end

function M.refresh_chats()
  if refresh_timer then
    refresh_timer:stop()
    refresh_timer:close()
    refresh_timer = nil
  end
  S.stale.chats = nil
  client.request("chats.list", nil, function(err, chats)
    if err then
      notify(err, vim.log.levels.ERROR)
      return
    end
    S.set_chats(chats)
    if S.layout_valid() then
      list.render()
      -- The splash quotes chat and unread counts, so it is stale until the
      -- first list arrives.
      if not S.current then
        chat.render()
      end
    end
  end)
end

-- Help is a flag the chat pane renders over everything else, so any action
-- that gives the pane new content has to drop it first. Focus stays put:
-- the caller decides where the user ends up.
local function dismiss_help()
  S.help = false
  S.help_return = nil
end

function M.open_chat(jid)
  if not jid then
    return
  end
  dismiss_help()
  S.view = nil
  if S.current ~= jid then
    stop_typing()
  end
  local c = S.chat_by_jid[jid]
  -- Opening a chat reads it, but the divider stays where the unread block
  -- started for as long as the chat is open, as on the phone. A refresh of
  -- the chat already open keeps its mark; coming back to new unread
  -- messages moves it.
  local landing = S.current ~= jid or S.unseen == jid
  if landing then
    S.read_mark = c and c.unread > 0 and { jid = jid, ts = c.read_ts or 0 } or nil
  end
  S.current = jid
  S.unseen = nil
  set_presence(true)
  ensure_chat_win()
  M.ensure_compose()
  -- Drop the previous chat's view immediately, even if loading this one is slow.
  chat.render({ mark = landing and S.read_mark and S.read_mark.jid == jid })
  list.render()
  client.request("messages.list", { jid = jid, limit = S.opts.page_size }, function(err, msgs)
    if err then
      notify(err, vim.log.levels.ERROR)
      return
    end
    -- A live message can land while this request is in flight; keep any
    -- the snapshot does not already contain.
    local seen = {}
    for _, m in ipairs(msgs) do
      seen[m.id] = true
    end
    for _, m in ipairs(S.messages[jid] or {}) do
      if not seen[m.id] and m.ts >= (msgs[#msgs] and msgs[#msgs].ts or 0) then
        table.insert(msgs, m)
      end
    end
    S.messages[jid] = msgs
    if S.current == jid then
      chat.render({ mark = landing and S.read_mark and S.read_mark.jid == jid })
      list.render()
      compose.update_winbar()
    end
  end)
  if S.opts.mark_read_on_view and c and c.unread > 0 then
    c.unread = 0
    client.request("chat.read", { jid = jid })
  end
end

function M.load_older()
  local jid = S.current
  local msgs = jid and S.messages[jid]
  if not msgs or #msgs == 0 then
    return
  end
  client.request("messages.list", { jid = jid, limit = S.opts.page_size, before = msgs[1].ts }, function(err, older)
    if err or not older or #older == 0 then
      notify("no older messages")
      return
    end
    for i = #older, 1, -1 do
      table.insert(msgs, 1, older[i])
    end
    local before = vim.api.nvim_buf_line_count(S.bufs.chat)
    chat.render()
    if S.win_valid("chat") then
      local after = vim.api.nvim_buf_line_count(S.bufs.chat)
      vim.api.nvim_win_set_cursor(S.wins.chat, { math.max(1, after - before), 0 })
    end
  end)
end

-- Actions ------------------------------------------------------------------

-- Attach an image from the system clipboard to the open draft. Each press
-- adds another attachment, so the same picture can be sent twice.
function M.paste_image()
  local jid = S.current
  if not jid then
    notify("no chat open", vim.log.levels.WARN)
    return
  end
  local draft = compose.draft(jid)
  if not draft then
    return
  end
  if draft.sending then
    notify("this draft is already sending", vim.log.levels.WARN)
    return
  end
  require("whatsapp.clipboard").image(function(path, err)
    if not path then
      notify(err or "no image in the clipboard", vim.log.levels.WARN)
      return
    end
    if S.drafts[jid] ~= draft then
      vim.fn.delete(path)
      return
    end
    draft.media = draft.media or {}
    draft.media[#draft.media + 1] = { path = path }
    if draft.buf and vim.api.nvim_buf_is_valid(draft.buf) then
      vim.bo[draft.buf].modified = true
    end
    compose.update_winbar()
    notify("attached image (" .. #draft.media .. ")")
  end)
end

function M.send_compose(jid)
  jid = jid or S.current
  if not jid then
    notify("no chat open", vim.log.levels.WARN)
    return
  end
  local draft = compose.draft(jid)
  if draft.sending then
    notify("this draft is already sending", vim.log.levels.WARN)
    return
  end
  local text = compose.text(jid)
  local buf = draft.buf
  local media = {}
  for _, item in ipairs(draft.media or {}) do
    media[#media + 1] = item
  end
  if text == "" and #media == 0 then
    vim.bo[buf].modified = false
    return
  end
  local reply = draft.reply_to
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local function unchanged()
    return vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_changedtick(buf) == tick
  end
  local function append(sent)
    if S.messages[sent.chat_jid] then
      table.insert(S.messages[sent.chat_jid], sent)
    end
  end
  local function refresh()
    if S.current == jid then
      compose.update_winbar()
    end
    -- Replying moves the cursor up to the quoted message, so following only
    -- from the bottom would leave the sent message out of view.
    chat.render({ bottom = S.current == jid })
    M.refresh_chats()
  end
  draft.sending = true

  if #media == 0 then
    local params = { jid = jid, text = text }
    if reply then
      params.reply_to = reply.id
    end
    client.request("message.send", params, function(err, sent)
      draft.sending = false
      if err then
        notify("send failed: " .. err, vim.log.levels.ERROR)
        return
      end
      -- Clear only the draft that was sent, and only if it has not been
      -- edited while awaiting the response. Other chats have independent
      -- buffers.
      if unchanged() then
        compose.clear(jid)
        if draft.reply_to == reply then
          draft.reply_to = nil
        end
      end
      append(sent)
      refresh()
    end)
    return
  end

  local first = true
  local sent_count = 0
  local caption_sent = false
  local function send_at(i)
    if i > #media then
      if unchanged() then
        compose.clear_text(jid)
        if draft.reply_to == reply then
          draft.reply_to = nil
        end
      end
      compose.clear_media(jid)
      draft.sending = false
      refresh()
      return
    end
    local item = media[i]
    local params = { jid = jid, path = item.path, caption = first and text or "" }
    if first and reply then
      params.reply_to = reply.id
    end
    client.request("media.send", params, function(err, sent)
      if err then
        draft.sending = false
        if caption_sent then
          if unchanged() then
            compose.clear_text(jid)
          end
          if draft.reply_to == reply then
            draft.reply_to = nil
          end
        end
        if draft.buf and vim.api.nvim_buf_is_valid(draft.buf) and #draft.media > 0 then
          vim.bo[draft.buf].modified = true
        end
        if sent_count == 0 then
          notify("send failed: " .. err, vim.log.levels.ERROR)
        else
          notify("sent " .. sent_count .. " image(s), then failed: " .. err, vim.log.levels.ERROR)
        end
        compose.update_winbar()
        chat.render()
        M.refresh_chats()
        return
      end
      sent_count = sent_count + 1
      compose.remove_media(jid, item.path)
      append(sent)
      if first then
        first = false
        caption_sent = true
        -- The caption and quote belong to the first message only.
        if draft.reply_to == reply then
          draft.reply_to = nil
        end
      end
      if S.current == jid then
        compose.update_winbar()
      end
      chat.render({ bottom = S.current == jid })
      send_at(i + 1)
    end)
  end
  send_at(1)
end

function M.reply_to(m)
  if not m or not S.current or m.chat_jid ~= S.current then
    return
  end
  compose.draft().reply_to = m
  compose.update_winbar()
  M.focus_compose()
end

function M.cancel_reply()
  local draft = compose.draft()
  if draft and draft.sending then
    notify("this draft is already sending", vim.log.levels.WARN)
    return
  end
  if draft then
    draft.reply_to = nil
    compose.clear_media()
  end
  compose.update_winbar()
end

local function send_reaction(m, emoji)
  client.request("message.react", { jid = m.chat_jid, id = m.id, emoji = emoji }, function(err)
    if err then
      notify("reaction failed: " .. err, vim.log.levels.ERROR)
    end
  end)
end

function M.react_to(m)
  if not m then
    return
  end
  local default = S.opts.default_reaction or "👍"
  local items, seen = {}, {}
  local function add(emoji)
    if emoji and emoji ~= "" and not seen[emoji] then
      seen[emoji] = true
      items[#items + 1] = emoji
    end
  end
  add(default)
  local choices = type(S.opts.reactions) == "table" and S.opts.reactions or {}
  for _, emoji in ipairs(choices) do
    add(emoji)
  end
  items[#items + 1] = "Custom…"
  items[#items + 1] = "Remove reaction"
  vim.ui.select(items, {
    prompt = "React",
    format_item = function(item)
      if item == default then
        return item .. "  (default)"
      end
      return item
    end,
  }, function(item)
    if item == nil then
      return
    elseif item == "Remove reaction" then
      send_reaction(m, "")
    elseif item == "Custom…" then
      vim.ui.input({ prompt = "Reaction: ", default = default }, function(emoji)
        if emoji == nil then
          return
        end
        if emoji == "" then
          emoji = default
        end
        send_reaction(m, emoji)
      end)
    else
      send_reaction(m, item)
    end
  end)
end

local function fetch_media(m, then_do)
  if not m or not m.media_type or m.media_type == "" then
    return
  end
  notify((m.cached and "fetching " or "downloading ") .. m.media_type .. "…")
  client.request("media.download", { jid = m.chat_jid, id = m.id }, function(err, res)
    if err then
      notify("download failed: " .. err, vim.log.levels.ERROR)
      return
    end
    notify("saved to " .. res.path)
    m.path = res.path
    if not m.cached then
      m.cached = true
      if S.current == m.chat_jid then
        chat.render()
      end
    end
    if then_do then
      then_do(res.path)
    end
  end)
end

local function confirm_open(path)
  local choice = vim.fn.confirm("Open attachment in its default application?\n" .. path, "&Open\n&Cancel", 2)
  if choice == 1 then
    vim.ui.open(path)
  end
end

local function copy_path(path)
  vim.fn.setreg("+", path)
  vim.fn.setreg('"', path)
  notify("copied " .. path)
end

function M.download_media(m)
  fetch_media(m)
end

function M.open_media(m)
  if not m then
    return
  end
  if m.path then
    confirm_open(m.path)
  else
    fetch_media(m, confirm_open)
  end
end

-- Zoom: the picture takes over the chat pane, like help does, so nothing
-- is drawn twice. q, <Esc> or <CR> bring the conversation back.
function M.view_image(m)
  if not (m and m.path) or not S.win_valid("chat") then
    return
  end
  S.help = false
  S.view = m
  vim.api.nvim_set_current_win(S.wins.chat)
  chat.render()
end

function M.close_view()
  local m = S.view
  S.view = nil
  chat.render()
  local images = require("whatsapp.ui.images")
  images.release_full(m)
  images.repaint()
end

-- g? from any pane: the cheatsheet takes over the chat pane and focus
-- moves there so q closes it; closing returns focus to where you were.
function M.toggle_help()
  if S.help then
    S.help = false
    chat.render()
    if S.help_return and vim.api.nvim_win_is_valid(S.help_return) then
      vim.api.nvim_set_current_win(S.help_return)
    end
    S.help_return = nil
    require("whatsapp.ui.images").repaint()
    return
  end
  if not S.win_valid("chat") then
    return
  end
  S.help_return = vim.api.nvim_get_current_win()
  S.help = true
  S.view = nil
  vim.api.nvim_set_current_win(S.wins.chat)
  chat.render()
end

-- ]m / [m from any pane: focus the chat and move to the attachment. The
-- compose pane counts as the slot after the last one, so ]m past the end
-- returns you to writing and [m from compose lands on the newest media.
function M.next_media(dir)
  if not S.win_valid("chat") then
    return
  end
  local from_compose = S.win_valid("compose") and vim.api.nvim_get_current_win() == S.wins.compose
  vim.api.nvim_set_current_win(S.wins.chat)
  if chat.next_media(dir, from_compose) then
    return
  end
  if dir > 0 and S.win_valid("compose") then
    vim.api.nvim_set_current_win(S.wins.compose)
    if not from_compose then
      return
    end
  end
  notify("no more media")
end

local function media_items(m)
  local items = {}
  local images = require("whatsapp.ui.images")
  -- Zoom first, so <CR><CR> on a picture is the quick look.
  if images.drawable(m) and images.mode() == "kitty" then
    items[#items + 1] = { "View", function()
      if m.path then
        M.view_image(m)
      else
        fetch_media(m, function() M.view_image(m) end)
      end
    end }
  end
  if not m.cached then
    items[#items + 1] = { "Download", function() fetch_media(m) end }
  end
  items[#items + 1] = { "Open  gx", function() M.open_media(m) end }
  items[#items + 1] = { "Copy path", function()
    if m.path then
      copy_path(m.path)
    else
      fetch_media(m, copy_path)
    end
  end }
  -- Navigation lives in the menu too, so the first <CR> teaches ]m [m.
  if chat.media_count() > 1 then
    items[#items + 1] = { "Next media  ]m", function() M.next_media(1) end }
    items[#items + 1] = { "Previous media  [m", function() M.next_media(-1) end }
  end
  return items
end

-- <CR> on media: one menu, so the only thing to learn is that <CR> acts on
-- the attachment. The target is the media under the cursor, else the
-- newest in the chat.
function M.media_menu(m)
  if not m then
    return
  end
  vim.ui.select(media_items(m), {
    prompt = (m.media_type or "media") .. (m.filename and m.filename ~= "" and (" " .. m.filename) or ""),
    format_item = function(item) return item[1] end,
  }, function(item)
    if item then
      item[2]()
    end
  end)
end

local function receipt_time(ts)
  if os.date("%Y-%m-%d", ts) == os.date("%Y-%m-%d") then
    return os.date("%H:%M", ts)
  end
  return os.date("%d %b %H:%M", ts)
end

local function status_rows(rows, lines, spans)
  if #rows == 0 then
    lines[#lines + 1] = "  nobody yet"
    spans[#spans + 1] = { #lines - 1, 0, -1, "Comment" }
    return
  end
  local name_w = 0
  for _, r in ipairs(rows) do
    name_w = math.max(name_w, vim.fn.strdisplaywidth(r.name))
  end
  for _, r in ipairs(rows) do
    local time = receipt_time(r.ts)
    local pad = string.rep(" ", math.max(1, name_w - vim.fn.strdisplaywidth(r.name) + 2))
    local prefix = "  " .. r.name .. pad
    lines[#lines + 1] = prefix .. time
    spans[#spans + 1] = { #lines - 1, #prefix, #prefix + #time, "WhatsAppTime" }
  end
end

local function show_status(m)
  client.request("message.info", { jid = m.chat_jid, id = m.id }, function(err, info)
    if err then
      notify("message status: " .. err, vim.log.levels.ERROR)
      return
    end
    info = info or {}
    local read, delivered = {}, {}
    for _, r in ipairs(info.receipts or {}) do
      local name = display.name((r.name and r.name ~= "" and r.name) or r.jid)
      local read_ts = r.read_ts or 0
      local delivered_ts = r.delivered_ts or 0
      if read_ts > 0 then
        read[#read + 1] = { name = name, ts = read_ts }
      elseif delivered_ts > 0 then
        delivered[#delivered + 1] = { name = name, ts = delivered_ts }
      end
    end
    table.sort(read, function(a, b) return a.name < b.name end)
    table.sort(delivered, function(a, b) return a.name < b.name end)

    local reacted = {}
    for _, r in ipairs(info.reactions or {}) do
      local emoji = display.name(r.emoji or "")
      if emoji ~= "" then
        local name = r.from_me and "You" or display.name((r.name and r.name ~= "" and r.name) or r.sender)
        reacted[#reacted + 1] = { name = name, emoji = emoji }
      end
    end
    table.sort(reacted, function(a, b)
      return a.name == b.name and a.emoji < b.emoji or a.name < b.name
    end)

    local lines, spans = {}, {}
    lines[#lines + 1] = "Message status"
    spans[#spans + 1] = { #lines - 1, 0, -1, "Title" }
    lines[#lines + 1] = ""
    local chat = S.chat_by_jid[m.chat_jid]
    if m.from_me and chat and chat.is_group then
      lines[#lines + 1] = "Read by (" .. #read .. ")"
      spans[#spans + 1] = { #lines - 1, 0, -1, "WhatsAppFilter" }
      status_rows(read, lines, spans)
      lines[#lines + 1] = ""
      lines[#lines + 1] = "Delivered to (" .. #delivered .. ")"
      spans[#spans + 1] = { #lines - 1, 0, -1, "WhatsAppFilter" }
      status_rows(delivered, lines, spans)
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "Reactions (" .. #reacted .. ")"
    spans[#spans + 1] = { #lines - 1, 0, -1, "WhatsAppFilter" }
    if #reacted == 0 then
      lines[#lines + 1] = "  nobody yet"
      spans[#spans + 1] = { #lines - 1, 0, -1, "Comment" }
    else
      local name_w = 0
      for _, r in ipairs(reacted) do
        name_w = math.max(name_w, vim.fn.strdisplaywidth(r.name))
      end
      for _, r in ipairs(reacted) do
        local pad = string.rep(" ", math.max(1, name_w - vim.fn.strdisplaywidth(r.name) + 2))
        lines[#lines + 1] = "  " .. r.name .. pad .. r.emoji
      end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "q close"
    spans[#spans + 1] = { #lines - 1, 0, 1, "Special" }
    spans[#spans + 1] = { #lines - 1, 1, #"q close", "Comment" }

    local maxw = 20
    for _, l in ipairs(lines) do
      maxw = math.max(maxw, vim.fn.strdisplaywidth(l))
    end
    local width = math.min(maxw + 2, math.max(1, vim.o.columns - 4))
    local height = math.min(#lines, math.max(1, vim.o.lines - 4))
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    for _, sp in ipairs(spans) do
      local opts
      if sp[3] == -1 then
        opts = { line_hl_group = sp[4] }
      else
        opts = { end_col = math.min(sp[3], #lines[sp[1] + 1]), hl_group = sp[4] }
      end
      vim.api.nvim_buf_set_extmark(buf, ns_status, sp[1], sp[2], opts)
    end
    local win = vim.api.nvim_open_win(buf, true, {
      relative = "editor",
      style = "minimal",
      border = "rounded",
      width = width,
      height = height,
      row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
      col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    })
    vim.wo[win].wrap = false
    vim.wo[win].cursorline = false
    local function close()
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_close(win, true)
      end
    end
    for _, key in ipairs({ "q", "<Esc>", "<CR>" }) do
      vim.keymap.set("n", key, close, { buffer = buf, nowait = true, silent = true })
    end
  end)
end

-- <CR> on our own group message: message status, plus the media menu when
-- it carries an attachment. Media actions stay first so <CR><CR> keeps
-- working.
function M.message_menu(m)
  local items = (m.media_type and m.media_type ~= "") and media_items(m) or {}
  items[#items + 1] = { "Status", function() show_status(m) end }
  vim.ui.select(items, {
    prompt = "Message status",
    format_item = function(item) return item[1] end,
  }, function(item)
    if item then
      item[2]()
    end
  end)
end

function M.focus_compose()
  M.ensure_compose()
  if not S.win_valid("compose") then
    return
  end
  vim.api.nvim_set_current_win(S.wins.compose)
  vim.cmd("startinsert")
end

-- Layout -------------------------------------------------------------------

-- Window-local options for each pane. Applied when the pane is created and
-- again after the events user configs commonly hook to toggle number
-- options (window switch, insert mode, terminal focus). Plugin autocmds are
-- defined after the user's, so they run last and win.
local common = { number = false, relativenumber = false, signcolumn = "no", foldcolumn = "0" }
local WIN_OPTS = {
  list = vim.tbl_extend("force", common, { cursorline = true, wrap = false, winfixwidth = true }),
  chat = vim.tbl_extend("force", common, { wrap = true, linebreak = true, cursorline = false }),
  compose = vim.tbl_extend("force", common, { winfixheight = true }),
}

local function apply_win_opts(name)
  if not S.win_valid(name) then
    return
  end
  for k, v in pairs(WIN_OPTS[name]) do
    vim.wo[S.wins[name]][k] = v
  end
  -- A wrapped QR code cannot be scanned; let it run off the edge instead.
  if name == "chat" and S.qr then
    vim.wo[S.wins.chat].wrap = false
  end
end

-- <C-w>o leaves one pane, but opening a chat needs the conversation pane.
-- Put it back beside the list instead of loading the chat out of sight.
ensure_chat_win = function()
  if S.win_valid("chat") or not S.win_valid("list") then
    return
  end
  S.wins.chat = vim.api.nvim_open_win(chat.ensure_buf(), false, {
    split = "right",
    win = S.wins.list,
  })
  vim.api.nvim_win_set_width(S.wins.list, S.opts.list_width)
  apply_win_opts("chat")
end

-- The compose pane only exists once a chat is open; nothing to write to
-- before that.
function M.ensure_compose()
  if not S.current or not S.win_valid("chat") then
    return
  end
  local buf = compose.ensure_buf()
  S.bufs.compose = buf
  if S.win_valid("compose") then
    vim.api.nvim_win_set_buf(S.wins.compose, buf)
  else
    S.wins.compose = vim.api.nvim_open_win(buf, false, {
      split = "below",
      win = S.wins.chat,
      height = S.opts.compose_height,
    })
  end
  apply_win_opts("compose")
  compose.update_winbar()
end

local LAYOUT_GROUP = "WhatsAppLayout"
local resize_timer

local function drop_layout_autocmds()
  pcall(vim.api.nvim_del_augroup_by_name, LAYOUT_GROUP)
  if resize_timer then
    resize_timer:stop()
    resize_timer:close()
    resize_timer = nil
  end
end

-- Bring the tab up to date when it is back on screen: renders and list
-- refreshes were skipped while it was hidden, and the terminal may be a
-- new one that holds none of the pictures.
local function catch_up(focus)
  local images = require("whatsapp.ui.images")
  if images.client_changed() then
    images.forget_sent()
    S.stale.chat = true
  end
  if focus and S.current then
    set_presence(true)
  end
  local landed = false
  if S.unseen and S.unseen == S.current and S.focused then
    S.unseen = nil
    local c = S.chat_by_jid[S.current]
    -- Messages landed while the chat was off screen; mark where they start
    -- before reading them, so the divider stays for this visit.
    if c then
      S.read_mark = { jid = S.current, ts = c.read_ts or 0 }
      landed = true
    end
    if S.opts.mark_read_on_view then
      -- The list may not have caught up with the unread count yet, so
      -- unseen decides, not c.unread.
      if c then
        c.unread = 0
      end
      client.request("chat.read", { jid = S.current }, function()
        M.refresh_chats_soon()
      end)
    end
  end
  if S.stale.chats then
    M.refresh_chats()
  end
  if landed or (focus and S.current) or S.stale.chat then
    chat.render({ mark = landed })
  end
  if S.stale.list then
    list.render()
  end
end

local function build_layout()
  vim.cmd("tabnew")
  S.tab = vim.api.nvim_get_current_tabpage()
  S.wins.chat = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(S.wins.chat, chat.ensure_buf())
  apply_win_opts("chat")

  vim.cmd("topleft " .. S.opts.list_width .. "vsplit")
  S.wins.list = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(S.wins.list, list.ensure_buf())
  apply_win_opts("list")

  require("whatsapp.ui.images").client_changed()
  -- One group, cleared on every build: the layout is rebuilt on each open,
  -- and without it every open added another copy of each handler.
  local group = vim.api.nvim_create_augroup(LAYOUT_GROUP, { clear = true })
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function()
      -- The pattern only matches the first window that scrolled, so check
      -- the event's window list instead.
      if S.win_valid("chat") and vim.v.event[tostring(S.wins.chat)] then
        require("whatsapp.ui.images").send_visible()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "WinEnter", "InsertEnter", "InsertLeave", "FocusGained", "FocusLost" }, {
    group = group,
    callback = function(ev)
      if ev.event == "FocusLost" then
        S.focused = false
        set_presence(false)
      elseif ev.event == "FocusGained" then
        S.focused = true
      end
      -- In tmux, focus fires on every pane switch; the work below only
      -- matters when the WhatsApp tab is on screen, and TabEnter catches up.
      if not S.visible() then
        return
      end
      local w = vim.api.nvim_get_current_win()
      for name, win in pairs(S.wins) do
        if win == w then
          apply_win_opts(name)
        end
      end
      if ev.event == "FocusGained" then
        catch_up(true)
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    callback = function()
      if S.visible() then
        catch_up(false)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = group,
    callback = function()
      if not S.visible() then
        S.stale.chat, S.stale.list = true, true
        return
      end
      -- Dragging a split or resizing the terminal fires a burst of these;
      -- one render at the end is enough.
      resize_timer = resize_timer or vim.uv.new_timer()
      resize_timer:start(50, 0, vim.schedule_wrap(function()
        if S.visible() then
          chat.render()
          list.render()
          compose.update_winbar()
        end
      end))
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = group,
    callback = function()
      if not S.layout_valid() then
        S.reset_layout()
        drop_layout_autocmds()
      end
    end,
  })
  list.render()
  chat.render()
  M.ensure_compose()
end

function M.open()
  if not client.running() then
    wire_events()
    -- Fresh bridge, fresh status: a stale "connected" would skip the
    -- connecting splash.
    S.status = { paired = nil, connected = false }
    S.out_of_sync = {}
    S.synced = false
    S.sync = nil
    if not client.start(S.opts.bin, S.opts.store, S.opts.fixture) then
      return
    end
  end
  if S.layout_valid() then
    vim.api.nvim_set_current_tabpage(S.tab)
  else
    build_layout()
  end
  M.refresh_chats()
end

function M.toggle()
  if S.layout_valid() and vim.api.nvim_get_current_tabpage() == S.tab then
    M.close()
  else
    M.open()
  end
end

function M.close()
  dismiss_help()
  S.view = nil
  require("whatsapp.ui.images").reset()
  stop_typing()
  set_presence(false)
  if S.layout_valid() then
    pcall(vim.api.nvim_set_current_tabpage, S.tab)
    pcall(vim.cmd, "tabclose")
  end
  S.reset_layout()
  drop_layout_autocmds()
end

function M.stop()
  M.close()
  S.available = false
  client.stop()
  notify("bridge stopped")
end

-- The QR code renders in the chat pane, so pairing opens the view first.
function M.pair()
  M.open()
  if not client.running() then
    return
  end
  dismiss_help()
  S.pairing = true
  chat.render()
  client.request("pair.start", nil, function(err)
    if err then
      S.pairing = false
      chat.render()
      notify(err, vim.log.levels.WARN)
    end
  end)
end

-- Unlink this device from the phone and forget the local session. Stops the
-- bridge so the next :WhatsApp login starts with a clean device store.
function M.logout()
  if not client.running() then
    notify("bridge not running")
    return
  end
  client.request("logout", nil, function(err)
    M.close()
    client.stop()
    if err then
      notify(err, vim.log.levels.WARN)
    end
    notify("logged out, run :WhatsApp login to link again")
  end)
end

function M.status()
  if not client.running() then
    notify("bridge not running")
    return
  end
  client.request("status", nil, function(err, st)
    if err then
      notify(err, vim.log.levels.ERROR)
      return
    end
    notify(vim.inspect(st))
  end)
end

function M.open_by_name(name)
  M.open()
  local needle = name:lower()
  local function try()
    for _, c in ipairs(S.chats) do
      if c.name:lower():find(needle, 1, true) then
        M.open_chat(c.jid)
        return true
      end
    end
    return false
  end
  if not try() then
    client.request("chats.list", nil, function(_, chats)
      if chats then
        S.set_chats(chats)
        list.render()
        if not try() then
          notify("no chat matching " .. name, vim.log.levels.WARN)
        end
      end
    end)
  end
end

function M.setup(opts)
  S.opts = vim.tbl_deep_extend("force", defaults, opts or {})
  S.opts.bin = S.opts.bin or (plugin_root() .. "/bin/wa-bridge")
  define_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", { callback = define_highlights })
  vim.api.nvim_create_autocmd("VimLeavePre", { callback = client.stop })
end

return M
