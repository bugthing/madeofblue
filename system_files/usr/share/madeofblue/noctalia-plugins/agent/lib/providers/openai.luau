--!nonstrict
-- OpenAI-compatible Chat Completions adapter (OpenAI, Ollama, LM Studio,
-- OpenRouter, vLLM, ...). Pure module: no require, no noctalia.*.
local M = {}

local function headers(cfg, stream)
  local h = {
    "Content-Type: application/json",
    stream == false and "Accept: application/json" or "Accept: text/event-stream",
  }
  if cfg.token ~= "" then
    table.insert(h, "Authorization: Bearer " .. cfg.token)
  end
  return h
end

function M.toWire(system, history)
  local msgs = { { role = "system", content = system } }
  for _, m in ipairs(history) do
    if m.role == "user" then
      table.insert(msgs, { role = "user", content = m.text })
    elseif m.role == "assistant" then
      local msg = { role = "assistant", content = m.text }
      if m.toolCalls and #m.toolCalls > 0 then
        msg.tool_calls = {}
        for _, c in ipairs(m.toolCalls) do
          local wireCall = { id = c.id, type = "function", ["function"] = { name = c.name, arguments = c.argsJson } }
          if c.extraContent ~= nil then
            wireCall.extra_content = c.extraContent
          end
          table.insert(msg.tool_calls, wireCall)
        end
      end
      table.insert(msgs, msg)
    elseif m.role == "tool_results" then
      for _, r in ipairs(m.results) do
        table.insert(msgs, { role = "tool", tool_call_id = r.id, content = r.content })
      end
    end
  end
  return msgs
end

function M.buildRequest(cfg, system, history, schemas, json)
  local tools = {}
  for _, s in ipairs(schemas) do
    table.insert(tools, { type = "function", ["function"] = { name = s.name, description = s.description, parameters = s.parameters } })
  end
  return {
    url = cfg.host .. "/chat/completions",
    method = "POST",
    headers = headers(cfg),
    body = json.encode({ model = cfg.model, stream = true, messages = M.toWire(system, history), tools = tools }),
  }
end

function M.testRequest(cfg, json)
  return {
    url = cfg.host .. "/chat/completions",
    method = "POST",
    headers = headers(cfg, false),
    body = json.encode({ model = cfg.model, messages = { { role = "user", content = "Reply with OK." } } }),
  }
end

function M.modelsRequest(cfg)
  local h = { "Accept: application/json" }
  if cfg.token ~= "" then
    table.insert(h, "Authorization: Bearer " .. cfg.token)
  end
  return {
    url = cfg.host .. "/models",
    method = "GET",
    headers = h,
  }
end

function M.firstModel(body, json)
  local ok, data = pcall(json.decode, body or "")
  if ok and type(data) == "table" and type(data.data) == "table" and type(data.data[1]) == "table" then
    local id = data.data[1].id
    if type(id) == "string" and id ~= "" then
      return id
    end
  end
  return nil
end

function M.newStream(json)
  return { json = json, text = "", calls = {}, order = {}, keyById = {}, last = nil, error = nil }
end

function M.applyEvent(st, ev)
  if type(ev.error) == "table" then
    st.error = ev.error.message or "the provider reported an error"
    return
  elseif type(ev.error) == "string" then
    st.error = ev.error
    return
  end
  local choice = type(ev.choices) == "table" and ev.choices[1] or nil
  if not choice then
    return
  end
  local delta = choice.delta or {}
  if type(delta.content) == "string" then
    st.text ..= delta.content
  end
  for _, tc in ipairs(delta.tool_calls or {}) do
    local hasId = type(tc.id) == "string" and tc.id ~= ""
    local idx = tc.index
    if idx == nil then
      -- Some servers omit index; then a new id means a new call, and a
      -- fragment without one continues the latest call.
      if hasId then
        idx = st.keyById[tc.id] or tc.id
      else
        idx = st.last or 0
      end
    end
    st.last = idx
    local call = st.calls[idx]
    if not call then
      call = { id = "", name = "", argsJson = "", extraContent = nil }
      st.calls[idx] = call
      table.insert(st.order, idx)
    end
    if hasId then
      call.id = tc.id
      st.keyById[tc.id] = idx
    end
    if tc.extra_content ~= nil then
      call.extraContent = tc.extra_content
    end
    local fn = tc["function"]
    if fn then
      if type(fn.name) == "string" and fn.name ~= "" and call.name == "" then
        call.name = fn.name
      end
      if type(fn.arguments) == "string" then
        call.argsJson ..= fn.arguments
      elseif type(fn.arguments) == "table" then
        call.argsJson = st.json.encode(fn.arguments)
      end
    end
  end
end

function M.finish(st)
  local calls = {}
  for _, idx in ipairs(st.order) do
    local c = st.calls[idx]
    local out = {
      id = c.id ~= "" and c.id or ("call_" .. tostring(idx)),
      name = c.name,
      argsJson = c.argsJson ~= "" and c.argsJson or "{}",
    }
    if c.extraContent ~= nil then
      out.extraContent = c.extraContent
    end
    table.insert(calls, out)
  end
  return { text = st.text, toolCalls = calls }
end

return M
