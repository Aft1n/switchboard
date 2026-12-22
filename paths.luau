-- Folder helpers that read Windows (C:\Users\me\project, \\server\share\project) and POSIX
-- (/home/me/project) paths alike, so both get the same workspace name, parent check and
-- absolute-path test. A POSIX path is read exactly as before: "\" is an ordinary character in it.
local M = {}

-- Per-OS path rules, set once at startup by configure(os). The default is the macOS/Windows reading:
-- case-insensitive, no /private links. Windows-spelled paths always compare without regard to case.
local case_insensitive, darwin = true, false
function M.configure(os)
	case_insensitive = os ~= "linux"
	darwin = os == "macos"
end

-- A path spelled the Windows way: a drive ("C:\work", "C:/work", also behind a slash: "/C:\work")
-- or a leading backslash (a rooted or UNC path).
local function windows(path)
	if type(path) ~= "string" then return false end
	return string.match(path, "^%a:[\\/]") ~= nil or string.match(path, "^/%a:[\\/]") ~= nil
		or string.sub(path, 1, 1) == "\\"
end

-- "/" separators and no trailing separator; a Windows path also gets its drive letter in upper
-- case and no slash before it ("/C:\work" → "C:/work"). Otherwise the case is kept. "" for no path.
function M.clean(path)
	if type(path) ~= "string" then return "" end
	local value = path
	if windows(value) then
		value = string.gsub(value, "\\", "/")
		value = string.gsub(value, "^/(%a:/)", "%1")
		-- Extended-length and device prefixes: \\?\C:\x is C:\x, \\?\UNC\srv\share is \\srv\share.
		value = string.gsub(value, "^//[%?%.]/UNC/", "//")
		value = string.gsub(value, "^//[%?%.]/(%a:/)", "%1")
		value = string.gsub(value, "^%a:", string.upper)
	end
	value = string.gsub(value, "/+$", "")
	if darwin then
		-- /tmp, /var and /etc are links into /private; tools report either spelling.
		for _, dir in { "var", "tmp", "etc" } do
			local linked = "/private/" .. dir
			if value == linked or string.sub(value, 1, #linked + 1) == linked .. "/" then value = string.sub(value, 9) break end
		end
	end
	return value
end
local clean = M.clean

-- What a drive or share root leaves after cleaning.
local function is_root(value)
	return string.match(value, "^%a:$") ~= nil or string.match(value, "^//[^/]+/[^/]+$") ~= nil
end

local function same(a, b, fold)
	if fold then return string.lower(a) == string.lower(b) end
	return a == b
end

-- Case-folded spelling for comparing folders. Windows spellings always fold; others fold only where
-- the filesystem usually does (macOS, see configure), so two Linux folders that differ in case stay two.
function M.norm(path)
	local value = clean(path)
	if case_insensitive or (type(path) == "string" and windows(path)) then return string.lower(value) end
	return value
end

-- The last folder name ("project"); nil for a root or no path.
function M.basename(path)
	local value = clean(path)
	if value == "" or is_root(value) then return nil end
	return string.match(value, "([^/]+)$")
end

-- Every folder above the last one, separators unified ("/home/me", "C:/Users/me", "/" or "C:/");
-- nil for a root, a bare name or no path.
function M.parent(path)
	local value = clean(path)
	local head = string.match(value, "^(.*)/[^/]+$")
	if not head or is_root(value) then return nil end
	if head == "" then return "/" end
	if is_root(head) then return head .. "/" end
	return head
end

-- True when `path` is `parent` itself or a folder below it, whichever separator either uses.
-- Windows folders (a drive or UNC on either side) compare without regard to case, as the filesystem
-- does; POSIX ones keep their case, so pass norm() values to ignore it there. A parent that is ""
-- (the normalized spelling of "/") contains every absolute path, as before; a bare "/" matches only itself.
function M.under(parent, path)
	local value = clean(path)
	if type(parent) ~= "string" or parent == "" then return value == "" or M.is_absolute(value) end
	local base = clean(parent)
	if base == "" then return path == parent or string.sub(path or "", 1, 2) == "//" end
	if case_insensitive or windows(path) or windows(parent) then value, base = string.lower(value), string.lower(base) end
	return value == base or string.sub(value, 1, #base + 1) == base .. "/"
end

-- "/home/me", "\rooted", "\\server\share\folder" and "C:\Users\me" are absolute; "C:Users" is not.
function M.is_absolute(path)
	if type(path) ~= "string" then return false end
	return string.match(path, "^[/\\]") ~= nil or string.match(path, "^%a:[/\\]") ~= nil
end

-- The name of a program or file at `path`; nil when `path` ends with a separator (a folder) or is
-- empty. "zsh" for /bin/zsh, nil for /work/codex/.
function M.filename(path)
	if type(path) ~= "string" or path == "" then return nil end
	local value = clean(path)
	local trailing = if windows(path) then "[/\\]$" else "/$"
	if value == "" or string.match(path, trailing) then return nil end
	return string.match(value, "([^/]+)$")
end

function M.segments(path)
	local out = {}
	for segment in string.gmatch(clean(path), "[^/]+") do table.insert(out, segment) end
	return out
end

-- The deepest folder that contains every path: "/home/me" for /home/me/a and /home/me/b, "C:/Users/me"
-- for two folders on a drive, "//server/share" for two on a share. POSIX folders that share nothing
-- give "/" (as before); Windows ones give nil, since drives and shares have no common root.
function M.common_root(paths)
	local first = clean(paths[1])
	local base = M.segments(first)
	local keep = #base
	local fold = case_insensitive
	for _, path in paths do if type(path) == "string" and windows(path) then fold = true end end
	for i = 2, #paths do
		local other = M.segments(paths[i])
		local n = 0
		while n < keep and n < #other and same(base[n + 1], other[n + 1], fold) do n += 1 end
		keep = n
	end
	local unc = string.sub(first, 1, 2) == "//"
	if keep == 0 or (unc and keep < 2) then
		return if type(paths[1]) == "string" and windows(paths[1]) then nil else "/"
	end
	local shared = table.concat(base, "/", 1, keep)
	if string.match(base[1], "^%a:$") then return if keep == 1 then shared .. "/" else shared end
	return if unc then "//" .. shared else "/" .. shared
end

-- The first folder inside `path` below `root`: "project" for /home/me/project/src below /home/me,
-- "home" for /home/me below "/" (nothing shared). A drive is a root, so "D:/x" below nothing gives
-- "x". nil when `path` does not run through `root` or has nothing below it.
function M.child(root, path)
	local base, below = M.segments(root), M.segments(path)
	local depth = #base
	local fold = case_insensitive or (type(root) == "string" and windows(root)) or (type(path) == "string" and windows(path))
	if depth == 0 then
		if string.match(below[1] or "", "^%a:$") then depth = 1 end
	else
		for i = 1, depth do
			if not below[i] or not same(below[i], base[i], fold) then return nil end
		end
	end
	return below[depth + 1]
end

-- The user's home folder: HOME, else USERPROFILE or HOMEDRIVE+HOMEPATH (Windows sets those, not HOME).
-- "" when none is set. `getenv` is passed in (tern.getenv) so this module stays pure.
function M.home(getenv)
	for _, key in { "HOME", "USERPROFILE" } do
		local value = getenv(key)
		if value and value ~= "" then return value end
	end
	local drive, rest = getenv("HOMEDRIVE"), getenv("HOMEPATH")
	if drive and rest and drive ~= "" and rest ~= "" then return drive .. rest end
	return ""
end

return M
