--!strict
-- The folder a bot works in. OpenCode treats a directory as a project; the session created inside it shows under
-- that project in the sidebar. The agent file and MEMORY.md stay where agentfile.luau writes them.

local AgentFile = require("./agentfile")
local Model = require("./model")
local Platform = require("./platform")

local W = {}

local ENSURE = "New-Item -ItemType Directory -Force -Path $env:BOT_DIR | Out-Null"

local function reason(out: any): string?
	if out.ok then
		return nil
	end
	local text = out.error
	if text == nil or text == "" then
		text = string.sub(out.stderr, 1, 200)
	end
	return text
end

local function run(process: any, script: string, env: { [string]: string }): string?
	local out = process:RunAsync({
		program = "powershell",
		args = { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script },
		env = env,
		timeout = 20,
	})
	return reason(out)
end

function W.same(a: string, b: string): boolean
	local function norm(path: string): string
		local root = string.match(path, "^[\\/]+$") ~= nil
		path = string.gsub(path, "\\", "/")
		path = string.gsub(path, "/+", "/")
		path = string.gsub(path, "/+$", "")
		if path == "" and root then
			path = "/"
		end
		if Platform.isWindows() then
			path = string.lower(path)
		end
		return path
	end
	return norm(a) == norm(b)
end

function W.isAbsolute(path: string): boolean
	if Platform.isWindows() then
		if string.match(path, "^%a:[\\/]") ~= nil then
			return true
		end
		return string.sub(path, 1, 2) == "\\\\" or string.sub(path, 1, 2) == "//"
	end
	return string.sub(path, 1, 1) == "/"
end

function W.join(root: string, child: string): string
	return Platform.join(root, child)
end

-- A folder name safe to append under the bots root: the agent id, which is a slug.
function W.safeChild(name: string): boolean
	return string.match(name, "^[%w%-]+$") ~= nil
end

function W.defaultRoot(process: any): string
	local home = AgentFile.home(process)
	if home == "" then
		return ""
	end
	return Platform.join(home, "OpenCode Bots")
end

-- Creates `path` and any missing parent. On Windows the path travels in the environment, not inside the script;
-- on Linux it is a positional argument to sh, so spaces and metacharacters stay literal.
function W.ensure(process: any, path: string): string?
	if path == "" or string.find(path, "\n", 1, true) or string.find(path, "\r", 1, true) then
		return "bad path"
	end
	if Platform.isWindows() then
		return run(process, ENSURE, { BOT_DIR = path })
	end
	local out = process:RunAsync({
		program = "sh",
		args = { "-c", 'mkdir -p -- "$1"', "sh", path },
		timeout = 20,
	})
	return reason(out)
end

function W.trim(path: string): string
	local text = Model.trim(path)
	if string.match(text, "^%a:[\\/]+$") ~= nil then
		return string.sub(text, 1, 2) .. Platform.sep()
	end
	local stripped = string.gsub(text, "[\\/]+$", "")
	if stripped == "" and string.match(text, "^[\\/]+$") ~= nil then
		return Platform.sep()
	end
	return stripped
end

return W