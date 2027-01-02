--!nonstrict
-- Agent panel: a setup form until settings are saved, then the chat.
-- The panel runtime persists across close/open, so a running request keeps
-- going while the panel is hidden; the bar icon shows its status.

local Config = require("./lib/config.luau")
local Redact = require("./lib/redact.luau")
local Tools = require("./lib/tools.luau")
local Agent = require("./lib/agent.luau")
local PROVIDERS = {
  openai = require("./lib/providers/openai.luau"),
  anthropic = require("./lib/providers/anthropic.luau"),
  gemini = require("./lib/providers/gemini.luau"),
}

local DATA_DIR = assert(noctalia.pluginDataDir(), "agent: no plugin data directory")
local CONFIG_PATH = DATA_DIR .. "/config.json"
local HOME = noctalia.expandPath("~")
local SYSTEM_PROMPT = noctalia.readFile("prompt.md") or "You are a careful assistant for this Linux computer."

local STOP_TOOLTIP = "Stop the agent. A command that already started keeps running."

local LIMITS_TEXT = "The agent sends command output and file contents to this provider. Known secret formats "
  .. "and sensitive paths are redacted or held for your review, but this is best effort. Use a local "
  .. "model for anything you must not share."

local STATE_LABELS = {
  pending = "Waiting for approval",
  running = "Running…",
  review = "Review output",
  done = "Sent",
  withheld = "Withheld",
  skipped = "Skipped",
  ["handed-off"] = "Opened in terminal",
  refused = "Refused",
  invalid = "Invalid",
  cancelled = "Cancelled",
}

local view = "setup" -- "setup" | "chat"
local store = nil
local config = nil
local lastRawConfig = nil
local configNotice = nil
local agent = nil
local form = {
  editingId = nil,
  name = "",
  providerIndex = 0,
  host = "",
  model = "",
  token = "",
  rev = 0,
  error = nil,
  saving = false,
  saveGen = 0,
}
local draft = ""
local composerRev = 0
local scrollRev = 0
local profileSelectRev = 0
local lastStatus = "idle" -- agent status at the previous change
local expanded = {} -- item id -> "what was sent" shown
local fullShown = {} -- item id -> full output shown on a review card

local render -- forward declaration

local function allSecrets(extra)
  local list = Config.allTokens(store)
  if type(extra) == "string" and extra ~= "" then
    table.insert(list, extra)
  end
  return list
end

local function publishStatus()
  local status = "unconfigured"
  if config then
    status = "idle"
    if agent and agent:isBusy() then
      status = "busy"
    elseif agent and agent:needsUser() then
      status = "waiting"
    end
  end
  noctalia.state.set("status", status)
end

local function loadConfig()
  local raw = noctalia.readFile(CONFIG_PATH)
  lastRawConfig = raw
  if raw == nil then
    store, config, configNotice = nil, nil, nil
    return
  end
  local decoded, err = Config.decodeAll(raw, noctalia.json)
  if decoded then
    store = decoded
    config = Config.activeProfile(store)
    configNotice = nil
  else
    store, config = nil, nil
    if err == "missing" or err == "no providers configured" then
      configNotice = nil
    else
      configNotice = "Your saved settings could not be used (" .. tostring(err) .. "). Save new ones to replace them."
    end
  end
end

local function persistStore(nextStore)
  local encoded = Config.encodeAll(nextStore, noctalia.json)
  local ok, err = noctalia.writeFile(CONFIG_PATH, encoded)
  if ok then
    lastRawConfig = encoded
  end
  return ok, err
end

local function makeAgent()
  lastStatus = "idle"
  agent = Agent.new({
    provider = PROVIDERS[config.provider],
    tools = Tools,
    redact = Redact,
    json = noctalia.json,
    config = config,
    secrets = function()
      return allSecrets()
    end,
    system = SYSTEM_PROMPT,
    home = HOME,
    protected = { DATA_DIR },
    -- A remote provider sees nothing the user has not clicked Run on.
    autoApproveReads = Config.isLoopback(config.host),
    io = {
      home = HOME,
      run = noctalia.runAsync,
      readFile = noctalia.readFile,
      writeFile = noctalia.writeFile,
      expandPath = noctalia.expandPath,
    },
    transport = function(req, onLine, onClose)
      return noctalia.httpStream(req, onLine, onClose)
    end,
    onChange = function(a)
      -- Back to idle: re-create the composer (it was disabled) so it takes focus.
      if lastStatus ~= "idle" and a.status == "idle" then
        composerRev += 1
      end
      lastStatus = a.status
      render()
      publishStatus()
    end,
  })
end

local function activateStore(nextStore, resetChat)
  store = nextStore
  config = Config.activeProfile(store)
  configNotice = nil
  profileSelectRev += 1
  if resetChat or agent == nil then
    if agent then
      agent:stop()
    end
    makeAgent()
    expanded, fullShown = {}, {}
    draft = ""
    composerRev += 1
  end
end

local function providerKey()
  return Config.PROVIDERS[form.providerIndex + 1] or "openai"
end

local function defaultNewProvider()
  if not store or #store.profiles == 0 then
    return "openai"
  end
  local configured = {}
  for _, p in ipairs(store.profiles) do
    configured[p.provider] = true
  end
  for _, candidate in ipairs({ "gemini", "anthropic", "openai" }) do
    if not configured[candidate] then
      return candidate
    end
  end
  return "openai"
end

local function loadFormForProfile(profile)
  if profile then
    form.editingId = profile.id
    form.name = profile.name or ""
    form.providerIndex = Config.providerIndex(profile.provider)
    form.host = profile.host
    form.model = profile.model
    form.token = profile.token
  else
    local def = defaultNewProvider()
    form.editingId = nil
    form.name = ""
    form.providerIndex = Config.providerIndex(def)
    form.host = Config.DEFAULT_HOSTS[def]
    form.model = ""
    form.token = ""
  end
  form.error, form.saving = nil, false
  form.saveGen += 1 -- a test request still in flight belongs to an earlier visit
  form.rev += 1
end

local function openSetup(target)
  view = "setup"
  if target == "new" then
    loadFormForProfile(nil)
  elseif type(target) == "table" then
    loadFormForProfile(target)
  else
    loadFormForProfile(config)
  end
end

local function switchProfile(id, goToChat)
  if not store then
    return
  end
  local target = Config.findProfile(store, id)
  if not target then
    return
  end
  if config and target.id == config.id then
    if goToChat then
      view = "chat"
      render()
    end
    return
  end
  local nextStore = Config.setActive(store, target.id)
  local ok, err = persistStore(nextStore)
  if not ok then
    noctalia.notifyError("Could not switch provider", tostring(err))
    render()
    return
  end
  -- Start a fresh chat so local conversation context is never sent to a
  -- newly selected remote provider by accident.
  activateStore(nextStore, true)
  if goToChat then
    view = "chat"
  end
  render()
  publishStatus()
end

local function deleteProfile(id)
  if not store then
    return
  end
  form.saving = false
  form.saveGen += 1
  local nextStore = Config.removeProfile(store, id)
  if not nextStore then
    local ok, err = persistStore({ active = "", profiles = {} })
    if not ok then
      form.error = "Could not save settings: " .. tostring(err)
      render()
      return
    end
    if agent then
      agent:stop()
    end
    store, config, agent, configNotice = nil, nil, nil, nil
    expanded, fullShown, draft = {}, {}, ""
    profileSelectRev += 1
    loadFormForProfile(nil)
    view = "setup"
    render()
    publishStatus()
    return
  end
  local ok, err = persistStore(nextStore)
  if not ok then
    form.error = "Could not save settings: " .. tostring(err)
    render()
    return
  end
  local removedActive = config and config.id == id
  activateStore(nextStore, removedActive)
  if form.editingId == id then
    loadFormForProfile(config)
  end
  render()
  publishStatus()
end

local function onProvider(index)
  local old = providerKey()
  form.providerIndex = tonumber(index) or 0
  local new = providerKey()
  if form.host == "" or form.host == Config.DEFAULT_HOSTS[old] then
    form.host = Config.DEFAULT_HOSTS[new]
    form.rev += 1 -- re-key the inputs so they pick up the new host
  end
  render()
end

local function testAndSave(cfg, gen)
  local started = noctalia.http(PROVIDERS[cfg.provider].testRequest(cfg, noctalia.json), function(res)
    -- The user cancelled (or left and reopened setup): drop the result.
    if gen ~= form.saveGen or view ~= "setup" then
      return
    end
    form.saving = false
    local status = res.status or 0
    if not res.ok or status >= 400 then
      -- Some providers echo the request back; never show any token.
      form.error = "Test request failed. "
        .. Redact.scrubLiterals(Agent.errorMessage(status, res.body or "", noctalia.json), allSecrets(cfg.token))
      if Config.isLoopback(cfg.host) then
        -- The test request times out after 30 s; a local model may still be loading.
        form.error ..= " A local model may still be loading; try again in a moment."
      end
      render()
      return
    end
    local nextStore = Config.upsertProfile(store, cfg, true)
    local ok, err = persistStore(nextStore)
    if not ok then
      form.error = "Could not save settings: " .. tostring(err)
      render()
      return
    end
    activateStore(nextStore, true)
    view = "chat"
    render()
    publishStatus()
  end)
  if not started then
    form.saving = false
    form.error = "Could not start the test request."
    render()
  end
end

local function save()
  if form.saving then
    return
  end
  local cfg = Config.normalize({
    id = form.editingId or "",
    name = form.name,
    provider = providerKey(),
    host = form.host,
    model = form.model,
    token = form.token,
  })
  if cfg.provider == "openai" and cfg.model == "" then
    local probeCfg = Config.normalize({
      id = cfg.id,
      name = cfg.name,
      provider = cfg.provider,
      host = cfg.host,
      model = "local",
      token = cfg.token,
    })
    local probeErrors = Config.validate(probeCfg)
    if #probeErrors > 0 then
      form.error = table.concat(probeErrors, "\n")
      render()
      return
    end
    form.saving, form.error = true, nil
    form.saveGen += 1
    local gen = form.saveGen
    render()
    local started = noctalia.http(PROVIDERS.openai.modelsRequest(probeCfg), function(res)
      if gen ~= form.saveGen or view ~= "setup" then
        return
      end
      local detected = (res and res.ok and PROVIDERS.openai.firstModel(res.body, noctalia.json)) or "local"
      form.model = detected
      form.rev += 1
      cfg.model = detected
      testAndSave(cfg, gen)
    end)
    if not started then
      form.saving = false
      form.error = "Could not query /models on the host."
      render()
    end
    return
  end
  local errors = Config.validate(cfg)
  if #errors > 0 then
    form.error = table.concat(errors, "\n")
    render()
    return
  end
  form.saving, form.error = true, nil
  form.saveGen += 1
  local gen = form.saveGen
  render()
  testAndSave(cfg, gen)
end

-- Tool text (what the user approves, reviews or sent) is shown verbatim in
-- plain monospace labels, never shortened. Noctalia's text renderer caps a
-- wrapped label at 500 lines and ellipsizes the rest (kHardMaxLines in
-- cairo_text_renderer.cpp), so the text is split across labels that each stay
-- well under that cap. The column budget is conservative (about 57 monospace
-- columns fit at 14px in MONO_WIDTH), leaving room for word wrapping and a
-- larger font scale.
local MONO_WIDTH = 480
local RENDER_LINE_CAP = 500
local CHUNK_COLS = 40
local CHUNK_ROWS = 200 -- keeps word-wrapped text under the 500-line cap at larger font scales

-- Display cells of a byte at the start of a character: tabs count 8, ASCII 1,
-- other characters 2 (wide scripts); UTF-8 continuation bytes count 0.
local function byteCells(b)
  if b == 9 then
    return 8
  elseif b < 0x80 then
    return 1
  elseif b >= 0xC0 then
    return 2
  end
  return 0
end

local function textChunks(s)
  local out, cur, rows = {}, {}, 0
  local maxCells = CHUNK_ROWS * CHUNK_COLS
  local function flush()
    if #cur > 0 then
      table.insert(out, table.concat(cur, "\n"))
      cur, rows = {}, 0
    end
  end
  s = string.gsub(s, "\r\n", "\n")
  for line in string.gmatch(s .. "\n", "(.-)\n") do
    local n = 0
    for i = 1, #line do
      n += byteCells(string.byte(line, i))
    end
    if n > maxCells then
      -- One line too long for a label: split it at character boundaries.
      flush()
      local start, acc = 1, 0
      for i = 1, #line do
        local w = byteCells(string.byte(line, i))
        if w > 0 and acc + w > maxCells then
          table.insert(out, string.sub(line, start, i - 1))
          start, acc = i, 0
        end
        acc += w
      end
      table.insert(cur, string.sub(line, start))
      rows = math.max(1, math.ceil(acc / CHUNK_COLS))
    else
      local r = math.max(1, math.ceil(n / CHUNK_COLS))
      if rows + r > CHUNK_ROWS then
        flush()
      end
      table.insert(cur, line)
      rows += r
    end
  end
  flush()
  return out
end

local function monoText(s)
  local labels = {}
  for i, part in ipairs(textChunks(s or "")) do
    labels[i] = ui.label({ text = part, fontFamily = "monospace", maxWidth = MONO_WIDTH, maxLines = RENDER_LINE_CAP })
  end
  return ui.column({ gap = 0 }, labels)
end

local function field(label, child)
  return ui.column({ gap = 4 }, {
    ui.label({ text = label, fontSize = 12, color = "on_surface_variant" }),
    child,
  })
end

local function providerCard(profile)
  local isActive = config ~= nil and config.id == profile.id
  local isEditing = form.editingId == profile.id
  local actions = {}
  if not isActive then
    table.insert(actions, ui.button({
      text = "Use",
      variant = "primary",
      controlSize = "sm",
      enabled = not form.saving,
      onClick = function()
        switchProfile(profile.id, true)
      end,
    }))
  end
  table.insert(actions, ui.button({
    text = isEditing and "Editing" or "Edit",
    variant = isEditing and "outline" or "ghost",
    controlSize = "sm",
    enabled = not form.saving and not isEditing,
    onClick = function()
      loadFormForProfile(profile)
      render()
    end,
  }))
  table.insert(actions, ui.button({
    text = "Delete",
    variant = "ghost",
    controlSize = "sm",
    enabled = not form.saving,
    onClick = function()
      deleteProfile(profile.id)
    end,
  }))
  return ui.column({
    key = "profile-" .. profile.id,
    gap = 4,
    padding = 10,
    radius = 10,
    fill = "surface_container_high",
    border = isActive and "primary" or nil,
    borderWidth = isActive and 1 or nil,
  }, {
    ui.row({ gap = 8, align = "center" }, {
      ui.label({ text = Config.profileLabel(profile), fontWeight = "bold", flexGrow = 1, maxLines = 1 }),
      ui.label({
        text = isActive and "Active" or (Config.LABELS[profile.provider] or profile.provider),
        fontSize = 12,
        color = isActive and "primary" or "on_surface_variant",
      }),
    }),
    ui.label({
      text = (Config.LABELS[profile.provider] or profile.provider) .. " · " .. Config.destination(profile) .. " · " .. profile.model,
      fontSize = 12,
      color = "on_surface_variant",
      maxWidth = 480,
      maxLines = 1,
    }),
    ui.row({ gap = 8 }, actions),
  })
end

local function renderSetup()
  local provider = providerKey()
  local hasProfiles = store ~= nil and #store.profiles > 0
  local children = {
    ui.label({
      text = hasProfiles and "Providers & settings" or "Set up your agent",
      fontSize = 16,
      fontWeight = "bold",
      color = "primary",
    }),
    ui.markdown({ text = "Connect one or more LLMs. These settings stay on this computer, readable only by you." }),
  }
  if configNotice then
    table.insert(children, ui.label({ text = configNotice, color = "error", maxWidth = 500 }))
  end
  if hasProfiles then
    table.insert(children, ui.row({ gap = 8, align = "center" }, {
      ui.label({ text = "Configured providers", fontWeight = "bold", flexGrow = 1 }),
      ui.button({
        text = "Add provider",
        glyph = "plus",
        variant = "outline",
        controlSize = "sm",
        enabled = not form.saving,
        onClick = function()
          loadFormForProfile(nil)
          render()
        end,
      }),
    }))
    for _, profile in ipairs(store.profiles) do
      table.insert(children, providerCard(profile))
    end
    table.insert(children, ui.separator({}))
    table.insert(children, ui.label({
      text = form.editingId and "Edit provider" or "Add provider",
      fontWeight = "bold",
    }))
  end
  table.insert(children, field("Name (optional)", ui.input({
    key = "name-" .. form.rev,
    value = form.name,
    placeholder = "e.g. Home LAN, Gemini, Claude",
    onChange = function(v)
      form.name = v
    end,
  })))
  table.insert(children, field("Provider", ui.select({
    key = "provider-" .. form.rev,
    options = { Config.LABELS.openai, Config.LABELS.anthropic, Config.LABELS.gemini },
    selectedIndex = form.providerIndex,
    onChange = onProvider,
  })))
  table.insert(children, field("Host URL", ui.input({
    key = "host-" .. form.rev,
    value = form.host,
    placeholder = Config.DEFAULT_HOSTS[provider],
    onChange = function(v)
      form.host = v
    end,
  })))
  table.insert(children, field("Model", ui.input({
    key = "model-" .. form.rev,
    value = form.model,
    placeholder = Config.MODEL_HINTS[provider],
    onChange = function(v)
      form.model = v
    end,
  })))
  table.insert(children, field(Config.requiresToken(provider) and "API token" or "API token (optional for local servers)", ui.input({
    key = "token-" .. form.rev,
    value = form.token,
    password = true,
    onChange = function(v)
      form.token = v
    end,
    onSubmit = save,
  })))
  table.insert(children, ui.markdown({ text = "_" .. LIMITS_TEXT .. "_" }))
  if form.error then
    table.insert(children, ui.label({ text = form.error, color = "error", maxWidth = 500 }))
  end
  local buttons = { ui.spacer({ flexGrow = 1 }) }
  if config then
    table.insert(buttons, ui.button({
      text = "Cancel",
      variant = "ghost",
      onClick = function()
        form.saving = false
        form.saveGen += 1
        view = "chat"
        render()
      end,
    }))
  end
  table.insert(buttons, ui.button({
    text = form.saving and "Testing…" or "Save",
    variant = "primary",
    enabled = not form.saving,
    onClick = save,
  }))
  table.insert(children, ui.row({ gap = 8, align = "center" }, buttons))
  return ui.scroll({ flexGrow = 1 }, { ui.column({ gap = 12, padding = 16 }, children) })
end

local function toolCard(item)
  local flagged = item.rule ~= nil
  local rows = {
    ui.row({ gap = 8, align = "center" }, {
      ui.glyph({ name = item.glyph or "tool", size = 16, color = flagged and "error" or "primary" }),
      ui.label({ text = item.title or item.name, fontWeight = "bold", flexGrow = 1 }),
      ui.label({ text = STATE_LABELS[item.state] or item.state, fontSize = 12, color = "on_surface_variant" }),
    }),
    monoText(item.body),
  }
  if item.state == "refused" then
    table.insert(rows, ui.label({ text = "Refused automatically: protected location (" .. item.rule .. ").", color = "error", maxWidth = 480 }))
  elseif item.state == "invalid" then
    table.insert(rows, ui.label({ text = item.sent, color = "error", maxWidth = 480 }))
  elseif flagged then
    table.insert(rows, ui.label({ text = "Sensitive location: " .. item.rule .. ". Its output will be held for your review.", color = "error", maxWidth = 480 }))
  end

  if item.state == "pending" then
    local buttons = {
      ui.button({ text = "Run", glyph = "player-play", variant = "primary", onClick = function() agent:approve(item.id) end }),
      ui.button({ text = "Skip", variant = "outline", onClick = function() agent:skip(item.id) end }),
    }
    if item.canTerminal then
      table.insert(buttons, ui.button({
        text = "Open in terminal",
        variant = "ghost",
        onClick = function()
          if noctalia.runInTerminal(item.args.command) then
            agent:handOff(item.id)
            -- An attached panel holds the keyboard exclusively on Niri, so
            -- the new terminal could not be typed into while it stays open.
            -- The runtime and chat persist across close.
            panel.close()
          else
            noctalia.notifyError("Could not open a terminal", "Set $TERMINAL or install a terminal emulator. The command was not run.")
          end
        end,
      }))
    end
    table.insert(rows, ui.row({ gap = 8 }, buttons))
  elseif item.state == "review" then
    local reason = #item.kinds > 0 and ("Possible secrets found: " .. table.concat(item.kinds, ", ") .. ".") or "Output from a sensitive location."
    table.insert(rows, ui.label({ text = reason .. " Choose what the model receives. Redacted version:", maxWidth = 480 }))
    table.insert(rows, monoText(item.scrubbed))
    local showFull = fullShown[item.id] == true
    table.insert(rows, ui.button({
      text = showFull and "Hide full output" or "Show full output",
      variant = "ghost",
      controlSize = "sm",
      onClick = function()
        fullShown[item.id] = not showFull
        render()
      end,
    }))
    if showFull then
      table.insert(rows, ui.label({ text = "Full output (what Send full sends):", maxWidth = MONO_WIDTH }))
      table.insert(rows, monoText(item.output))
    end
    table.insert(rows, ui.row({ gap = 8 }, {
      ui.button({ text = "Send redacted", variant = "primary", onClick = function() agent:decide(item.id, "redacted") end }),
      ui.button({ text = "Send full", variant = "destructive", onClick = function() agent:decide(item.id, "full") end }),
      ui.button({ text = "Don't send", variant = "outline", onClick = function() agent:decide(item.id, "withhold") end }),
    }))
  elseif item.sent and item.state ~= "invalid" and item.state ~= "refused" then
    local open = expanded[item.id] == true
    table.insert(rows, ui.button({
      text = open and "Hide what was sent" or "Show what was sent",
      variant = "ghost",
      controlSize = "sm",
      onClick = function()
        expanded[item.id] = not open
        render()
      end,
    }))
    if open then
      table.insert(rows, monoText(item.sent))
    end
  end

  return ui.column({
    key = "item-" .. item.id,
    gap = 8,
    padding = 10,
    radius = 10,
    fill = "surface_container_high",
    border = flagged and "error" or nil,
    borderWidth = flagged and 1 or nil,
  }, rows)
end

local function messageNode(item, isLast)
  if item.kind == "user" then
    return ui.column({ key = "item-" .. item.id, padding = 10, radius = 10, fill = "primary_container" }, {
      ui.markdown({ text = item.text }),
    })
  elseif item.kind == "assistant" then
    return ui.column({ key = "item-" .. item.id, paddingH = 2 }, {
      ui.markdown({ text = item.text ~= "" and item.text or "…" }),
    })
  elseif item.kind == "tool" then
    return toolCard(item)
  elseif item.kind == "error" then
    local buttons = {}
    if isLast and item.retry and agent.status == "idle" then
      table.insert(buttons, ui.button({ text = "Retry", variant = "primary", onClick = function() agent:retry() end }))
    end
    if item.auth then
      table.insert(buttons, ui.button({ text = "Check settings", variant = "outline", onClick = function()
        openSetup()
        render()
      end }))
    end
    return ui.column({ key = "item-" .. item.id, gap = 8, padding = 10, radius = 10, fill = "error_container" }, {
      ui.label({ text = Redact.scrubLiterals(item.text, allSecrets()), color = "on_error_container", maxWidth = 480 }),
      ui.row({ gap = 8 }, buttons),
    })
  end
  local children = { ui.label({ text = item.text, fontSize = 12, color = "on_surface_variant", maxWidth = 480 }) }
  if isLast and agent.status == "limit" then
    table.insert(children, ui.button({ text = "Continue", variant = "primary", onClick = function() agent:continue() end }))
  end
  return ui.column({ key = "item-" .. item.id, gap = 6 }, children)
end

local function submit(text)
  text = text or draft
  if agent:send(text) then
    draft = ""
    composerRev += 1
    scrollRev += 1
    render()
  end
end

local function newChat()
  agent:newChat()
  expanded, fullShown = {}, {}
  draft = ""
  composerRev += 1
  render()
  publishStatus()
end

local function renderChat()
  local local_ = Config.isLoopback(config.host)
  local multi = store ~= nil and #store.profiles > 1
  local headerItems = {
    ui.glyph({ name = "robot", size = 18, color = "primary" }),
    ui.label({ text = "Agent", fontWeight = "bold" }),
  }
  if not multi then
    table.insert(headerItems, ui.label({
      text = Config.destination(config) .. " · " .. config.model,
      fontSize = 12,
      color = local_ and "primary" or "tertiary",
      maxWidth = 260, -- leaves room for the title and the three header buttons
      maxLines = 1,
    }))
  end
  table.insert(headerItems, ui.spacer({ flexGrow = 1 }))
  table.insert(headerItems, ui.button({ glyph = "plus", variant = "ghost", tooltip = "New chat", onClick = newChat }))
  table.insert(headerItems, ui.button({ glyph = "settings", variant = "ghost", tooltip = "Providers & settings", onClick = function()
    openSetup()
    render()
  end }))
  table.insert(headerItems, ui.button({ glyph = "x", variant = "ghost", tooltip = "Close", onClick = function() panel.close() end }))
  local header = ui.row({ gap = 8, align = "center" }, headerItems)

  local topRows = { header }
  if multi then
    local options = {}
    local activeIdx = 1
    for i, p in ipairs(store.profiles) do
      table.insert(options, Config.profileLabel(p))
      if p.id == config.id then
        activeIdx = i
      end
    end
    table.insert(topRows, ui.row({ gap = 8, align = "center" }, {
      ui.select({
        key = "active-profile-" .. profileSelectRev,
        options = options,
        selectedIndex = activeIdx - 1,
        onChange = function(idx)
          local target = store and store.profiles[(tonumber(idx) or 0) + 1]
          if target then
            switchProfile(target.id, false)
          end
        end,
      }),
      ui.label({
        text = Config.destination(config) .. " · " .. config.model,
        fontSize = 12,
        color = local_ and "primary" or "tertiary",
        maxWidth = 240,
        maxLines = 1,
      }),
    }))
  end
  table.insert(topRows, ui.separator({}))

  local nodes = {}
  if #agent.items == 0 then
    table.insert(nodes, ui.markdown({ text = "Ask me to inspect, configure, or extend this machine—for example "
      .. "*\"move Firefox to workspace 2\"*, *\"spin up an Ubuntu VM with quickemu\"*, or *\"why is my disk full?\"*. "
      .. "Safe file reads run automatically; commands and edits wait for your approval." }))
  end
  for i, item in ipairs(agent.items) do
    table.insert(nodes, messageNode(item, i == #agent.items))
  end

  local footer = {}
  if agent:isBusy() then
    table.insert(footer, ui.row({ gap = 8, align = "center" }, {
      ui.label({ text = agent.status == "streaming" and "Thinking…" or "Running…", color = "on_surface_variant", flexGrow = 1 }),
      ui.button({ text = "Stop", glyph = "player-stop", variant = "destructive", controlSize = "sm", tooltip = STOP_TOOLTIP, onClick = function() agent:stop() end }),
    }))
  elseif agent:needsUser() then
    local footerRow = {
      ui.label({ text = "Waiting for you.", color = "on_surface_variant", flexGrow = 1 }),
    }
    if agent:pendingCount() >= 2 then
      table.insert(footerRow, ui.button({ text = "Run all", glyph = "player-play", variant = "primary", controlSize = "sm", onClick = function() agent:approveAll() end }))
      table.insert(footerRow, ui.button({ text = "Skip all", variant = "outline", controlSize = "sm", onClick = function() agent:skipAll() end }))
    end
    table.insert(footerRow, ui.button({ text = "Stop", variant = "outline", controlSize = "sm", tooltip = STOP_TOOLTIP, onClick = function() agent:stop() end }))
    table.insert(footer, ui.row({ gap = 8, align = "center" }, footerRow))
  end
  local idle = agent.status == "idle"
  table.insert(footer, ui.input({
    key = "composer-" .. composerRev,
    value = draft, -- seeds a re-created composer, so unsent text survives close/open
    multiline = true,
    submitOnEnter = true,
    height = 76,
    focus = true,
    enabled = idle,
    placeholder = idle and "Ask the agent… (Enter sends, Shift+Enter adds a line)" or "Waiting for the current request…",
    onChange = function(v)
      draft = v
    end,
    onSubmit = submit,
  }))

  table.insert(topRows, ui.scroll({ flexGrow = 1, gap = 10, stickToBottom = true, scrollToBottomRev = scrollRev }, nodes))
  table.insert(topRows, ui.column({ gap = 8 }, footer))
  return ui.column({ gap = 10, padding = 12, flexGrow = 1 }, topRows)
end

render = function()
  if view == "setup" or config == nil or agent == nil then
    panel.render(renderSetup())
  else
    panel.render(renderChat())
  end
end

function onOpen(_context)
  local hadConfig = config ~= nil
  if not hadConfig then
    loadConfig()
  elseif view == "chat" and agent and agent.status == "idle" and #agent.items == 0 then
    local diskRaw = noctalia.readFile(CONFIG_PATH)
    if diskRaw ~= lastRawConfig then
      loadConfig()
      if config then
        profileSelectRev += 1
        makeAgent()
      else
        agent = nil
      end
    end
  end
  if config == nil then
    if view ~= "setup" or form.rev == 0 then
      openSetup()
    end
  else
    if agent == nil then
      makeAgent()
    end
    -- Stay in setup only if the user opened it over a working config;
    -- a config that appeared since the last open shows the chat.
    if not (view == "setup" and hadConfig) then
      view = "chat"
    end
  end
  render()
  publishStatus()
end

loadConfig()
if config then
  view = "chat"
  makeAgent()
end
publishStatus()

-- The runtime is going away: drop the published status so the bar icon
-- falls back to checking the saved settings instead of showing a stale state.
function onExit(_signal, _reason)
  noctalia.state.set("status", nil)
end
