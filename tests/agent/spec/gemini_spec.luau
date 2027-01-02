--!nonstrict
local T = require("../support/t")
local json = require("../support/json")
local Gemini = require("../../../system_files/usr/share/madeofblue/noctalia-plugins/agent/lib/providers/gemini")

local CFG = {
  provider = "gemini",
  host = "https://generativelanguage.googleapis.com",
  model = "gemini-2.5-flash",
  token = "AIzaTestKey12345678901234567890123456789",
}
local SCHEMAS = {
  {
    name = "run_command",
    description = "Run a shell command",
    parameters = {
      type = "object",
      properties = { command = { type = "string" } },
      required = { "command" },
    },
  },
}

T.describe("gemini adapter", function()
  T.it("builds a streaming generateContent request with x-goog-api-key header", function()
    local req = Gemini.buildRequest(CFG, "sys prompt", { { role = "user", text = "hello" } }, SCHEMAS, json)
    T.eq(req.url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
    T.eq(req.method, "POST")
    local h = table.concat(req.headers, "\n")
    T.contains(h, "x-goog-api-key: " .. CFG.token)
    T.contains(h, "Accept: text/event-stream")
    T.notContains(req.url, CFG.token)
    local body = json.decode(req.body)
    T.eq(body.systemInstruction.parts[1].text, "sys prompt")
    T.eq(body.contents[1].role, "user")
    T.eq(body.contents[1].parts[1].text, "hello")
    T.eq(body.tools[1].functionDeclarations[1].name, "run_command")
  end)

  T.it("strips an optional models/ prefix from the model name", function()
    local req = Gemini.buildRequest({
      provider = "gemini",
      host = CFG.host,
      model = "models/gemini-3-flash",
      token = CFG.token,
    }, "sys", {}, SCHEMAS, json)
    T.eq(req.url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-flash:streamGenerateContent?alt=sse")
  end)

  T.it("builds a non-streaming test request", function()
    local req = Gemini.testRequest(CFG, json)
    T.eq(req.url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
    T.contains(table.concat(req.headers, "\n"), "Accept: application/json")
    local body = json.decode(req.body)
    T.eq(body.contents[1].role, "user")
    T.eq(body.contents[1].parts[1].text, "Reply with OK.")
  end)

  T.it("streams text while hiding thought parts and preserving thought signatures", function()
    local st = Gemini.newStream(json)
    Gemini.applyEvent(st, {
      candidates = {
        {
          content = {
            role = "model",
            parts = {
              { thought = true, text = "internal reasoning" },
              { thought = true, text = " done", thoughtSignature = "SIG_THOUGHT" },
            },
          },
        },
      },
    })
    Gemini.applyEvent(st, {
      candidates = { { content = { role = "model", parts = { { text = "Hi " } } } } },
    })
    Gemini.applyEvent(st, {
      candidates = { { content = { role = "model", parts = { { text = "there", thoughtSignature = "SIG_TEXT" } } } } },
    })
    local reply = Gemini.finish(st)
    T.eq(reply.text, "Hi there")
    T.eq(#reply.toolCalls, 0)
    T.eq(#reply.parts, 2)
    T.eq(reply.parts[1].thought, true)
    T.eq(reply.parts[1].thoughtSignature, "SIG_THOUGHT")
    T.eq(reply.parts[2].text, "Hi there")
    T.eq(reply.parts[2].thoughtSignature, "SIG_TEXT")
  end)

  T.it("assembles functionCall parts with thoughtSignature and echoes them back in toWire", function()
    local st = Gemini.newStream(json)
    Gemini.applyEvent(st, {
      candidates = {
        {
          content = {
            role = "model",
            parts = {
              {
                functionCall = { id = "fc_1", name = "run_command", args = { command = "ls" } },
                thoughtSignature = "SIG_CALL_1",
              },
              {
                functionCall = { name = "read_file", args = { path = "~/a" } },
              },
            },
          },
        },
      },
    })
    local reply = Gemini.finish(st)
    T.eq(#reply.toolCalls, 2)
    T.eq(reply.toolCalls[1].id, "fc_1")
    T.eq(reply.toolCalls[1].providerId, "fc_1")
    T.eq(reply.toolCalls[1].thoughtSignature, "SIG_CALL_1")
    T.eq(reply.toolCalls[2].id, "gemini_call_2")
    T.eq(reply.toolCalls[2].providerId, nil)

    local wire = Gemini.toWire({
      { role = "user", text = "check" },
      { role = "assistant", text = reply.text, toolCalls = reply.toolCalls, parts = reply.parts },
      {
        role = "tool_results",
        results = {
          { id = "fc_1", providerId = "fc_1", name = "run_command", content = "exit code: 0" },
          { id = "gemini_call_2", providerId = nil, name = "read_file", content = "hello" },
        },
      },
    }, json)
    T.eq(#wire, 3)
    T.eq(wire[2].role, "model")
    T.eq(wire[2].parts[1].thoughtSignature, "SIG_CALL_1")
    T.eq(wire[2].parts[1].functionCall.id, "fc_1")
    T.eq(wire[2].parts[1].functionCall.args.command, "ls")
    T.eq(wire[3].role, "user")
    T.eq(wire[3].parts[1].functionResponse.id, "fc_1")
    T.eq(wire[3].parts[1].functionResponse.name, "run_command")
    T.eq(wire[3].parts[1].functionResponse.response.output, "exit code: 0")
    T.eq(wire[3].parts[2].functionResponse.id, nil)
    T.eq(wire[3].parts[2].functionResponse.name, "read_file")
  end)

  T.it("records in-stream errors and safety blocks", function()
    local st1 = Gemini.newStream(json)
    Gemini.applyEvent(st1, { error = { message = "quota exceeded" } })
    T.eq(st1.error, "quota exceeded")

    local st2 = Gemini.newStream(json)
    Gemini.applyEvent(st2, { promptFeedback = { blockReason = "SAFETY" } })
    T.contains(st2.error, "SAFETY")
  end)
end)

return true
