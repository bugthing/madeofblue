--!nonstrict
-- Google Gemini native REST API adapter (streamGenerateContent?alt=sse and
-- generateContent, authenticated via x-goog-api-key). Preserves thought
-- signatures on model parts so Gemini 2.5 and Gemini 3+ multi-turn tool calls
-- round-trip intact. Pure module: no require, no noctalia.*.
local M = {}

local function stripModelPrefix(model)
  return (string.gsub(model or "", "^models/", ""))
end

local function headers(cfg, stream)
  local h = {
    "Content-Type: application/json",
    stream and "Accept: text/event-stream" or "Accept: application/json",
  }
  if cfg.token ~= "" then
    table.insert(h, "x-goog-api-key: " .. cfg.token)
  end
  return h
end

local function decodeArgsObject(argsJson, json)
  if type(argsJson) ~= "string" or argsJson == "" then
    return nil
  end
  local ok, args = pcall(json.decode, argsJson)
  if not ok or type(args) ~= "table" then
    return { _raw = argsJson }
  end
  if next(args) == nil then
    -- Empty Luau tables can encode as [] in some JSON encoders; Gemini's
    -- functionCall.args is optional, so omit it when empty.
    return nil
  end
  return args
end

-- Gemini expects alternating "user" and "model" turns, so consecutive
-- same-role entries merge.
function M.toWire(history, json)
  local contents = {}
  local function push(role, parts)
    if #parts == 0 then
      return
    end
    local last = contents[#contents]
    if last and last.role == role then
      for _, p in ipairs(parts) do
        table.insert(last.parts, p)
      end
    else
      table.insert(contents, { role = role, parts = parts })
    end
  end

  for _, m in ipairs(history) do
    if m.role == "user" then
      push("user", { { text = m.text } })
    elseif m.role == "assistant" then
      if type(m.parts) == "table" and #m.parts > 0 then
        push("model", m.parts)
      else
        local parts = {}
        if type(m.text) == "string" and string.find(m.text, "%S") then
          table.insert(parts, { text = m.text })
        end
        for _, c in ipairs(m.toolCalls or {}) do
          local fc = { name = c.name }
          if type(c.providerId) == "string" and c.providerId ~= "" then
            fc.id = c.providerId
          end
          local args = decodeArgsObject(c.argsJson, json)
          if args then
            fc.args = args
          end
          local part = { functionCall = fc }
          if type(c.thoughtSignature) == "string" and c.thoughtSignature ~= "" then
            part.thoughtSignature = c.thoughtSignature
          end
          table.insert(parts, part)
        end
        if #parts == 0 then
          table.insert(parts, { text = "(no reply)" })
        end
        push("model", parts)
      end
    elseif m.role == "tool_results" then
      local parts = {}
      for _, r in ipairs(m.results or {}) do
        local fr = {
          name = r.name,
          response = { output = r.content },
        }
        if type(r.providerId) == "string" and r.providerId ~= "" then
          fr.id = r.providerId
        end
        table.insert(parts, { functionResponse = fr })
      end
      push("user", parts)
    end
  end
  return contents
end

function M.buildRequest(cfg, system, history, schemas, json)
  local declarations = {}
  for _, s in ipairs(schemas or {}) do
    table.insert(declarations, {
      name = s.name,
      description = s.description,
      parameters = s.parameters,
    })
  end
  local payload = {
    systemInstruction = { parts = { { text = system } } },
    contents = M.toWire(history, json),
  }
  if #declarations > 0 then
    payload.tools = { { functionDeclarations = declarations } }
  end
  return {
    url = cfg.host .. "/v1beta/models/" .. stripModelPrefix(cfg.model) .. ":streamGenerateContent?alt=sse",
    method = "POST",
    headers = headers(cfg, true),
    body = json.encode(payload),
  }
end

function M.testRequest(cfg, json)
  return {
    url = cfg.host .. "/v1beta/models/" .. stripModelPrefix(cfg.model) .. ":generateContent",
    method = "POST",
    headers = headers(cfg, false),
    body = json.encode({
      contents = { { role = "user", parts = { { text = "Reply with OK." } } } },
      generationConfig = { maxOutputTokens = 64 },
    }),
  }
end

function M.newStream(json)
  return { json = json, text = "", parts = {}, calls = {}, callSeq = 0, error = nil }
end

function M.applyEvent(st, ev)
  if type(ev.error) == "table" then
    st.error = ev.error.message or "the provider reported an error"
    return
  elseif type(ev.error) == "string" then
    st.error = ev.error
    return
  end
  local cand = type(ev.candidates) == "table" and ev.candidates[1] or nil
  if not cand then
    if type(ev.promptFeedback) == "table" and ev.promptFeedback.blockReason then
      st.error = "Request blocked by Gemini (" .. tostring(ev.promptFeedback.blockReason) .. ")"
    end
    return
  end
  local content = cand.content
  local parts = type(content) == "table" and content.parts or nil
  if type(parts) ~= "table" then
    return
  end
  for _, p in ipairs(parts) do
    local sig = (type(p.thoughtSignature) == "string" and p.thoughtSignature ~= "") and p.thoughtSignature or nil
    if p.thought == true then
      local prev = st.parts[#st.parts]
      local txt = type(p.text) == "string" and p.text or ""
      if prev and prev.thought == true and prev.text ~= nil and not prev.thoughtSignature then
        prev.text ..= txt
        if sig then
          prev.thoughtSignature = sig
        end
      elseif txt ~= "" or sig then
        local part = { thought = true, text = txt }
        if sig then
          part.thoughtSignature = sig
        end
        table.insert(st.parts, part)
      end
    elseif type(p.functionCall) == "table" then
      st.callSeq += 1
      local fc = p.functionCall
      local rawId = (type(fc.id) == "string" and fc.id ~= "") and fc.id or nil
      local argsObj = type(fc.args) == "table" and fc.args or nil
      local argsJson = (argsObj and next(argsObj) ~= nil) and st.json.encode(argsObj) or "{}"
      table.insert(st.calls, {
        id = rawId or ("gemini_call_" .. tostring(st.callSeq)),
        providerId = rawId,
        name = fc.name or "",
        argsJson = argsJson,
        thoughtSignature = sig,
      })
      local wireCall = { name = fc.name or "" }
      if rawId then
        wireCall.id = rawId
      end
      if argsObj and next(argsObj) ~= nil then
        wireCall.args = argsObj
      end
      local wirePart = { functionCall = wireCall }
      if sig then
        wirePart.thoughtSignature = sig
      end
      table.insert(st.parts, wirePart)
    elseif type(p.text) == "string" then
      if p.text ~= "" then
        st.text ..= p.text
      end
      local prev = st.parts[#st.parts]
      if prev and prev.text ~= nil and not prev.thought and not prev.thoughtSignature then
        prev.text ..= p.text
        if sig then
          prev.thoughtSignature = sig
        end
      elseif p.text ~= "" or sig then
        local part = { text = p.text }
        if sig then
          part.thoughtSignature = sig
        end
        table.insert(st.parts, part)
      end
    elseif sig then
      local prev = st.parts[#st.parts]
      if prev and not prev.thoughtSignature then
        prev.thoughtSignature = sig
      else
        table.insert(st.parts, { text = "", thoughtSignature = sig })
      end
    end
  end
end

function M.finish(st)
  return { text = st.text, toolCalls = st.calls, parts = st.parts }
end

return M
