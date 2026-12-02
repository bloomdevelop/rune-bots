--!strict
-- Host differences: Windows uses PowerShell and backslash paths; Linux uses sh and slash paths.
-- init.luau calls P.init(ctx:GetService("App").Platform) once; the other modules never read the host service.

local P = {}

local current: string? = nil

function P.init(name: string)
	current = name
end

function P.isWindows(): boolean
	return current == "windows"
end

function P.sep(): string
	return if P.isWindows() then "\\" else "/"
end

-- Joins two path segments without normalizing either one.
function P.join(a: string, b: string): string
	if a == "" then
		return b
	end
	local last = string.sub(a, -1)
	if last == "/" or last == "\\" then
		return a .. b
	end
	return a .. P.sep() .. b
end

return P
