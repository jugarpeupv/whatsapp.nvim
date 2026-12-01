# Configuration

All keys are optional. These are the defaults.

```lua
require("whatsapp").setup({
  bin = nil,                                     -- bridge binary, default <plugin>/bin/wa-bridge
  store = vim.fn.stdpath("data") .. "/whatsapp", -- session, messages and media cache
  list_width = 32,
  unread_count = false,                          -- unread message count left of the time
  compose_height = 3,
  page_size = 100,                               -- messages per page, K loads more
  notify = true,                                 -- vim.notify for chats you are not viewing
  mark_read_on_view = true,                      -- read receipts for the open chat while the terminal has focus
  default_reaction = "👍",                       -- first choice in the reaction picker
  reactions = { "👍", "❤️", "😂", "😮", "😢", "🙏" },
  layout = "bubbles",                            -- or "lines", L toggles
  keymaps = {
    paste_image = "<leader>ov",                  -- attach the clipboard image; false disables
  },
  images = {
    mode = "auto",                               -- "auto", "tag" or "kitty"
    max_width = 60,                              -- cells
    max_height = 20,                             -- rows, at most half the pane
    crop = true,                                 -- crop tall pictures rather than shrink them
    auto_download = true,                        -- fetch pictures and stickers as they show
  },
})
```

## Images

`kitty` draws pictures inside their bubble and needs a Kitty graphics terminal (Ghostty, kitty, WezTerm, Konsole) plus ImageMagick or macOS `sips`; `tag` shows the `[image ✓]` line and `gx` opens the file. `auto` picks `kitty` when both are found. Stickers draw too, smaller than photos.

`auto_download` fetches the pictures and stickers in the chat you open, newest first, one at a time, as the phone does. It works in any terminal, so a chat read in tag mode already has its pictures when you come back in a Kitty graphics terminal. Video, voice notes and documents stay manual. Set it to `false` on a metered connection. Inside tmux the plugin sets `allow-passthrough all` for its pane (`on` before tmux 3.4), so pictures that arrive while the pane is in a hidden window still reach the terminal.

## Sending images

`keymaps.paste_image` attaches the image in the system clipboard to the open draft. Each press adds one attachment, so pressing it twice with the same picture sends it twice. `:w` sends the pictures as separate image messages: the buffer text is the caption on the first, and the rest go without a caption. `q` clears the reply and the attachments.

On macOS install `pngpaste` (`brew install pngpaste`). Without it the plugin tries `osascript`; `sips`, already used for inline pictures, converts TIFF when needed. On Linux it uses `wl-paste` or `xclip`. Only PNG and JPEG are sent, up to 25 MiB each.

### Remote and tmux

Pictures work over SSH. Run Neovim and the plugin on the remote machine; the picture data travels through the terminal connection, so your local terminal only needs to speak the Kitty graphics protocol. ImageMagick or `sips` must be installed on the remote machine, because conversion happens where Neovim runs.

kitty sends `TERM=xterm-kitty` over SSH, so `auto` finds it. Ghostty and WezTerm identify themselves through variables SSH does not forward; set `images = { mode = "kitty" }` on the remote machine.

tmux must run on the same machine as Neovim. With tmux on your local machine and SSH inside it, the plugin cannot tell tmux is there and pictures stay blank; set `images = { mode = "tag" }` for that setup.

## Read receipts

With `mark_read_on_view`, opening a chat reads it, and so does a message that arrives in the open chat while the terminal has focus. A message that arrives while you are in another terminal, tmux window or tab stays unread until you come back, as it would on the phone with WhatsApp in the background. This relies on the terminal reporting focus; inside tmux that needs `set -g focus-events on`. Without focus reports, the plugin treats the terminal as always focused.

Opening a chat also draws an unread divider where its unread messages start, and jumps there when the unread block is longer than the pane. It stays there while the chat is open, even though the chat is already marked read; reopening the chat drops it, as on the phone.

Messages you send in a 1:1 chat show `✓` once the server has them, `✓✓` once they are delivered, and the same `✓✓` in the `WhatsAppRead` colour once the other person has read them. If they turn read receipts off, the ticks stop at delivered. Groups show no ticks yet: each participant reports separately, so two ticks would need to know whether everyone has read. Instead, `<CR>` on one of your group messages opens `Status`, a floating window listing `Read by` and `Delivered to` with each member and the time their receipt arrived. Members who turned read receipts off only appear under delivered.

`r` opens a reaction picker: `default_reaction` is first, followed by `reactions`, then `Custom…` and `Remove reaction`. Reactions are stored per person and message; a new emoji replaces the old one, and an empty one removes it. They show under each message as emoji counts. `<CR>` on a message with reactions opens `Status`, which also lists who reacted with which emoji.

## Highlight groups

`WhatsAppUnread`, `WhatsAppFilter`, `WhatsAppCurrent`, `WhatsAppTime`, `WhatsAppSender`, `WhatsAppMe`, `WhatsAppRead`, `WhatsAppReaction`, `WhatsAppMedia`, `WhatsAppSeparator`, `WhatsAppUnreadMessages`, `WhatsAppQuote`, `WhatsAppBubble`, `WhatsAppBubbleMe`. Override them after `setup()`.
