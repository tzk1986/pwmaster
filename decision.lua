-- pwmaster 决策：读 probe.txt（id ms1 ms2 原名）+ keep_pinned 开关，输出 TOP30 uci 回写命令脚本
-- 用法: lua decision.lua [TOPN] [probe.txt] > /tmp/pwmaster/apply-gen.sh
local topn = tonumber(arg[1]) or 30
local function uci_get(k)
	local p = io.popen("uci -q get " .. k .. " 2>/dev/null")
	local v = (p:read("*a") or ""):gsub("%s+$", "")
	p:close()
	if v == "" then return nil end
	return v
end
local lines = {}
for l in io.lines(arg[2] or "/tmp/pwmaster/probe.txt") do
	local id, m1, m2, rm = l:match("^(%S+)%s+(%d+)%s+(%d+)%s+(.*)$")
	if id then lines[#lines+1] = {id=id, m1=tonumber(m1), m2=tonumber(m2), rm=rm} end
end
table.sort(lines, function(a,b) return (a.m1+a.m2) < (b.m1+b.m2) end)
local top = {}
for i=1, math.min(topn, #lines) do top[#top+1] = lines[i] end
if #top == 0 then io.stderr:write("no alive nodes\n") os.exit(1) end

-- keep_pinned=1(默认)：保留用户手选节点。若 rulenode.default_node 是具体节点且不在榜内，追加为组末成员(hold)
-- keep_pinned=0：全自动，回写里带 default_node='pwautog' 接管
local kp = uci_get("pwmaster.main.keep_pinned") or "1"
local pin = uci_get("passwall2.rulenode.default_node")
local held = nil
if kp == "1" and pin and pin ~= "pwautog" and pin:sub(1,1) ~= "_"
   and uci_get("passwall2."..pin..".type") then
	local inlist = false
	for _, n in ipairs(top) do if n.id == pin then inlist = true end end
	if not inlist then held = pin end
end

local d = os.date("%m%d")
local b3 = 0
for i=1, math.min(3, #top) do b3 = b3 + top[i].m1 end
local q = function(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local strip = "s/^[0-9][0-9]*@[0-9]*ms-//;s/^[0-9][0-9]*@hold-//"

-- M9-A 降频门槛：新 TOP 集合与现行 urltest_node 差异比例 < member_churn% 且 top3 未剧变
-- → 轻量 apply-gen（刷备注不动组）+ changed.flag=0，_decide 据此跳过 restart。
-- 结构性前提不满足（首轮空组/keep_pinned=0 但 default_node 未接管/held 新出现）恒 CHANGED=1。
local mc = tonumber(uci_get("pwmaster.main.member_churn")) or 15
local cur = {}
local cv = (uci_get("passwall2.pwautog.urltest_node") or ""):gsub("'", "")
for w in cv:gmatch("%S+") do cur[#cur+1] = w end
local newset, curset = {}, {}
for _, x in ipairs(top) do newset[x.id] = true end
if held then newset[held] = true end
for _, x in ipairs(cur) do curset[x] = true end
local diff = 0
for id in pairs(newset) do if not curset[id] then diff = diff + 1 end end
for id in pairs(curset) do if not newset[id] then diff = diff + 1 end end
local churn = diff * 100 / math.max(#cur, #top + (held and 1 or 0), 1)
local t3 = 0
for i = 1, math.min(3, #top) do
	for j = 1, math.min(3, #cur) do
		if top[i].id == cur[j] then t3 = t3 + 1 break end
	end
end
local changed = 1
if mc > 0 and #cur > 0 and churn < mc and t3 >= 2
   and (kp == "1" or pin == "pwautog") then changed = 0 end
local cf = io.open("/tmp/pwmaster/changed.flag", "w")
if cf then cf:write(changed) cf:close() end

local out = {}
-- 注意: uci show 输出里 section 名带引号(如 passwall2.'0TgdwTsx'.group)，必须 tr -d 引号后再喂给 uci delete
-- 弃用"TOP30 组标签"方案（会覆盖订阅 group 字段致分组丢失）：只兜底清掉遗留标签；
-- 备注前缀先全量剥净、再按本轮榜单重打，节点分组永远跟随订阅
out[#out+1] = "for i in $(uci show passwall2 | sed -n \"s/^passwall2\\.\\([^.]*\\)\\.group='TOP30'/\\1/p\" | tr -d \"'\"); do uci -q delete passwall2.$i.group; done"
out[#out+1] = "for i in $(uci show passwall2 | sed -n \"s/^passwall2\\.\\([^.]*\\)\\.remarks='[0-9][0-9]*@.*/\\1/p\" | tr -d \"'\"); do v=$(uci -q get passwall2.$i.remarks | sed '" .. strip .. "'); uci -q set passwall2.$i.remarks=\"$v\"; done"
if changed == 1 then
	out[#out+1] = "uci delete passwall2.pwautog.urltest_node"
end
out[#out+1] = "uci set passwall2.pwautog.remarks=" .. q(string.format("TOP30-%s best3 %dms%s", d, b3, held and " +hold" or ""))
out[#out+1] = "uci set passwall2.pwautog.urltest_url='https://www.youtube.com/generate_204'"
out[#out+1] = "uci set passwall2.pwautog.urltest_interval='3m'"
-- M9-A：tolerance 50→80，urltest 3m 探测下降低组内切换抖动（组稳定是轻量化的前提）
out[#out+1] = "uci set passwall2.pwautog.urltest_tolerance='80'"
for i, n in ipairs(top) do
	if changed == 1 then
		out[#out+1] = string.format("uci add_list passwall2.pwautog.urltest_node=%s", q(n.id))
	end
	out[#out+1] = string.format("uci set passwall2.%s.remarks=%s\"$(uci get passwall2.%s.remarks | sed '%s')\"", n.id, q(string.format("%02d@%dms-", i, n.m1)), n.id, strip)
end
if held then
	local i = #top + 1
	if changed == 1 then
		out[#out+1] = string.format("uci add_list passwall2.pwautog.urltest_node=%s", q(held))
	end
	out[#out+1] = string.format("uci set passwall2.%s.remarks=%s\"$(uci get passwall2.%s.remarks | sed '%s')\"", held, q(string.format("%02d@hold-", i)), held, strip)
end
out[#out+1] = "uci set passwall2.rulenode.type='sing-box'"
if kp ~= "1" then
	out[#out+1] = "uci set passwall2.rulenode.default_node='pwautog'"
end
print(table.concat(out, "; "))
-- 榜单报告（M2 页面/日志直接读）
local rep = io.open("/tmp/pwmaster/report.txt", "w")
rep:write(string.format("TOP%d 榜 %s（路由器端双目标测速）keep_pinned=%s", #top, d, kp))
if held then rep:write(" (hold " .. held .. ")") end
rep:write(string.format(" churn=%.1f%% top3同=%d/3 门槛=%d%% → %s\n", churn, t3, mc, changed == 0 and "组稳定免重启" or "回写生效"))
for i, n in ipairs(top) do
	rep:write(string.format("%02d %4d %4d %4d  %s %s\n", i, n.m1, n.m2, n.m1+n.m2, n.id, n.rm))
end
if held then
	rep:write(string.format("%02d  ---  ---  ---  %s [手选保留] %s\n", #top+1, held, uci_get("passwall2."..held..".remarks") or ""))
end
rep:close()
