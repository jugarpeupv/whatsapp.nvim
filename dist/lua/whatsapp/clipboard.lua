-- Reads an image from the system clipboard. Neovim's registers only carry
-- text, so each platform needs its own helper. The file is temporary; the
-- caller owns it and should delete it after sending or cancelling.
local M = {}

local seq = 0

local function dir()
  local d = vim.fn.stdpath("cache") .. "/whatsapp/clipboard"
  vim.fn.mkdir(d, "p", 448) -- 0700: clipboard pictures are private
  pcall(vim.fn.setfperm, d, "rwx------")
  return d
end

local function temp(ext)
  seq = seq + 1
  return dir() .. "/clip-" .. vim.fn.getpid() .. "-" .. os.time() .. "-" .. seq .. ext
end

local function has_image(path)
  return vim.fn.filereadable(path) == 1 and vim.fn.getfsize(path) > 0
end

local function run(cmd, path, cb)
  vim.system(cmd, { text = false }, function(res)
    vim.schedule(function()
      if res.code == 0 and has_image(path) then
        pcall(vim.fn.setfperm, path, "rw-------")
        cb(path)
      else
        if vim.fn.filereadable(path) == 1 then
          vim.fn.delete(path)
        end
        cb(nil)
      end
    end)
  end)
end

local function applescript_class(class)
  return class == "PNG" and "«class PNGf»" or "«class TIFF»"
end

local function osascript_write(class, path, cb)
  local escaped = path:gsub("\\", "\\\\"):gsub('"', '\\"')
  local script = table.concat({
    "set imageData to the clipboard as " .. applescript_class(class),
    'set outFile to open for access POSIX file "' .. escaped .. '" with write permission',
    "set eof outFile to 0",
    "write imageData to outFile",
    "close access outFile",
  }, "\n")
  run({ "osascript", "-e", script }, path, cb)
end

local function macos(cb)
  local function tiff_fallback()
    local tiff = temp(".tiff")
    osascript_write("TIFF", tiff, function(path)
      if not path then
        cb(nil)
        return
      end
      if vim.fn.executable("sips") == 0 then
        vim.fn.delete(tiff)
        cb(nil)
        return
      end
      local png = temp(".png")
      run({ "sips", "-s", "format", "png", tiff, "--out", png }, png, function(out)
        vim.fn.delete(tiff)
        cb(out)
      end)
    end)
  end

  local png = temp(".png")
  if vim.fn.executable("pngpaste") == 1 then
    run({ "pngpaste", png }, png, function(path)
      if path then
        cb(path)
      else
        tiff_fallback()
      end
    end)
    return
  end
  osascript_write("PNG", png, function(path)
    if path then
      cb(path)
    else
      tiff_fallback()
    end
  end)
end

local function linux(cb)
  local path = temp(".png")
  local function capture(cmd)
    vim.system(cmd, { text = false }, function(res)
      vim.schedule(function()
        if res.code == 0 and res.stdout and #res.stdout > 0 then
          local f = io.open(path, "wb")
          if f then
            f:write(res.stdout)
            f:close()
          end
          if has_image(path) then
            pcall(vim.fn.setfperm, path, "rw-------")
            cb(path)
            return
          end
        end
        if vim.fn.filereadable(path) == 1 then
          vim.fn.delete(path)
        end
        cb(nil)
      end)
    end)
  end
  if vim.fn.executable("wl-paste") == 1 then
    capture({ "wl-paste", "--type", "image/png", "--no-newline" })
  elseif vim.fn.executable("xclip") == 1 then
    capture({ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" })
  else
    cb(nil)
  end
end

-- cb(path) with a temporary PNG, or cb(nil, reason) when there is no image
-- or the platform has no helper installed.
function M.image(cb)
  if vim.fn.has("mac") == 1 then
    macos(function(path)
      if path then
        cb(path)
      else
        cb(nil, "no image in the clipboard (or install pngpaste)")
      end
    end)
  elseif vim.fn.has("linux") == 1 then
    linux(function(path)
      if path then
        cb(path)
      else
        cb(nil, "no image in the clipboard (needs wl-paste or xclip)")
      end
    end)
  else
    cb(nil, "clipboard images are not supported on this system")
  end
end

return M
