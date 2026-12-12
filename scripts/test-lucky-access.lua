-- Loaded only by test-lucky-access.py. Use real offline core commands and
-- temporary files, with portable Lua adapters in place of OpenWrt nixio.
local root, repo = arg[1], arg[2]
assert(root and root:match("^/[^']*/?luci%-lucky%-access%-[%w_%-]+$"))
local lfs, json = require "lfs", require "cjson"
local target, bin = root .. "/config", root .. "/lucky"
local work, stage = root .. "/work", root .. "/stage"
local function quote(s) assert(not s:find("'")); return "'" .. s .. "'" end
local function read(path)
 local f = assert(io.open(path, "rb")); local data = f:read("*a"); f:close(); return data
end
local function write(path, data)
 local f = assert(io.open(path, "wb")); assert(f:write(data)); assert(f:close())
end
local fs = {rename = os.rename, unlink = os.remove, rmdir = lfs.rmdir}
function fs.lstat(path)
 local f = lfs.symlinkattributes(path)
 if not f then return nil, 2 end
 local mode = 0
 for i = 1, 9 do mode = mode * 2 + (f.permissions:sub(i,i) == "-" and 0 or 1) end
 return { type = ({directory="dir", file="reg", link="lnk"})[f.mode], uid = 0, size = f.size, nlink = f.nlink,
          modestr = f.permissions, modedec = tonumber(string.format("%o", mode)), dev = f.dev, ino = f.ino,
          ctime = f.change, mtime = f.modification }
end
fs.stat = fs.lstat
function fs.dir(path)
 local nextfile, it = lfs.dir(path)
 return function()
  local name
  repeat name = nextfile(it) until name ~= "." and name ~= ".."
  return name
 end
end
function fs.chmod(path, mode)
 assert(path:sub(1, #root+1) == root .. "/" and mode:match("^[0-7]+$"))
 return os.execute("chmod " .. mode .. " " .. quote(path)) == 0
end
function fs.mkdir(path, mode) return lfs.mkdir(path) and fs.chmod(path,mode) end
function fs.access(path) return fs.lstat(path) ~= nil end
function fs.utimes(path, atime, mtime) return lfs.touch(path, atime, mtime) end
local function remove(path)
 local st = fs.lstat(path)
 if not st then return end
 assert(path:sub(1,#work+1) == work .. "/")
 if st.type == "dir" then
  for name in fs.dir(path) do remove(path .. "/" .. name) end
  assert(lfs.rmdir(path))
 else assert(os.remove(path)) end
end
local function bxor(x, y)
 local a, b = 0, 1
 while x > 0 or y > 0 do
  if x % 2 ~= y % 2 then a = a + b end
  x, y, b = math.floor(x/2), math.floor(y/2), b*2
 end
 return a
end
local table32 = {}
for i = 0,255 do
 local c = i
 for j = 1,8 do c = bxor(math.floor(c/2), c%2 == 1 and 0xedb88320 or 0) end
 table32[i] = c
end
local function crc32(data, last)
 local crc = bxor(last or 0, 0xffffffff)
 for i = 1,#data do crc = bxor(math.floor(crc/256), table32[bxor(crc%256, data:byte(i))]) end
 return bxor(crc,0xffffffff)
end
assert(crc32("123456789") == 0xcbf43926)
package.loaded["nixio.fs"], package.loaded.nixio = fs, {bin={crc32=crc32}}
package.loaded["luci.jsonc"] = {stringify=json.encode, parse=json.decode}
local share = repo .. "/luci-app-lucky/root/usr/"
local archive = dofile(share .. "lib/lua/luci/lucky_archive.lua")
package.loaded["luci.lucky_archive"] = archive

assert(fs.mkdir(work,"700") and fs.mkdir(stage,"700"))
local core = read(share .. "lib/lua/luci/lucky_core.lua")
core = core:gsub('"/usr/bin/lucky"', quote(bin)):gsub('"/tmp/lucky_base_info"', quote(work.."/base-cache"))
core = core:gsub('"/tmp/lucky_core_info"', quote(work.."/info-cache"))
core = core:gsub("local function base_directory%(%)%s.-M.config_directory =", "local function base_directory() return " .. quote(target) .. " end\nM.config_directory =")
core = core:gsub("local function query%(path, work, args%).-local function probe", "local query = ...\nlocal function probe")
local calls = 0
local legacy_help, legacy_projection
local function query(path, _, args)
 calls = calls + 1
 if args[1] == "-help" then return assert(legacy_help, "help failed") end
 if args[3] == work .. "/legacy-query" then
  assert(args[1] == "-baseConfInfo" and fs.lstat(args[3].."/lucky_base.lkcf").modedec == 600)
  -- Some old binaries rewrite this file even on a read.
  write(args[3].."/lucky_base.lkcf", "rewritten")
  return {BaseConfigure=legacy_projection}
 end
 assert(path == bin and (args[1] == "-adminCheck" or args[1] == "-baseConfInfo"))
 assert(args[3] == work .. "/base-query")
 for _, name in ipairs({"admin.toml", "lucky_base.lkcf"}) do
  local copy = args[3] .. "/" .. name
  assert(fs.lstat(copy).modedec == 600 and read(copy) == read(target .. "/" .. name))
 end
 local pipe = assert(io.popen(quote(bin) .. " " .. args[1] .. " -cd " .. quote(args[3]), "r"))
 local out = pipe:read("*a"); pipe:close(); return json.decode(out)
end
local m = assert(loadstring(core))(query)
package.loaded["luci.lucky_core"] = m
local first = m.base(work, remove)
assert(calls == 2 and first.BaseConfigure.AdminWebListenPort == 18627 and first.passwordLogin == true)
assert(not read(work .. "/base-cache"):find("bcrypt") and not read(work .. "/base-cache"):find("AdminPassword"))
assert(m.base(work,remove).passwordLogin == true and calls == 2)
local admin = target .. "/admin.toml"
local doc = read(admin)
write(admin,doc.."\n")
assert(m.base(work,remove).passwordLogin and calls == 4)
write(admin,doc)
local base = target .. "/lucky_base.lkcf"
local rawbase = read(base)
write(base,rawbase.."\0")
assert(m.status().base == nil)
write(base,rawbase)
assert(fs.chmod(admin,"644"))
assert(not pcall(m.base, work, remove))
assert(fs.chmod(admin,"600"))
print("PASS: protected dual snapshots, independent cache invalidation and redaction")

local command = read(share .. "libexec/lucky-backup"):match("^(.-)local function update_config")
command = command:gsub("^#![^\n]+", ""):gsub("/usr/bin/lucky", bin)
local helpers = assert(loadstring(command .. [[
target=...
return scan,backup_base,restore_base,validate,recovery_files,function(old,next_dir)
 previous,stage=old,next_dir
 return activate_restore(false)
end
]]))
local scan, export, merge, check, compare, activate = helpers(target)
for _, name in ipairs({"admin.toml", "admin.toml.example", ".admin.example.owner", "admin.toml.error.txt", ".admin.boot", ".admin-security.state",
 "lucky_base.lkcf.bak", "admin.toml.example.bak", "nested/admin.toml.example", "nested/.admin.example.owner",
 "control.token","account-recovery-state.json","fnos-account-recovery-authorization.json","authorization.json","firewall-recovery-temporary.json",
 ".runtime/one","folder/admin.toml"}) do assert(archive.protected(name,false)) end
for _, name in ipairs({"admin.toml.error.txt", ".admin.error.owner", "admin.toml.example", ".admin.example.owner", ".admin.boot", "control.token", "account-recovery-state.json"}) do
 write(target .. "/" .. name, "not-for-archive")
end
write(target.."/fixture","retained")
local _,entries = scan(target)
assert(not pcall(archive.write,target,work.."/unverified.zip",entries))
local source = assert(export(work,entries))
assert(fs.lstat(source).modedec == 600 and read(source) ~= read(base))
local output = work .. "/backup.zip"
archive.write(target, output, entries)
local payload = read(output)
assert(not payload:find("not%-for%-archive") and not payload:find(doc,1,true) and not payload:find(rawbase,1,true))
local info = check(output)
archive.extract(output,info,stage)
assert(read(stage.."/fixture")=="retained")
for _, name in ipairs({"admin.toml.example", ".admin.example.owner"}) do
 assert(not fs.lstat(stage .. "/" .. name))
 -- ZIP entry names are in both its local and central headers.
 local p = work.."/import.zip"
 local alias = string.rep("X", #name)
 write(work.."/"..alias,"not-a-local-draft")
 archive.write(work, p, {{name=alias, size=17, mtime=os.time(), mode=384}})
 local bad,count = read(p):gsub(alias,name)
 assert(count == 2)
 write(p,bad)
 assert(not pcall(check,p))
end
assert(os.remove(target.."/.admin.example.owner"))
assert(os.remove(target.."/admin.toml.example"))
local change = quote(bin) .. " -cd " .. quote(target) .. " -setconf -key PasswordLogin -value false >/dev/null 2>&1"
assert(os.execute(change) == 0)
local current = read(admin)
local draft = target .. "/admin.toml.example"
local owner = target .. "/.admin.example.owner"
write(draft,"edited local recovery draft")
write(owner,"local evidence")
merge(work,stage)
assert(read(stage .. "/admin.toml") == current and read(admin) == current)
assert(read(stage.."/admin.toml.example")==read(draft) and read(stage.."/.admin.example.owner")==read(owner))
assert(fs.lstat(stage.."/admin.toml.example").modedec==600 and fs.lstat(stage.."/.admin.example.owner").modedec==600)
compare(target,stage,false)
write(draft,"edited during restore")
assert(not pcall(compare,target,stage,false))
assert(read(draft)=="edited during restore")
assert(os.rename(admin,work.."/admin.saved"))
assert(not pcall(m.base,work,remove) and not pcall(merge,work,stage))
assert(os.rename(work.."/admin.saved",admin))
local verify = assert(io.popen(quote(bin) .. " -adminCheck -cd " .. quote(stage)))
local status = json.decode(verify:read("*a")); verify:close()
assert(status.valid and not status.passwordLogin)
local previous = work .. "/previous"
assert(not pcall(activate,previous,stage) and not fs.lstat(previous))
assert(read(draft)=="edited during restore")
write(draft,read(stage.."/admin.toml.example"))
local inode = fs.lstat(draft).ino
local rename = fs.rename
fs.rename = function(a,b)
 if a == stage and b == target then return false end
 return rename(a,b)
end
assert(not pcall(activate,previous,stage) and not fs.lstat(previous))
fs.rename = rename
assert(fs.lstat(draft).ino==inode and read(draft)=="edited local recovery draft" and read(owner)=="local evidence")
compare(target,stage,false)
assert(activate(previous,stage))
assert(fs.lstat(draft).ino==inode and read(owner)=="local evidence" and read(admin)==current)
assert(fs.lstat(draft).modedec==600 and fs.lstat(owner).modedec==600)
print("PASS: protected ZIP and restore preserve target access while excluding credentials")

local old = work .. "/legacy"
assert(not archive.admin_recovery_pending(old,true))
assert(fs.mkdir(old,"700"))
local _, export_old, merge_old = helpers(old)
write(old.."/lucky_base.lkcf","legacy payload")
local _, old_entries = scan(old)
assert(os.remove(source))
local old_usage = "-baseConfInfo\n-setconf\n"
legacy_projection = {AdminWebListenPort=16601,SafeURL="",AllowInternetaccess=false}
assert(not pcall(export_old,work,old_entries)) -- failed help
for _, text in ipairs({"","-setconf\n","unknown flags: -baseConfInfo -setconf\n",
 old_usage.."-adminCheck\n",old_usage.."-adminBackupBase string\n",old_usage.."-rebuildAdminFile\n"}) do
 legacy_help = text
 assert(not pcall(export_old,work,old_entries))
end
legacy_help = old_usage
for _, name in ipairs({".admin.boot",".admin.example.owner","admin.toml.example","admin.toml.example.save",
 "ADMIN.TOML.BAK",".admin.error.owner",".admin-security.state",
 ".admin.before-migration",".admin.next",".admin.commit","admin.toml.error.txt"}) do
 write(old.."/"..name,"")
 assert(not pcall(export_old,work,old_entries) and not pcall(merge_old,work,stage))
 assert(os.remove(old.."/"..name))
end
local valid = legacy_projection
for _, bad in ipairs({{}, {AdminWebListenPort=0,SafeURL="",AllowInternetaccess=false},
 {AdminWebListenPort=80,SafeURL=""}, {AdminWebListenPort=80,AllowInternetaccess=false},
 {AdminWebListenPort=80,SafeURL="",AllowInternetaccess=1}}) do
 legacy_projection = bad
 assert(not pcall(export_old,work,old_entries))
end
legacy_projection = valid
assert(not fs.lstat(source))
local copy = assert(export_old(work,old_entries))
assert(old_entries[1].source == copy and read(copy) == "legacy payload" and fs.lstat(copy).modedec == 600)
assert(read(old.."/lucky_base.lkcf")=="legacy payload")
assert(fs.mkdir(stage,"700"))
write(stage.."/lucky_base.lkcf","legacy import")
merge_old(work,stage)
assert(read(stage.."/lucky_base.lkcf")=="legacy import")
print("PASS: missing administrator recovery markers, legacy-only export and local template preservation")
