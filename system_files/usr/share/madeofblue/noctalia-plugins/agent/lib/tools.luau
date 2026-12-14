--!nonstrict
-- The agent's tools: schemas sent to the model, argument parsing, approval-card
-- text, and execution through an injected io table:
--   io.run(argv, cb) / io.readFile(path) / io.writeFile(path, content)
--   io.expandPath(path) / io.home
-- Pure module: no require, no noctalia.*.
local M = {}

M.TIMEOUT_SECONDS = 120
M.OUTPUT_LIMIT = 16384
M.OUTPUT_KEEP = 8192
-- Larger outputs are scrubbed only in a head and a tail window of this size.
M.SCRUB_WINDOW = 262144

M.SCHEMAS = {
  {
    name = "run_command",
    description = "Run a shell command (/bin/sh -c) as the user. There is no terminal: commands cannot prompt "
      .. "for input or passwords; use pkexec for root. Times out after 120 seconds. The user approves every call.",
    parameters = {
      type = "object",
      properties = { command = { type = "string", description = "The exact shell command to run." } },
      required = { "command" },
    },
  },
  {
    name = "read_file",
    description = "Read a text file. Relative paths are relative to the user's home directory.",
    parameters = {
      type = "object",
      properties = { path = { type = "string", description = "File path; ~ is expanded." } },
      required = { "path" },
    },
  },
  {
    name = "write_file",
    description = "Create or replace a text file with the complete given content. Prefer edit_file for small changes.",
    parameters = {
      type = "object",
      properties = {
        path = { type = "string", description = "File path; ~ is expanded." },
        content = { type = "string", description = "The complete new file content." },
      },
      required = { "path", "content" },
    },
  },
  {
    name = "edit_file",
    description = "Replace an exact, unique text snippet in an existing file. Read the file first.",
    parameters = {
      type = "object",
      properties = {
        path = { type = "string", description = "File path; ~ is expanded." },
        old_text = { type = "string", description = "Exact existing text to replace (must match once)." },
        new_text = { type = "string", description = "Replacement text (may be empty to delete old_text)." },
      },
      required = { "path", "old_text", "new_text" },
    },
  },
  {
    name = "list_dir",
    description = "List files and directories at a path (ls -la). Relative paths are relative to the user's home directory.",
    parameters = {
      type = "object",
      properties = { path = { type = "string", description = "Directory path; ~ is expanded." } },
      required = { "path" },
    },
  },
}

local REQUIRED = {
  run_command = { "command" },
  read_file = { "path" },
  write_file = { "path", "content" },
  edit_file = { "path", "old_text", "new_text" },
  list_dir = { "path" },
}

-- Returns the argument table, or nil and an error for the model.
function M.parseArgs(name, argsJson, json)
  local fields = REQUIRED[name]
  if not fields then
    return nil, "unknown tool '" .. tostring(name) .. "'"
  end
  local raw = (argsJson == nil or argsJson == "") and "{}" or argsJson
  local ok, args = pcall(json.decode, raw)
  if not ok or type(args) ~= "table" then
    return nil, "arguments are not a JSON object"
  end
  for _, field in ipairs(fields) do
    local allowEmpty = field == "content" or field == "new_text"
    if type(args[field]) ~= "string" or (not allowEmpty and args[field] == "") then
      return nil, "missing string argument '" .. field .. "'"
    end
  end
  return args
end

-- Resolves "." and ".." segments lexically in an absolute path.
function M.cleanPath(p)
  local parts = {}
  for seg in string.gmatch(p, "[^/]+") do
    if seg == ".." then
      table.remove(parts)
    elseif seg ~= "." then
      table.insert(parts, seg)
    end
  end
  return "/" .. table.concat(parts, "/")
end

-- The text the sensitive-path rules are checked against. With io, file tools
-- give the resolved absolute path, which is also the path execute opens.
function M.subject(name, args, io)
  if name == "run_command" then
    return args.command
  end
  if io then
    return M.cleanPath(M.resolvePath(args.path, io))
  end
  return args.path
end

-- Glyph, title and body text for an approval card. The body is never
-- shortened: the user must see everything they approve. When a path uses "."
-- or ".." segments, the resolved target is shown alongside it.
function M.describe(name, args, io)
  if name == "run_command" then
    return { glyph = "terminal-2", title = "Run command", body = args.command }
  end
  local shown = args.path
  if io then
    local raw = M.resolvePath(args.path, io)
    local resolved = M.cleanPath(raw)
    if resolved ~= raw then
      shown = args.path .. " (" .. resolved .. ")"
    end
  end
  if name == "read_file" then
    return { glyph = "file-text", title = "Read file", body = shown }
  end
  if name == "list_dir" then
    return { glyph = "folder", title = "List directory", body = shown }
  end
  if name == "edit_file" then
    return { glyph = "file-diff", title = "Edit file", body = shown .. "\n\n- " .. args.old_text .. "\n+ " .. args.new_text }
  end
  return { glyph = "file-pencil", title = "Write file", body = shown .. "\n\n" .. args.content }
end

function M.sanitizeUtf8(s)
  local out, i = {}, 1
  while i <= #s do
    local len, bad = utf8.len(s, i)
    if len then
      table.insert(out, string.sub(s, i))
      break
    end
    table.insert(out, string.sub(s, i, bad - 1))
    table.insert(out, "?")
    i = bad + 1
  end
  return table.concat(out)
end

-- Joins a head and a tail around a marker saying how many bytes were dropped.
function M.joinCut(head, tail, dropped)
  return head .. "\n…[" .. dropped .. " bytes truncated]…\n" .. tail
end

function M.truncate(s)
  if #s <= M.OUTPUT_LIMIT then
    return s
  end
  return M.joinCut(string.sub(s, 1, M.OUTPUT_KEEP), string.sub(s, -M.OUTPUT_KEEP), #s - 2 * M.OUTPUT_KEEP)
end

function M.formatRun(r)
  local parts = {}
  if r.exitCode == 124 or r.exitCode == 137 or r.timedOut then
    table.insert(parts, "timed out after " .. M.TIMEOUT_SECONDS .. "s (process killed)")
  end
  table.insert(parts, "exit code: " .. tostring(r.exitCode))
  if r.stdout and r.stdout ~= "" then
    table.insert(parts, "stdout:\n" .. r.stdout)
  end
  if r.stderr and r.stderr ~= "" then
    table.insert(parts, "stderr:\n" .. r.stderr)
  end
  -- Whole and raw: the agent scrubs before truncating, so a secret cannot
  -- straddle the cut, and sanitises after, so the cut cannot split a character.
  return table.concat(parts, "\n")
end

function M.resolvePath(path, io)
  local p = io.expandPath(path)
  if string.sub(p, 1, 1) ~= "/" then
    p = io.home .. "/" .. p
  end
  return p
end

-- Runs an approved call and calls cb(outputText) exactly once. The text is
-- neither truncated nor UTF-8 sanitised; see Agent:onToolOutput.
function M.execute(name, args, io, cb)
  if name == "run_command" then
    local argv = { "timeout", "--kill-after=5", tostring(M.TIMEOUT_SECONDS), "/bin/sh", "-c", args.command }
    local started = io.run(argv, function(result)
      cb(M.formatRun(result))
    end)
    if not started then
      cb("error: the command could not be started")
    end
  elseif name == "read_file" then
    local content, err = io.readFile(M.subject(name, args, io))
    if content == nil then
      cb("error: " .. tostring(err))
    elseif content == "" then
      cb("(empty file)")
    else
      cb(content)
    end
  elseif name == "list_dir" then
    local argv = { "ls", "-la", "--", M.subject(name, args, io) }
    local started = io.run(argv, function(result)
      cb(M.formatRun(result))
    end)
    if not started then
      cb("error: ls could not be started")
    end
  elseif name == "edit_file" then
    local target = M.subject(name, args, io)
    local content, err = io.readFile(target)
    if content == nil then
      cb("error: " .. tostring(err))
      return
    end
    local a, b = string.find(content, args.old_text, 1, true)
    if not a then
      cb("error: old_text not found in " .. args.path)
      return
    end
    if string.find(content, args.old_text, b + 1, true) then
      cb("error: old_text matched multiple times in " .. args.path .. "; provide more context")
      return
    end
    local updated = string.sub(content, 1, a - 1) .. args.new_text .. string.sub(content, b + 1)
    local ok, werr = io.writeFile(target, updated)
    if ok then
      cb("edited " .. args.path)
    else
      cb("error: " .. tostring(werr))
    end
  elseif name == "write_file" then
    local ok, err = io.writeFile(M.subject(name, args, io), args.content)
    if ok then
      cb("wrote " .. #args.content .. " bytes to " .. args.path)
    else
      cb("error: " .. tostring(err))
    end
  else
    cb("error: unknown tool")
  end
end

return M
