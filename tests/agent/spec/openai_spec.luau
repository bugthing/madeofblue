--!nonstrict
local T = require("../support/t")
local json = require("../support/json")
local OpenAI = require("../../../system_files/usr/share/madeofblue/noctalia-plugins/agent/lib/providers/openai")

local CFG = { provider = "openai", host = "https://api.example.com/v1", model = "m1", token = "tok" }
local SCHEMAS = { { name = "run_command", description = "d", parameters = { type = "object", properties = { command = { type = "string" } }, required = { "command" } } } }
local HISTORY = {
  { role = "user", text = "hi" },
  { role = "assistant", text = "", toolCalls = { { id = "c1", name = "run_command", argsJson = '{"command":"ls"}' } } },
  { role = "tool_results", results = { { id = "c1", name = "run_command", content = "exit code: 0" } } },
}

T.describe("openai adapter", function()
  T.it("builds a streaming chat-completions request", function()
    local req = OpenAI.buildRequest(CFG, "sys", HISTORY, SCHEMAS, json)
    T.eq(req.url, "https://api.example.com/v1/chat/completions")
    T.eq(req.method, "POST")
    T.contains(table.concat(req.headers, "\n"), "Authorization: Bearer tok")
    local body = json.decode(req.body)
    T.eq(body.model, "m1")
    T.eq(body.stream, true)
    T.eq(body.messages[1].role, "system")
    T.eq(body.messages[2].content, "hi")
    T.eq(body.messages[3].tool_calls[1]["function"].arguments, '{"command":"ls"}')
    T.eq(body.messages[4].role, "tool")
    T.eq(body.messages[4].tool_call_id, "c1")
    T.eq(body.tools[1]["function"].name, "run_command")
  end)

  T.it("omits Authorization without a token", function()
    local req = OpenAI.buildRequest({ host = "http://localhost:11434/v1", model = "m", token = "" }, "s", {}, SCHEMAS, json)
    T.notContains(table.concat(req.headers, "\n"), "Authorization")
  end)

  T.it("assembles streamed text and tool calls", function()
    local st = OpenAI.newStream(json)
    OpenAI.applyEvent(st, { choices = { { delta = { content = "Hel" } } } })
    OpenAI.applyEvent(st, { choices = { { delta = { content = "lo" } } } })
    OpenAI.applyEvent(st, { choices = { { delta = { tool_calls = { { index = 0, id = "c9", ["function"] = { name = "run_command", arguments = '{"comm' } } } } } } })
    OpenAI.applyEvent(st, { choices = { { delta = { tool_calls = { { index = 0, ["function"] = { arguments = 'and":"ls"}' } } } }, finish_reason = "tool_calls" } } })
    local reply = OpenAI.finish(st)
    T.eq(reply.text, "Hello")
    T.eq(#reply.toolCalls, 1)
    T.eq(reply.toolCalls[1].id, "c9")
    T.eq(reply.toolCalls[1].name, "run_command")
    T.eq(reply.toolCalls[1].argsJson, '{"command":"ls"}')
  end)

  T.it("accepts arguments sent as an object and fills missing ids", function()
    local st = OpenAI.newStream(json)
    OpenAI.applyEvent(st, { choices = { { delta = { tool_calls = { { index = 0, ["function"] = { name = "read_file", arguments = { path = "/x" } } } } } } } })
    local call = OpenAI.finish(st).toolCalls[1]
    T.eq(call.id, "call_0")
    T.eq(json.decode(call.argsJson).path, "/x")
  end)

  T.it("keeps calls apart when the provider sends no index", function()
    local st = OpenAI.newStream(json)
    OpenAI.applyEvent(st, { choices = { { delta = { tool_calls = {
      { id = "a", ["function"] = { name = "read_file", arguments = '{"path":"/x"}' } },
      { id = "b", ["function"] = { name = "read_file", arguments = '{"path":"/y"}' } },
    } } } } })
    local calls = OpenAI.finish(st).toolCalls
    T.eq(#calls, 2)
    T.eq(calls[1].id, "a")
    T.eq(calls[1].argsJson, '{"path":"/x"}')
    T.eq(calls[2].id, "b")
    T.eq(calls[2].argsJson, '{"path":"/y"}')
  end)

  T.it("appends id-less, index-less fragments to the latest call", function()
    local st = OpenAI.newStream(json)
    OpenAI.applyEvent(st, { choices = { { delta = { tool_calls = { { id = "a", ["function"] = { name = "run_command", arguments = '{"comm' } } } } } } })
    OpenAI.applyEvent(st, { choices = { { delta = { tool_calls = { { ["function"] = { arguments = 'and":"ls"}' } } } } } } })
    local calls = OpenAI.finish(st).toolCalls
    T.eq(#calls, 1)
    T.eq(calls[1].argsJson, '{"command":"ls"}')
  end)

  T.it("records in-stream errors", function()
    local st = OpenAI.newStream(json)
    OpenAI.applyEvent(st, { error = { message = "overloaded" } })
    T.eq(st.error, "overloaded")
  end)

  T.it("preserves extra_content on tool calls for OpenAI-compatible Gemini proxies", function()
    local st = OpenAI.newStream(json)
    OpenAI.applyEvent(st, {
      choices = {
        {
          delta = {
            tool_calls = {
              {
                index = 0,
                id = "c1",
                ["function"] = { name = "run_command", arguments = '{"command":"ls"}' },
                extra_content = { google = { thought_signature = "SIG_OAI" } },
              },
            },
          },
        },
      },
    })
    local reply = OpenAI.finish(st)
    T.eq(reply.toolCalls[1].extraContent.google.thought_signature, "SIG_OAI")
    local msgs = OpenAI.toWire("sys", {
      { role = "user", text = "hi" },
      { role = "assistant", text = "", toolCalls = reply.toolCalls },
    })
    T.eq(msgs[3].tool_calls[1].extra_content.google.thought_signature, "SIG_OAI")
  end)

  T.it("builds a non-streaming test request", function()
    local req = OpenAI.testRequest(CFG, json)
    T.contains(table.concat(req.headers, "\n"), "Accept: application/json")
    local body = json.decode(req.body)
    T.eq(body.model, "m1")
    T.eq(body.stream, nil)
  end)

  T.it("builds a models request and extracts the first model id", function()
    local req = OpenAI.modelsRequest(CFG)
    T.eq(req.url, "https://api.example.com/v1/models")
    T.eq(req.method, "GET")
    T.contains(table.concat(req.headers, "\n"), "Authorization: Bearer tok")
    T.eq(OpenAI.firstModel('{"data":[{"id":"qwen3-coder"}]}', json), "qwen3-coder")
    T.eq(OpenAI.firstModel('{"data":[]}', json), nil)
    T.eq(OpenAI.firstModel("not json", json), nil)
  end)
end)

return true
