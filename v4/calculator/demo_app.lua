-- Minimal demo app for nlink.lua — proves the V4 protocol end-to-end.
-- In the TI Script Editor paste this file first, then calculator/nlink.lua.
-- Keys: ENTER=photo  T=question  W=Wi-Fi  K=API key  B=provider base URL
--       P=ping  N=new chat  R=reconnect  up/down=scroll or select

platform.apilevel = "2.7"

local status = "Starting..."
local lines = {}
local scroll = 0
local mode
local networks = {}
local selected = 1
local link
local inputText = ""
local progressPct = nil

local function setStatus(s) status = s platform.window:invalidate() end

local function wrap(text, maxChars)
  local out = {}
  for para in text:gmatch("[^\n]*") do
    if para == "" then
      out[#out + 1] = ""
    else
      local line = ""
      for word in para:gmatch("%S+") do
        local t = line == "" and word or line .. " " .. word
        if #t > maxChars and line ~= "" then
          out[#out + 1] = line
          line = word
        else
          line = t
        end
      end
      if line ~= "" then out[#out + 1] = line end
    end
  end
  return out
end

local handlers = {
  onReady = function(ver, caps)
    setStatus("Connected: fw " .. ver .. " [" .. caps .. "]")
  end,
  onStatus = function(s)
    progressPct = nil
    if s:sub(1, 9) == "NETWORKS " then
      if mode ~= "scan" then return end  -- user may have closed the picker
      networks = {}
      for ssid in (s:sub(10) .. "|"):gmatch("(.-)%(%-?%d+dB%)|") do
        if ssid ~= "" then networks[#networks + 1] = ssid end
      end
      selected = 1
      mode = #networks > 0 and "choose" or nil
      setStatus(mode and "Up/down to select, ENTER to join" or "No networks found. W to retry")
    else
      if s == "CLEARED" then lines, scroll = {}, 0 end
      setStatus(s)
    end
  end,
  onProgress = function(got, total)
    if total and total > 0 then
      progressPct = math.floor(got * 100 / total)
      setStatus("Receiving " .. progressPct .. "%")
    else
      setStatus("Receiving " .. got .. "b")
    end
  end,
  onResult = function(body)
    progressPct = nil
    lines = wrap(body, 50)
    scroll = 0
    setStatus("Done. ENTER=photo T=ask N=new")
  end,
  onError = function(err)
    progressPct = nil
    if mode == "scan" or mode == "choose" or err == "DISCONNECTED" then
      mode, inputText = nil, ""
    end
    setStatus("ERR: " .. err)
  end,
}

function on.construction()
  link = NLink.new(handlers)
  timer.start(0.25)
  link:start()
end

function on.timer()
  link:tick()
end

local function edit(kind, prompt)
  mode, inputText = kind, ""
  setStatus(prompt)
end

function on.enterKey()
  if mode == "choose" then
    edit("password", "Wi-Fi password (empty for open), ENTER to join")
  elseif mode == "scan" then
    return
  elseif mode then
    local sent
    if mode == "password" then
      sent = link:joinWifi(networks[selected], inputText)
    elseif inputText == "" then
      mode = nil
      setStatus("Ready")
    elseif mode == "question" then
      sent = link:ask(inputText)
    else
      sent = link:cfgSet(mode, inputText)
    end
    if sent then mode, inputText = nil, "" end
  else
    link:snap()
  end
  platform.window:invalidate()
end

function on.charIn(ch)
  if mode == "choose" or mode == "scan" then return end
  if mode then
    inputText = inputText .. ch
  elseif ch:lower() == "w" then
    mode = "scan"
    setStatus("Scanning for Wi-Fi...")
    link:scanWifi()
  elseif ch:lower() == "k" then
    edit("llm.key", "API key, ENTER to save")
  elseif ch:lower() == "b" then
    edit("llm.base", "Provider base URL, ENTER to save")
  elseif ch:lower() == "t" then
    edit("question", "Type question, ENTER to send")
  elseif ch:lower() == "p" then
    link:ping()
  elseif ch:lower() == "n" then
    link:newChat()
  elseif ch:lower() == "r" then
    setStatus("Reconnecting...")
    link:reconnect()
  end
  platform.window:invalidate()
end

function on.backspaceKey()
  if mode and #inputText > 0 then
    inputText = inputText:sub(1, -2)
    platform.window:invalidate()
  end
end

function on.escapeKey()
  if mode then
    mode, inputText = nil, ""
    setStatus("Ready")
  end
end

function on.arrowUp()
  if mode == "choose" then selected = math.max(1, selected - 1)
  elseif not mode then scroll = math.max(0, scroll - 1) end
  platform.window:invalidate()
end

function on.arrowDown()
  if mode == "choose" then selected = math.min(#networks, selected + 1)
  elseif not mode then scroll = math.min(math.max(0, #lines - 12), scroll + 1) end
  platform.window:invalidate()
end

function on.paint(gc)
  local w = platform.window:width()
  local h = platform.window:height()

  gc:setColorRGB(255, 255, 255)
  gc:fillRect(0, 0, w, h)

  gc:setColorRGB(0, 51, 102)
  gc:fillRect(0, 0, w, 24)
  gc:setColorRGB(255, 255, 255)
  gc:setFont("sansserif", "b", 10)
  gc:drawString("nternet-Link V4 demo", 6, 4, "top")

  gc:setColorRGB(0, 0, 0)
  gc:setFont("sansserif", "r", 9)
  if mode == "choose" then
    local first = math.max(1, selected - 11)
    for i = first, math.min(first + 11, #networks) do
      gc:drawString((i == selected and "> " or "  ") .. networks[i], 6, 32 + (i - first) * 13, "top")
    end
  elseif mode and mode ~= "scan" then
    local secret = mode == "password" or mode == "llm.key"
    local display = secret and string.rep("*", #inputText) or inputText
    gc:drawString("> " .. display .. "_", 6, 32, "top")
  elseif #lines == 0 then
    gc:drawString("W: Wi-Fi   K: API key   B: provider URL", 6, 32, "top")
    gc:drawString("T: ask   ENTER: photo   N: new chat", 6, 47, "top")
  else
    local y = 32
    for i = scroll + 1, math.min(scroll + 12, #lines) do
      gc:drawString(lines[i], 6, y, "top")
      y = y + 13
    end
  end

  gc:setColorRGB(80, 80, 80)
  gc:setFont("sansserif", "r", 8)
  gc:drawString(status, 6, h - 14, "top")
end
