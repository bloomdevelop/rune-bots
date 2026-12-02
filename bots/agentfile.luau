--!strict
-- Writes a bot's files: its agent file (~/.config/opencode/agents/<agent>.md, which OpenCode reloads on change) and
-- its memory (~/.config/opencode/bots/<agent>/MEMORY.md, topics/*.md and archive.md). The BotRecord is the source
-- of truth; the files are regenerated from it. The write goes through the Process service (PowerShell on Windows,
-- sh on Linux; content as base64 over stdin; only the bot id travels in the environment):
-- Rune's Server requests carry JSON only, so the server's file API cannot take raw bytes.

local Model = require("./model")
local Platform = require("./platform")

local F = {}

local home: string? = nil
local configDir: string? = nil

-- An agent id safe to use as one path segment below: 1-64 chars of letters, digits, "_", "-" and ".", starting with a
-- letter or digit (so never "." or "..") and with no separators. Adopted agents may use capitals or dots; adopted or
-- hand-edited records may carry anything, so every entry point checks it.
local function validAgentId(id: string): boolean
	if type(id) ~= "string" or #id < 1 or #id > 64 then
		return false
	end
	return string.match(id, "^[%w][%w_%.%-]*$") ~= nil
end

-- Windows: every destination is resolved and checked against its base. The id and the contents still travel by
-- environment/stdin, never interpolated into the script.
local CHECK = "function Check($base, $p) { $root = [IO.Path]::GetFullPath($base) + [IO.Path]::DirectorySeparatorChar; "
	.. "$full = [IO.Path]::GetFullPath($p); "
	.. "if ($full.Length -le $root.Length -or -not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { "
	.. "throw ('path outside base: ' + $full) }; return $full }; "

local WRITE = "$ErrorActionPreference = 'Stop'; "
	.. "$c = Join-Path $env:USERPROFILE '.config\\opencode'; "
	.. "$a = Join-Path $c 'agents'; "
	.. "$bots = Join-Path $c 'bots'; "
	.. CHECK
	.. "$m = Check $bots (Join-Path $bots $env:BOT_ID); "
	.. "$topics = Check $bots (Join-Path $m 'topics'); "
	.. "$mem = Check $bots (Join-Path $m 'MEMORY.md'); "
	.. "$archive = Check $bots (Join-Path $m 'archive.md'); "
	.. "foreach ($d in @($m, $topics)) { if (Test-Path -LiteralPath $d) { if (((Get-Item -LiteralPath $d).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw ('reparse point: ' + $d) } } }; "
	.. "New-Item -ItemType Directory -Force -Path $a, $topics | Out-Null; "
	.. "$pack = [Console]::In.ReadToEnd(); "
	.. "$memB64 = $null; $archB64 = $null; $topicLines = @(); "
	.. "foreach ($line in ($pack -split \"`n\")) { "
	.. "$f = $line -split \"`t\", 3; "
	.. "if ($f.Count -eq 2 -and $f[0] -eq 'MEM') { $memB64 = $f[1] } "
	.. "elseif ($f.Count -eq 2 -and $f[0] -eq 'ARCHIVE') { $archB64 = $f[1] } "
	.. "elseif ($f.Count -eq 3 -and $f[0] -eq 'TOPIC') { $topicLines += ,$f } }; "
	.. "if (-not $memB64 -or -not $archB64) { throw 'missing memory payload' }; "
	.. "[IO.File]::WriteAllBytes($mem, [Convert]::FromBase64String($memB64)); "
	.. "[IO.File]::WriteAllBytes($archive, [Convert]::FromBase64String($archB64)); "
	.. "Get-ChildItem -LiteralPath $topics -Filter *.md -File -ErrorAction SilentlyContinue | ForEach-Object { $f = Check $topics $_.FullName; Remove-Item -LiteralPath $f -Force }; "
	.. "foreach ($f in $topicLines) { $file = Check $bots (Join-Path $topics $f[1]); [IO.File]::WriteAllBytes($file, [Convert]::FromBase64String($f[2])) }"

local WRITE_AGENT = "$ErrorActionPreference = 'Stop'; "
	.. "$c = Join-Path $env:USERPROFILE '.config/opencode'; "
	.. "$a = Join-Path $c 'agents'; "
	.. CHECK
	.. "New-Item -ItemType Directory -Force -Path $a | Out-Null; "
	.. "$file = Check $a (Join-Path $a ($env:BOT_ID + '.md')); "
	.. "$b64 = [Console]::In.ReadToEnd(); "
	.. "[IO.File]::WriteAllBytes($file, [Convert]::FromBase64String($b64))"
-- Only the files this plugin writes: MEMORY.md, archive.md and topics/*.md. The folders go only if they end empty.
local REMOVE = "$ErrorActionPreference = 'Stop'; "
	.. "$c = Join-Path $env:USERPROFILE '.config\\opencode'; "
	.. "$agents = Join-Path $c 'agents'; "
	.. "$bots = Join-Path $c 'bots'; "
	.. CHECK
	.. "$agent = Check $agents (Join-Path $agents ($env:BOT_ID + '.md')); "
	.. "Remove-Item -LiteralPath $agent -Force -ErrorAction SilentlyContinue; "
	.. "$m = Check $bots (Join-Path $bots $env:BOT_ID); "
	.. "$topics = Check $m (Join-Path $m 'topics'); "
	.. "foreach ($d in @($m, $topics)) { if (Test-Path -LiteralPath $d) { if (((Get-Item -LiteralPath $d).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw ('reparse point: ' + $d) } } }; "
	.. "foreach ($f in @((Join-Path $m 'MEMORY.md'), (Join-Path $m 'archive.md'))) { $f = Check $m $f; Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }; "
	.. "if (Test-Path -LiteralPath $topics) { Get-ChildItem -LiteralPath $topics -Filter *.md -File -ErrorAction SilentlyContinue | ForEach-Object { $f = Check $topics $_.FullName; Remove-Item -LiteralPath $f -Force }; "
	.. "if (-not (Get-ChildItem -LiteralPath $topics -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $topics -Force -ErrorAction SilentlyContinue } }; "
	.. "if (-not (Get-ChildItem -LiteralPath $m -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $m -Force -ErrorAction SilentlyContinue }"

-- Linux: same layout under ${XDG_CONFIG_HOME:-$HOME/.config}/opencode. The shell refuses symlinked files and
-- folders, writes through a temporary file, and only replaces the destination after base64 decoding succeeded.
local WRITE_POSIX = [=[
set -eu
umask 077
BOT_ID="$1"
c="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
a="$c/agents"
b="$c/bots"
m="$b/$BOT_ID"
t="$m/topics"
mem="$m/MEMORY.md"
arc="$m/archive.md"
for d in "$m" "$t"; do
  if [ -L "$d" ]; then echo "symlink: $d" >&2; exit 1; fi
done
mkdir -p -- "$a" "$t"
for f in "$mem" "$arc"; do
  if [ -L "$f" ]; then echo "symlink: $f" >&2; exit 1; fi
done
pack=$(mktemp "$m/.pack.XXXXXX")
trap 'rm -f -- "$pack"' EXIT
cat > "$pack"
mem_b64=
arc_b64=
while IFS="$(printf '\t')" read -r kind one two || [ -n "$kind" ]; do
  case "$kind" in
    MEM) mem_b64="$one" ;;
    ARCHIVE) arc_b64="$one" ;;
  esac
done < "$pack"
if [ -z "$mem_b64" ] || [ -z "$arc_b64" ]; then
  echo "missing memory payload" >&2
  exit 1
fi
for f in "$t"/*.md; do
  if [ -L "$f" ]; then echo "symlink: $f" >&2; exit 1; fi
  [ -e "$f" ] || continue
  rm -f -- "$f"
done
write_b64() {
  tmp=$(mktemp "$(dirname "$1")/.tmp.XXXXXX")
  printf '%s' "$2" | base64 -d > "$tmp"
  chmod 600 "$tmp"
  mv -f -- "$tmp" "$1"
}
write_b64 "$mem" "$mem_b64"
write_b64 "$arc" "$arc_b64"
while IFS="$(printf '\t')" read -r kind one two || [ -n "$kind" ]; do
  if [ "$kind" = "TOPIC" ]; then
    case "$one" in
      *[!A-Za-z0-9.-]*|.*|*..*) echo "bad topic: $one" >&2; exit 1 ;;
    esac
    tmp=$(mktemp "$t/.tmp.XXXXXX")
    printf '%s' "$two" | base64 -d > "$tmp"
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$t/$one"
  fi
done < "$pack"
]=]

local WRITE_AGENT_POSIX = [=[
set -eu
umask 077
BOT_ID="$1"
c="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
a="$c/agents"
mkdir -p -- "$a"
f="$a/$BOT_ID.md"
if [ -L "$f" ]; then echo "symlink: $f" >&2; exit 1; fi
tmp=$(mktemp "$a/.tmp.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
base64 -d > "$tmp"
chmod 600 "$tmp"
mv -f -- "$tmp" "$f"
]=]

local REMOVE_POSIX = [=[
set -eu
umask 077
BOT_ID="$1"
c="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
a="$c/agents"
b="$c/bots"
agent="$a/$BOT_ID.md"
m="$b/$BOT_ID"
t="$m/topics"
if [ -L "$agent" ]; then echo "symlink: $agent" >&2; exit 1; fi
rm -f -- "$agent"
for d in "$m" "$t"; do
  if [ -L "$d" ]; then echo "symlink: $d" >&2; exit 1; fi
done
for f in "$m/MEMORY.md" "$m/archive.md"; do
  if [ -L "$f" ]; then echo "symlink: $f" >&2; exit 1; fi
  rm -f -- "$f"
done
if [ -d "$t" ]; then
  for f in "$t"/*.md; do
    if [ -L "$f" ]; then echo "symlink: $f" >&2; exit 1; fi
    [ -e "$f" ] || continue
    rm -f -- "$f"
  done
  rmdir -- "$t" 2>/dev/null || true
fi
rmdir -- "$m" 2>/dev/null || true
]=]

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

local function shellArgs(script: string, arg: string?): { string }
	local args: { string } = { "-c", script, "sh" }
	if arg ~= nil then
		table.insert(args, arg)
	end
	return args
end

local function run(process: any, script: string, env: { [string]: string }, arg: string?): (string?, string)
	local out = if Platform.isWindows()
		then process:RunAsync({
			program = "powershell",
			args = { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script },
			env = env,
			timeout = 20,
		})
		else process:RunAsync({
			program = "sh",
			args = shellArgs(script, arg),
			timeout = 20,
		})
	local err = reason(out)
	if err == nil then
		return nil, out.stdout
	end
	return err, ""
end

local function runStdin(process: any, script: string, env: { [string]: string }, input: string, arg: string?): (string?, string)
	local out = if Platform.isWindows()
		then process:RunAsync({
			program = "powershell",
			args = { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script },
			env = env,
			stdin = input,
			timeout = 30,
		})
		else process:RunAsync({
			program = "sh",
			args = shellArgs(script, arg),
			stdin = input,
			timeout = 30,
		})
	local err = reason(out)
	if err == nil then
		return nil, out.stdout
	end
	return err, ""
end

-- The user's home folder and OpenCode config folder, once.
function F.home(process: any): string
	if home == nil then
		if Platform.isWindows() then
			local err, text = run(process, "[Console]::Out.Write($env:USERPROFILE)", {})
			local value = if err == nil then Model.trim(text) else ""
			home = value
			configDir = if value ~= "" then value .. "\\.config\\opencode" else ""
		else
			local err, text = run(process, 'printf %s "$HOME"', {})
			local value = if err == nil then Model.trim(text) else ""
			home = value
			local cfgErr, cfg = run(process, 'printf %s "${XDG_CONFIG_HOME:-$HOME/.config}/opencode"', {})
			local cfgValue = if cfgErr == nil then Model.trim(cfg) else ""
			if cfgValue == "" and value ~= "" then
				cfgValue = value .. "/.config/opencode"
			end
			configDir = cfgValue
		end
	end
	return home :: string
end

function F.configDir(process: any): string
	F.home(process)
	return configDir or ""
end

-- Never yields: render code calls it. F.home must have run once (init does it in a task).
function F.memoryDir(_process: any, agentId: string): string
	-- An invalid id never maps to the shared bots folder: that path is granted to the agent in its prompt rules.
	local segment = if validAgentId(agentId) then agentId else "_invalid"
	local base = configDir or ""
	if base == "" then
		local root = home or ""
		if root == "" then
			root = if Platform.isWindows() then "%USERPROFILE%" else "~"
		end
		base = Platform.join(Platform.join(root, ".config"), "opencode")
	end
	return Platform.join(Platform.join(base, "bots"), segment)
end

function F.memoryFile(process: any, agentId: string): string
	return Platform.join(F.memoryDir(process, agentId), "MEMORY.md")
end

-- Writes MEMORY.md for every bot, and the agent file for bots the plugin owns.
function F.write(process: any, bot: Model.Bot, main: boolean?): string?
	if not validAgentId(bot.agentId) then
		return "invalid agent id"
	end
	F.home(process)
	local env: { [string]: string } = { BOT_ID = bot.agentId }
	-- The trailing newline lets the POSIX reader see the last line; the Windows parser ignores the empty one.
	local err = runStdin(process, if Platform.isWindows() then WRITE else WRITE_POSIX, env, Model.writePack(bot) .. "\n", bot.agentId)
	if err ~= nil then
		return err
	end
	if bot.owned == true then
		local text = Model.agentMarkdown(bot, F.memoryDir(process, bot.agentId), main)
		if #text > 512000 then
			return "agent prompt is too large"
		end
		local agentErr = runStdin(process, if Platform.isWindows() then WRITE_AGENT else WRITE_AGENT_POSIX, { BOT_ID = bot.agentId }, Model.base64(text), bot.agentId)
		return agentErr
	end
	return nil
end

function F.remove(process: any, agentId: string): string?
	if not validAgentId(agentId) then
		return "invalid agent id"
	end
	F.home(process)
	local err = run(process, if Platform.isWindows() then REMOVE else REMOVE_POSIX, { BOT_ID = agentId }, agentId)
	return err
end

return F