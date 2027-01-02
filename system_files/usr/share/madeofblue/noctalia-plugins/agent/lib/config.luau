--!nonstrict
-- Agent connection settings: defaults, validation and (de)serialisation.
-- Supports multiple named provider profiles while remaining backwards
-- compatible with legacy single-provider config.json files.
-- Pure module: no require, no noctalia.* (see the plan's conventions).
local M = {}

M.PROVIDERS = { "openai", "anthropic", "gemini" } -- 0-based index in panel.luau ui.select
M.LABELS = { openai = "OpenAI-compatible", anthropic = "Anthropic", gemini = "Gemini" }
M.DEFAULT_HOSTS = {
  openai = "http://aipro.lan:11435/v1",
  anthropic = "https://api.anthropic.com",
  gemini = "https://generativelanguage.googleapis.com",
}
M.MODEL_HINTS = {
  openai = "auto-detected from /v1/models, or e.g. local",
  anthropic = "e.g. claude-sonnet-5-5",
  gemini = "e.g. gemini-2.5-flash",
}

local LOOPBACK = { ["localhost"] = true, ["127.0.0.1"] = true, ["::1"] = true }

local function isPrivateIpv4(host)
  local a, b, c, d = string.match(host, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  if not a or a > 255 or b > 255 or c > 255 or d > 255 then
    return false
  end
  return a == 10
    or a == 127
    or (a == 192 and b == 168)
    or (a == 172 and b >= 16 and b <= 31)
    or (a == 100 and b >= 64 and b <= 127)
end

local function isPrivateHost(host)
  if not host or host == "" then
    return false
  end
  if LOOPBACK[host] or isPrivateIpv4(host) then
    return true
  end
  return string.match(host, "%.lan$") ~= nil
    or string.match(host, "%.local$") ~= nil
    or string.match(host, "%.home%.arpa$") ~= nil
    or string.match(host, "%.internal$") ~= nil
end

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

function M.providerIndex(provider)
  for i, key in ipairs(M.PROVIDERS) do
    if key == provider then
      return i - 1
    end
  end
  return 0
end

function M.requiresToken(provider)
  return provider == "anthropic" or provider == "gemini"
end

-- Returns the lower-cased scheme and host name of a URL, or nil.
function M.parseHost(url)
  local scheme, rest = string.match(url or "", "^(%a[%w+.-]*)://(.+)$")
  if not scheme then
    return nil
  end
  local authority = string.match(rest, "^([^/?#]+)")
  if not authority then
    return nil
  end
  authority = string.gsub(authority, "^.*@", "")
  local host = string.match(authority, "^%[([^%]]+)%]") or string.match(authority, "^([^:]+)")
  if not host or host == "" then
    return nil
  end
  return string.lower(scheme), string.lower(host)
end

function M.isLoopback(url)
  local _, host = M.parseHost(url)
  return isPrivateHost(host)
end

function M.normalize(cfg)
  cfg = type(cfg) == "table" and cfg or {}
  return {
    id = trim(cfg.id),
    name = trim(cfg.name),
    provider = trim(cfg.provider),
    host = (string.gsub(trim(cfg.host), "/+$", "")),
    model = trim(cfg.model),
    token = trim(cfg.token),
  }
end

-- Returns a list of problems; empty when the settings are usable.
function M.validate(cfg)
  local errors = {}
  if not M.LABELS[cfg.provider] then
    table.insert(errors, "Choose a provider.")
  end
  local scheme, host = M.parseHost(cfg.host)
  if not scheme then
    table.insert(errors, "Host must be a URL such as https://api.example.com.")
  elseif scheme == "http" then
    if not isPrivateHost(host) then
      table.insert(errors, "Plain http is only allowed for localhost or private LAN hosts; use https.")
    end
  elseif scheme ~= "https" then
    table.insert(errors, "Host must use https (or http for localhost/LAN).")
  end
  if cfg.model == "" then
    table.insert(errors, "Enter a model name.")
  elseif cfg.provider == "gemini" then
    local modelName = string.gsub(cfg.model, "^models/", "")
    if modelName == "" or string.find(modelName, "[/?#%s]") then
      table.insert(errors, "Gemini model name contains invalid URL characters.")
    end
  end
  if cfg.provider == "anthropic" and cfg.token == "" then
    table.insert(errors, "Anthropic needs an API token.")
  elseif cfg.provider == "gemini" and cfg.token == "" then
    table.insert(errors, "Gemini needs an API token.")
  end
  -- These go into the URL and HTTP headers; CR/LF would inject headers.
  for _, field in ipairs({
    { "Name", cfg.name },
    { "Host", cfg.host },
    { "Model", cfg.model },
    { "Token", cfg.token },
  }) do
    if type(field[2]) == "string" and string.find(field[2], "%c") then
      table.insert(errors, field[1] .. " contains invalid characters.")
    end
  end
  return errors
end

function M.makeId(cfg, used)
  used = used or {}
  local seed = (cfg.name and cfg.name ~= "") and cfg.name or ((cfg.provider and cfg.provider ~= "") and cfg.provider or "profile")
  local base = string.lower(seed)
  base = string.gsub(base, "[^%w]+", "-")
  base = string.gsub(base, "^%-+", "")
  base = string.gsub(base, "%-+$", "")
  if base == "" then
    base = "profile"
  end
  if not used[base] then
    return base
  end
  local n = 2
  while used[base .. "-" .. tostring(n)] do
    n += 1
  end
  return base .. "-" .. tostring(n)
end

local function cloneProfile(p)
  return {
    id = p.id,
    name = p.name or "",
    provider = p.provider,
    host = p.host,
    model = p.model,
    token = p.token,
  }
end

-- Decodes either a multi-profile store ({ active, profiles }) or a legacy
-- single-profile object ({ provider, host, model, token }).
-- Returns store, or nil and a reason ("missing", "not valid JSON", or a validation error).
function M.decodeAll(raw, json)
  if raw == nil or raw == "" then
    return nil, "missing"
  end
  local ok, data = pcall(json.decode, raw)
  if not ok or type(data) ~= "table" then
    return nil, "not valid JSON"
  end
  if type(data.profiles) == "table" then
    if #data.profiles == 0 then
      return nil, "no providers configured"
    end
    local profiles, used = {}, {}
    for _, entry in ipairs(data.profiles) do
      if type(entry) ~= "table" then
        return nil, "invalid provider entry"
      end
      local cfg = M.normalize(entry)
      local errors = M.validate(cfg)
      if #errors > 0 then
        return nil, errors[1]
      end
      if cfg.id == "" or used[cfg.id] then
        cfg.id = M.makeId(cfg, used)
      end
      used[cfg.id] = true
      table.insert(profiles, cfg)
    end
    local active = trim(data.active)
    if active == "" or not used[active] then
      active = profiles[1].id
    end
    return { active = active, profiles = profiles }
  end
  local cfg = M.normalize(data)
  local errors = M.validate(cfg)
  if #errors > 0 then
    return nil, errors[1]
  end
  if cfg.id == "" then
    cfg.id = M.makeId(cfg, {})
  end
  return { active = cfg.id, profiles = { cfg } }
end

function M.encodeAll(store, json)
  local profiles = {}
  for _, p in ipairs((store and store.profiles) or {}) do
    table.insert(profiles, cloneProfile(p))
  end
  return json.encode({ active = store and store.active or "", profiles = profiles }, true)
end

function M.findProfile(store, id)
  if not store or type(store.profiles) ~= "table" then
    return nil, nil
  end
  for i, p in ipairs(store.profiles) do
    if p.id == id then
      return p, i
    end
  end
  return nil, nil
end

function M.activeProfile(store)
  if not store or type(store.profiles) ~= "table" or #store.profiles == 0 then
    return nil, nil
  end
  local p, idx = M.findProfile(store, store.active)
  if p then
    return p, idx
  end
  return store.profiles[1], 1
end

function M.setActive(store, id)
  if not store or type(store.profiles) ~= "table" then
    return store
  end
  local p = M.findProfile(store, id)
  if not p then
    return store
  end
  local profiles = {}
  for _, item in ipairs(store.profiles) do
    table.insert(profiles, cloneProfile(item))
  end
  return { active = id, profiles = profiles }
end

function M.upsertProfile(store, cfg, makeActive)
  local norm = M.normalize(cfg)
  local profiles, used = {}, {}
  local replacedIndex = nil
  for i, item in ipairs((store and store.profiles) or {}) do
    local copy = cloneProfile(item)
    table.insert(profiles, copy)
    used[copy.id] = true
    if norm.id ~= "" and copy.id == norm.id then
      replacedIndex = i
    end
  end
  if replacedIndex then
    profiles[replacedIndex] = cloneProfile(norm)
  else
    if norm.id == "" or used[norm.id] then
      norm.id = M.makeId(norm, used)
    end
    table.insert(profiles, cloneProfile(norm))
  end
  local saved = replacedIndex and profiles[replacedIndex] or profiles[#profiles]
  local active = store and store.active or nil
  if makeActive ~= false or not active then
    active = saved.id
  end
  local validActive = false
  for _, item in ipairs(profiles) do
    if item.id == active then
      validActive = true
      break
    end
  end
  if not validActive then
    active = saved.id
  end
  return { active = active, profiles = profiles }, saved
end

function M.removeProfile(store, id)
  if not store or type(store.profiles) ~= "table" then
    return nil
  end
  local profiles = {}
  for _, item in ipairs(store.profiles) do
    if item.id ~= id then
      table.insert(profiles, cloneProfile(item))
    end
  end
  if #profiles == 0 then
    return nil
  end
  local active = store.active
  local found = false
  for _, item in ipairs(profiles) do
    if item.id == active then
      found = true
      break
    end
  end
  if not found then
    active = profiles[1].id
  end
  return { active = active, profiles = profiles }
end

function M.allTokens(store)
  local tokens, seen = {}, {}
  for _, item in ipairs((store and store.profiles) or {}) do
    if type(item.token) == "string" and item.token ~= "" and not seen[item.token] then
      seen[item.token] = true
      table.insert(tokens, item.token)
    end
  end
  return tokens
end

-- Returns the active profile, or nil and a reason.
function M.decode(raw, json)
  local store, err = M.decodeAll(raw, json)
  if not store then
    return nil, err
  end
  return M.activeProfile(store)
end

function M.encode(cfg, json)
  return json.encode({ provider = cfg.provider, host = cfg.host, model = cfg.model, token = cfg.token }, true)
end

function M.destination(cfg)
  local _, host = M.parseHost(cfg.host)
  if host and LOOPBACK[host] then
    return "Local"
  elseif isPrivateHost(host) then
    return "LAN: " .. host
  end
  return "Remote: " .. (host or "?")
end

function M.profileLabel(cfg)
  if cfg.name and cfg.name ~= "" then
    return cfg.name
  end
  if cfg.provider == "openai" then
    return M.destination(cfg) .. " · " .. cfg.model
  end
  return (M.LABELS[cfg.provider] or cfg.provider) .. " · " .. cfg.model
end

return M
