-- Run with Lua 5.1. All configuration and permission checks use memory-only
-- fixtures, never a mounted router configuration, UCI or a live service.
local dir = "/fixture/config"
local code = string.rep("ad", 16)
local content = "Lucky first-time setup\n\nSetup code: " .. code ..
 "\n\nEnter this one-time code only in your Lucky setup wizard.\nThe code changes after use or restart. Keep this file private.\n"
local source = dir .. "/setup.txt"
local function stat(kind,size)
 return {type=kind,size=size or 0,uid=0,nlink=1,modedec=600,modestr="rw-------",ctime=1,mtime=1,ino=1,dev=1}
end
local files = {
 ["/fixture"]=stat("dir"), [dir]=stat("dir"), [source]=stat("reg",#content),
 [dir.."/lucky_base.lkcf"]=stat("reg",1024), ["/usr/bin/lucky"]=stat("reg",4096)
}
local raw, reads, changed = content, 0, false
local fs = { access=function() return true end, lstat=function(path)
 if not files[path] then return nil,2 end
 return files[path]
end }
package.preload["nixio.fs"]=function() return fs end
package.preload["nixio"]=function() return {bin={crc32=function() return 1 end}} end
package.preload["luci.jsonc"]=function() return {} end
package.preload["luci.ip"]=function() return {new=function(addr)
 if addr=="2001:db8::" or addr=="10.0.0.1" or addr=="::ffff:c000:201" then
  return {is6mapped4=function() return addr=="::ffff:c000:201" end}
 end
end} end
local lua="luci-app-lucky/root/usr/lib/lua/luci/"
local core,archive,rules=dofile(lua.."lucky_core.lua"),dofile(lua.."lucky_archive.lua"),dofile(lua.."lucky_rules.lua")
local function reader(value)
 return {read=function() return value end,close=function() end}
end
io.popen=function(command)
 assert(command:match("^/sbin/uci %-q get "))
 return reader(dir.."\n")
end
io.open=function(path,mode)
 assert(mode=="rb")
 if path=="/proc/meminfo" then return reader("MemAvailable: 1024") end
 if path==dir.."/lucky_base.lkcf" then return reader(string.rep("b",1024)) end
 assert(path==source)
 reads=reads+1
 if changed then files[source].ino=files[source].ino+1 end
 return reader(raw)
end
local status=core.status()
assert(status.setupPending and not status.setupCode and reads==0)
assert(core.setup_code().setupCode==code and reads==1)
local function reject()
 local ok, reason=pcall(core.setup_code)
 assert(not ok and not tostring(reason):find(code,1,true))
end
for field,invalid in pairs({type="lnk",uid=1,nlink=2,modedec=644,size=4096}) do
 local old=files[source][field]
 files[source][field]=invalid
 reject()
 files[source][field]=old
end
assert(reads==1)
for _,name in ipairs({"admin.toml",".admin.boot",".admin.commit",".setup.restore"}) do
 files[dir.."/"..name]=stat("reg")
 reject()
 files[dir.."/"..name]=nil
end
for _,bad in ipairs({code,content.." ",content:gsub("Setup code", "Another code"),(content:gsub("ad","xx",1))}) do
 raw=bad; files[source].size=#raw
 reject()
end
raw=content; files[source].size=#content; changed=true
reject()
for _,name in ipairs({"setup.txt","SETUP.TXT.bak","nested/setup.txt",".setup.restore","setup-restore.error.txt"}) do
 assert(archive.protected(name,false))
end
local body="@default # LAN\n# custom peer\n10.0.0.1\n2001:db8::/64 # trusted\n"
assert(rules.validate(body,false)==body)
for _,invalid in ipairs({"@unknown","10.0.0.1/33","2001:db8::/129","10.0.0.1/01","::ffff:c000:201/120","foo/24"}) do
 assert(not pcall(rules.validate,invalid,false))
end
assert(not pcall(rules.validate,"@default",true))
assert(not pcall(rules.validate,"10.0.0.1 # inline",true))
print("PASS: explicit setup read, file ownership, exact header and trailer, replacement, backup exclusions and LAN rule validation")
