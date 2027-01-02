--!nonstrict
local T = require("../support/t")
local json = require("../support/json")
local Config = require("../../../system_files/usr/share/madeofblue/noctalia-plugins/agent/lib/config")

local function cfg(t)
  return Config.normalize({
    id = t.id,
    name = t.name,
    provider = t.provider or "openai",
    host = t.host or "https://api.openai.com/v1",
    model = t.model or "gpt-test",
    token = t.token or "sk-test",
  })
end

T.describe("config", function()
  T.it("trims fields and strips trailing slashes", function()
    local c = cfg({ host = "  https://api.openai.com/v1/  ", model = " m " })
    T.eq(c.host, "https://api.openai.com/v1")
    T.eq(c.model, "m")
    T.eq(#Config.validate(c), 0)
  end)

  T.it("allows plain http only for loopback and private LAN hosts", function()
    T.eq(#Config.validate(cfg({ host = "http://localhost:11434/v1", token = "" })), 0)
    T.eq(#Config.validate(cfg({ host = "http://127.0.0.1:1234/v1", token = "" })), 0)
    T.eq(#Config.validate(cfg({ host = "http://[::1]:8080/v1", token = "" })), 0)
    T.eq(#Config.validate(cfg({ host = "http://aipro.lan:11435/v1", token = "" })), 0)
    T.eq(#Config.validate(cfg({ host = "http://192.168.1.50:11435/v1", token = "" })), 0)
    T.eq(#Config.validate(cfg({ host = "http://10.8.0.1:11435/v1", token = "" })), 0)
    T.contains(Config.validate(cfg({ host = "http://example.com/v1" }))[1], "localhost")
  end)

  T.it("rejects other schemes and non-URLs", function()
    T.contains(Config.validate(cfg({ host = "ftp://example.com" }))[1], "https")
    T.contains(Config.validate(cfg({ host = "example.com" }))[1], "URL")
  end)

  T.it("requires a model and a known provider", function()
    T.contains(table.concat(Config.validate(cfg({ model = "" })), "\n"), "model")
    T.contains(table.concat(Config.validate(cfg({ provider = "nope" })), "\n"), "provider")
  end)

  T.it("requires a token for Anthropic and Gemini but not for OpenAI-compatible", function()
    T.contains(Config.validate(cfg({ provider = "anthropic", host = "https://api.anthropic.com", token = "" }))[1], "token")
    T.contains(Config.validate(cfg({ provider = "gemini", host = "https://generativelanguage.googleapis.com", model = "gemini-2.5-flash", token = "" }))[1], "token")
    T.eq(#Config.validate(cfg({ provider = "gemini", host = "https://generativelanguage.googleapis.com", model = "gemini-2.5-flash", token = "AIzaTest" })), 0)
    T.eq(#Config.validate(cfg({ token = "" })), 0)
  end)

  T.it("rejects unsafe URL characters in Gemini model names", function()
    local errs = Config.validate(cfg({
      provider = "gemini",
      host = "https://generativelanguage.googleapis.com",
      model = "gemini-2.5-flash?key=evil",
      token = "AIzaTest",
    }))
    T.contains(table.concat(errs, "\n"), "invalid URL characters")
    T.eq(#Config.validate(cfg({
      provider = "gemini",
      host = "https://generativelanguage.googleapis.com",
      model = "models/gemini-2.5-flash",
      token = "AIzaTest",
    })), 0)
  end)

  T.it("rejects control characters that could inject headers", function()
    T.contains(table.concat(Config.validate(cfg({ host = "https://a.example.com/v1\r\nX-Evil: 1" })), "\n"), "Host contains invalid characters")
    T.contains(table.concat(Config.validate(cfg({ model = "m\nX-Evil: 1" })), "\n"), "Model contains invalid characters")
    T.contains(table.concat(Config.validate(cfg({ token = "sk-a\r\nX-Evil: 1" })), "\n"), "Token contains invalid characters")
    T.contains(table.concat(Config.validate(cfg({ token = "sk-a\tb" })), "\n"), "Token contains invalid characters")
  end)

  T.it("round-trips through JSON", function()
    local c = cfg({ token = "secret-token" })
    local back = Config.decode(Config.encode(c, json), json)
    T.eq(back.provider, "openai")
    T.eq(back.token, "secret-token")
  end)

  T.it("reports unreadable and invalid saved settings", function()
    local none, err1 = Config.decode(nil, json)
    T.eq(none, nil)
    T.eq(err1, "missing")
    local bad, err2 = Config.decode("{not json", json)
    T.eq(bad, nil)
    T.eq(err2, "not valid JSON")
    local invalid, err3 = Config.decode('{"provider":"openai","host":"x","model":"m","token":""}', json)
    T.eq(invalid, nil)
    T.contains(err3, "URL")
  end)

  T.it("labels loopback hosts Local, LAN hosts LAN, and others Remote", function()
    T.eq(Config.destination(cfg({ host = "http://localhost:11434/v1" })), "Local")
    T.eq(Config.destination(cfg({ host = "http://aipro.lan:11435/v1" })), "LAN: aipro.lan")
    T.eq(Config.destination(cfg({ host = "https://API.example.com/v1" })), "Remote: api.example.com")
  end)

  T.it("migrates legacy single-provider JSON into a multi-profile store", function()
    local legacy = Config.encode(cfg({ host = "http://aipro.lan:11435/v1", model = "qwen3", token = "" }), json)
    local store = Config.decodeAll(legacy, json)
    T.eq(#store.profiles, 1)
    T.eq(store.active, store.profiles[1].id)
    T.eq(store.profiles[1].model, "qwen3")
  end)

  T.it("manages multiple profiles with upsert, switch, remove, and token collection", function()
    local s1, p1 = Config.upsertProfile(nil, {
      name = "Home LAN",
      provider = "openai",
      host = "http://aipro.lan:11435/v1",
      model = "qwen3",
      token = "lan-secret-123456",
    }, true)
    T.eq(p1.id, "home-lan")
    local s2, p2 = Config.upsertProfile(s1, {
      name = "Gemini",
      provider = "gemini",
      host = "https://generativelanguage.googleapis.com",
      model = "gemini-2.5-flash",
      token = "AIzaSecret12345678901234567890123456789",
    }, true)
    T.eq(#s2.profiles, 2)
    T.eq(s2.active, p2.id)

    -- Round-trips through encodeAll / decodeAll and decode returns active profile
    local raw = Config.encodeAll(s2, json)
    local decoded = Config.decodeAll(raw, json)
    T.eq(#decoded.profiles, 2)
    T.eq(decoded.active, p2.id)
    T.eq(Config.decode(raw, json).provider, "gemini")

    -- allTokens includes every configured provider's token
    local tokens = Config.allTokens(decoded)
    T.eq(#tokens, 2)

    -- Switching active profile
    local switched = Config.setActive(decoded, p1.id)
    T.eq(Config.activeProfile(switched).id, p1.id)

    -- Editing in place keeps id and count
    local edited = Config.upsertProfile(switched, {
      id = p2.id,
      name = "Gemini Pro",
      provider = "gemini",
      host = "https://generativelanguage.googleapis.com",
      model = "gemini-2.5-pro",
      token = "AIzaSecret12345678901234567890123456789",
    }, true)
    T.eq(#edited.profiles, 2)
    T.eq(Config.activeProfile(edited).model, "gemini-2.5-pro")

    -- Removing active profile falls back to remaining profile, then nil when empty
    local reduced = Config.removeProfile(edited, p2.id)
    T.eq(#reduced.profiles, 1)
    T.eq(reduced.active, p1.id)
    T.eq(Config.removeProfile(reduced, p1.id), nil)
  end)

  T.it("builds readable profile labels with and without custom names", function()
    T.eq(Config.profileLabel(cfg({ name = "My Gemini", provider = "gemini", model = "gemini-2.5-flash" })), "My Gemini")
    T.eq(Config.profileLabel(cfg({ name = "", provider = "gemini", model = "gemini-2.5-flash" })), "Gemini · gemini-2.5-flash")
    T.eq(Config.profileLabel(cfg({ name = "", provider = "openai", host = "http://aipro.lan:11435/v1", model = "qwen3" })), "LAN: aipro.lan · qwen3")
  end)
end)

return true
