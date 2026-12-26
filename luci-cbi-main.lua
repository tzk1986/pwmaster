-- pwmaster 设置页：映射 /etc/config/pwmaster
local fs = require "nixio.fs"

local cur = luci.util.trim(luci.util.exec("uci -q get passwall2.rulenode.default_node 2>/dev/null") or "")
if cur == "" then cur = "pwautog" end
-- 手选节点显示"名称（ID）"，别只给指纹
if cur ~= "pwautog" then
	local safe = cur:gsub("[^A-Za-z0-9_%-]", "")
	local nm = luci.util.trim(luci.util.exec("uci -q get passwall2." .. safe .. ".remarks 2>/dev/null") or "")
	if nm ~= "" then cur = nm .. "（" .. cur .. "）" end
end

m = Map("pwmaster", "PW自动优化（pwmaster）",
	"路由器端自动测速-择优-回写工具。勾选<b>保留原设置节点</b>（默认）：你在 PassWall2 里手动选定的节点会被保留——自动组更新榜单时把它追加为组末成员，不改动默认节点、不重启隧道；取消勾选：全自动接管，默认节点会被切回 pwautog 自动组。<br/>（当前默认节点：" .. cur .. "）")

s = m:section(TypedSection, "main", "参数设置")
s.anonymous = true

o = s:option(Flag, "enabled", "启用工具", "总开关。关闭后自动链（探测调度/看护）全部降频空转，快照页手动按钮不受影响。")
o.default = "1"
o.rmempty = false

o = s:option(Flag, "keep_pinned", "保留原设置节点", "勾选=保留手动选定的节点（追加为组末成员，不接管不重启）；不勾选=全自动接管。")
o.default = "1"
o.rmempty = false

o = s:option(Flag, "dry_run", "观察模式（试运行）", "只测速出榜单，不修改 PassWall2 配置。建议新装先观察几天再关闭。")
o.default = "0"
o.rmempty = false

o = s:option(Flag, "auto_rollback", "健康失败自动回滚", "回写重启后探活失败，自动回滚上一快照→基线并熔断。")
o.default = "1"
o.rmempty = false

o = s:option(Value, "top_n", "入组成员上限", "榜单前 N 个写入自动组（手选保留节点额外追加，不占名额）。")
o.datatype = "and(uinteger,min(1),max(200))"
o.default = "30"

o = s:option(Value, "member_churn", "组稳定门槛（%）", "全自动接管时新榜单与现行自动组的差异比例低于此值且前三名未剧变，则只刷新备注、不改组不重启隧道（名单实时性由组内 urltest 3 分钟自测兜底）。设 0=每轮必回写必重启。")
o.datatype = "uinteger"
o.default = "15"

o = s:option(Value, "probe_max", "单轮探测节点上限", "一轮最多测多少个节点。")
o.datatype = "uinteger"
o.default = "120"

o = s:option(Value, "probe_ttl", "增量探测缓存时效（小时）", "订阅换血后的联动重建只测缓存过期节点：实体指纹命中且未过期直接沿用分数，只真测新增/过期节点。0=禁用增量（每轮全量）。死节点固定最快 6 小时复测；每日定时 decide 始终全量，是缓存失真的最终校准。")
o.datatype = "uinteger"
o.default = "48"

o = s:option(Value, "cf_cap", "图床探测日配额", "每天最多探测图床 CF 状态次数，防流量限制。")
o.datatype = "uinteger"
o.default = "20"

o = s:option(Value, "cf_hosts", "CF 状态探测域名", "CF 探针实际访问的域名（空格分隔，建议 2 个以上，≥2 个被挑战才判全局挑战）。默认探 CF 官方站；若你关心的图床是特定站点（例：<b>c0.example-img.com c1.example-img.com</b>），改成对应域名。留空=用默认。")
o.rmempty = true
o.placeholder = "www.cloudflare.com one.one.one.one"

o = s:option(Value, "decide_times", "自动探测时间（时:分）", "多个时间用空格或逗号分隔，例：<b>2:00 14:30</b>。看护进程每分钟核对一次，到点自动跑一轮“测速→择优→回写”，<b>改这里即可，无需动 crontab</b>（原 6:30/18:30 的 cron 已移除）。留空=不自动探测，只留手动按钮。")
o.default = "6:30 18:30"
o.rmempty = true

o = s:option(Flag, "force_apply", "强制生效（忽略连接顺延）", "默认关：需重启隧道时若活跃连接数超过下方阈值则本轮顺延，避免打断下载/通话。勾选：无视连接数，到点必回写并重启隧道——适合凌晨等人少时段（配 2:00 这类时间点）。")
o.default = "0"
o.rmempty = false

o = s:option(Value, "conn_max", "重启顺延阈值（连接数）", "全自动接管需重启隧道时，若当前活跃 TCP 连接数超过此值则本轮顺延，避免打断下载/通话。勾选上方“强制生效”后此项无效。")
o.datatype = "uinteger"
o.default = "25"

o = s:option(Flag, "site_restart", "站点变更立即重启", "作用于自动链：探测到点跑时若绑定有变，默认关=只更新配置随下次重启/订阅自然生效（无感）；勾选=立即重启隧道（受顺延阈值保护）。注意：改完“指定节点”点保存并应用只是记下期望值，真正应用要等下一轮探测——想马上生效请去<b>“快照”页点“立即应用站点绑定”按钮</b>（无视本开关与顺延，探活失败自动回滚）。")
o.default = "0"
o.rmempty = false

o = s:option(Value, "bark_key", "Bark 设备 Key", "填写后冻结/回滚/看护拉起等事件推送 Bark；留空=不通知。")
o.optional = false
o.rmempty = true

o = s:option(Value, "bark_server", "Bark 服务器", "默认官方 api.day.app，自建可改。")
o.default = "https://api.day.app"
o.rmempty = true

-- M4 按站点绑出口（槽位可自由增删，同一节点可绑多个站点）
s2 = m:section(TypedSection, "site", "按站点绑出口（自动择优）")
s2.anonymous = false
s2.addremove = true
s2.description = "点“添加”可增加任意多个站点槽。勾选启用并填域名（逗号分隔，自动覆盖其子域）。每轮决策时工具会实测榜单前几个节点对该站点的可达性，自动绑定最快合格节点；<b>下拉指定了节点就优先绑它</b>，留空=自动择优（现绑仍可达就不换）。同一节点可绑到多个站点。删除站点槽后其分流自动清除。<br/><b>改完此处直接点页面下方“保存并应用”即自动应用站点绑定</b>（约几秒后后台执行：实测所绑节点可达→写入→重启隧道生效，探活失败自动回滚；绑定无变化则不动隧道）。生效情况看“状态”页“站点绑定现况”。"

o = s2:option(Flag, "enabled", "启用")
o.default = "0"
o.rmempty = false

o = s2:option(Value, "domains", "域名")
o.placeholder = "例：www.example.com,example.org"
o = s2:option(Value, "node", "指定节点")
o.rmempty = true
o.placeholder = "不选=自动择优"
-- M7.2 CF IP 兜底开关：域名解析落在 Cloudflare 网段时，该分流规则追加站点<b>实际解析到的 CF IP</b>
-- （非全量官方网段，避免误伤其它 CF 站），防止手机浏览器 DoH/ECH+QUIC 场景 sing-box
-- 嗅不到域名而绕开站点分流。取消=该槽不写兜底 IP
-- 注意：此处必须用独立变量，勿复用 o——下方枚举循环的 o:value() 属"指定节点"Value 选项，
-- Flag 无 value 方法，复用 o 会在页面渲染时 nil 报错整页 500（12-25 实发教训）
ocf = s2:option(Flag, "cf_fallback", "CF IP 兜底（防 QUIC/ECH 绕过分流）")
ocf.default = "1"
ocf.rmempty = false
ocf.description = "站点域名解析结果命中 Cloudflare 网段时自动启用：每轮把站点域名实际解析到的 CF IP 写入分流规则（v4/v6，随解析刷新），加密 QUIC 图片流量即使嗅不到域名也按目标 IP 走本槽绑定节点。只写实解析 IP，不会把其它 Cloudflare 站一起拖进来。多站点同时命中时仅首个槽生效。一般无需关闭。"
-- 枚举 passwall2 全部真实节点（排除 _direct 等伪节点与自动组）。
-- 当前自动组(pwautog urltest_node)成员置顶为"[TOP30 入选]"，其余按订阅组排序；
-- 纯显示层分组，不改节点数据，订阅组永不破坏
local ucn = luci.model.uci.cursor()
local sel = {}
local mem = ucn:get("passwall2", "pwautog", "urltest_node")
if type(mem) == "table" then
	for _, m in ipairs(mem) do sel[m] = true end
elseif type(mem) == "string" then
	for m in mem:gmatch("%S+") do sel[m] = true end
end
local nlist = {}
ucn:foreach("passwall2", "nodes", function(s)
	local id = s[".name"]
	-- 伪节点（分流组 _shunt/自动组 _urltest/直连 _direct 等）protocol 首字符为 _
	local pr = s.protocol and tostring(s.protocol) or ""
	if id:sub(1, 1) ~= "_" and id ~= "pwautog" and pr:sub(1, 1) ~= "_" then
		local nm = s.remarks and tostring(s.remarks) or id
		if nm == "" then nm = id end
		if sel[id] then
			nlist[#nlist + 1] = { id, "\1", nm, "[TOP30 入选] " .. nm .. "（" .. id .. "）" }
		else
			local grp = s.group and tostring(s.group) or "未分组"
			if grp == "" then grp = "未分组" end
			nlist[#nlist + 1] = { id, grp, nm, "[" .. grp .. "] " .. nm .. "（" .. id .. "）" }
		end
	end
end)
table.sort(nlist, function(a, b)
	if a[2] ~= b[2] then return a[2] < b[2] end
	return a[3] < b[3]
end)
for _, n in ipairs(nlist) do o:value(n[1], n[4]) end

-- /tmp 重启即失：优先现榜，空则兜底读 /etc 里最新归档
local rep = fs.readfile("/tmp/pwmaster/report.txt")
if not rep or rep == "" then
	local f = luci.util.trim(luci.util.exec("ls /etc/pwmaster/reports/top-*.txt 2>/dev/null | tail -1") or "")
	if f ~= "" then rep = fs.readfile(f) end
end
if rep and rep ~= "" then
	t = s:option(DummyValue, "_report", "最近榜单")
	t.rawhtml = true
	t.container = true
	t.cfgvalue = function(self, section)
		return "<pre style='white-space:pre-wrap'>" .. (rep:gsub("&", "&amp;"):gsub("<", "&lt;")) .. "</pre>"
	end
end

-- 原生“保存并应用”提交后自动应用站点绑定：延时 3s 待 uci commit 完成再后台跑
-- site.sh（force 模式）；绑定无变化时不动隧道，仅实测站点可达。
-- 只认 cbi.apply：单纯“保存”不触发应用（用户 12-24 反馈：点保存也被探活不合理）
if luci.http.formvalue("cbi.apply") then
	luci.util.exec("(sleep 3; nohup sh /usr/share/pwmaster/pwmaster.sh siteapply >/dev/null 2>&1) >/dev/null 2>&1 &")
end

return m
