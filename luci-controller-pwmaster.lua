module("luci.controller.pwmaster", package.seeall)

local function uciq(k)
	return (luci.util.trim(luci.util.exec("uci -q get " .. k .. " 2>/dev/null") or ""))
end

-- 节点 ID → "备注名（ID）"，内置组/直连原样返回
local function nodename(id)
	if not id or id == "" then return "（空）" end
	if id:sub(1,1) == "_" or id == "pwautog" then return id end
	local safe = id:gsub("[^A-Za-z0-9_%-]", "")
	local nm = luci.util.trim(luci.util.exec("uci -q get passwall2." .. safe .. ".remarks 2>/dev/null") or "")
	if nm ~= "" then return nm .. "（" .. id .. "）" end
	return id
end

local function esc(s)
	return ((s or ""):gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;"))
end

-- 用主题模板渲染（luci/view/pwmaster/page.htm），保持与其他 admin 页同样的框架/侧栏
local function page(title, body)
	luci.template.render("pwmaster/page", { title = title, body = body })
end

function index()
	if not nixio.fs.access("/etc/config/pwmaster") then
		return
	end
	local e
	e = entry({"admin", "services", "pwmaster"}, alias("admin", "services", "pwmaster", "main"), "pwmaster", 90)
	e.dependent = true
	e.title = "PW自动优化"
	e = entry({"admin", "services", "pwmaster", "main"}, cbi("pwmaster/main"), "自动优化设置", 10)
	e.leaf = true
	e = entry({"admin", "services", "pwmaster", "status"}, call("page_status"), "状态", 20)
	e.leaf = true
	e = entry({"admin", "services", "pwmaster", "snap"}, call("page_snap"), "快照", 30)
	e.leaf = true
	e = entry({"admin", "services", "pwmaster", "log"}, call("page_log"), "日志", 40)
	e.leaf = true
	e = entry({"admin", "services", "pwmaster", "act"}, call("act"), nil)
	e.leaf = true
end

function page_status()
	local parts = {}
	parts[#parts+1] = "<table>"
	local function row(k, v) parts[#parts+1] = "<tr><td class='k'>" .. k .. "</td><td>" .. v .. "</td></tr>" end
	row("总开关", uciq("pwmaster.main.enabled") == "1" and "启用" or "关闭")
	row("观察模式 dry_run", uciq("pwmaster.main.dry_run") == "1" and "是（只测榜不改配置）" or "否（自动回写）")
	row("保留原设置节点", uciq("pwmaster.main.keep_pinned") == "0" and "未勾选（全自动接管）" or "已勾选（保留手选）")
	row("当前默认节点", esc(nodename(uciq("passwall2.rulenode.default_node"))))
	local members = luci.util.trim(luci.util.exec("uci -q get passwall2.pwautog.urltest_node 2>/dev/null") or "")
	local mlist = {}
	for m in members:gmatch("%S+") do mlist[#mlist+1] = esc(nodename(m)) end
	row("pwautog 组成员(" .. #mlist .. ")", #mlist > 0 and table.concat(mlist, "、") or "（空）")
	local sb = luci.util.trim(luci.util.exec("pgrep -f 'bin/[s]ing-box' | head -1") or "")
	row("sing-box 进程", sb ~= "" and ("PID " .. sb) or "<b style='color:red'>未运行</b>")
	local p1070 = luci.util.exec("netstat -ltn 2>/dev/null | grep -c ':1070 '") or "0"
	row("1070 socks 端口", tonumber(p1070) and "LISTEN" or "<b style='color:red'>未监听</b>")
	local hc = luci.util.trim(luci.util.exec("curl -m 4 -s -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:1070 https://www.gstatic.com/generate_204 2>/dev/null") or "")
	row("隧道探活(gstatic 204)", hc == "204" and "UP" or ("DOWN(" .. (hc == "" and "timeout" or hc) .. ")"))
	row("watchd 看护进程", (luci.util.trim(luci.util.exec("pgrep -f '[w]atchd.sh' | head -1") or "") ~= "") and "运行中(procd)" or "未运行")
	-- 冻结只停自动动作，手动按钮不受限（代码核实）；提示正确自救顺序，防"先解冻→秒再冻"
	local frozen = nixio.fs.access("/etc/pwmaster/frozen") and
		("<b style='color:red'>已冻结</b><span class='k'>（仅停自动动作，快照页手动按钮仍可点；节点全挂时按" ..
		"更新订阅并测速回写→确认隧道UP后再点解冻恢复 的顺序自救；" ..
		"隧道还没拉起就先解冻，本小时重启计数已超，watchd 会立刻再熔断）</span>") or "正常"
	row("熔断状态", frozen)
	-- 订阅概览：增删改去 PassWall2 订阅页（单一数据源）；pwmaster 每日 sub 与探测自动覆盖全部订阅
	local subs = {}
	require("luci.model.uci").cursor():foreach("passwall2", "subscribe_list", function(s)
		subs[#subs+1] = esc(s.name or "?") .. (s.enabled == "0" and "<i>（停用）</i>" or "")
	end)
	row("订阅（" .. #subs .. " 个）", #subs > 0 and table.concat(subs, "、") ..
		"<span class='k'> · 新增/删除在 PassWall2→订阅设置 页操作，此处自动纳入测速与更新</span>" or
		"无 —— 到 PassWall2→订阅设置 添加后自动纳入本工具")
	-- 站点绑定：区分"实际已生效"与"页面指定"（期望值，未应用则不同）
	-- M6：rulenode 指 pwsel 组时，"已生效"取 clash_api 实时选择（热切后 now 即真值），
	-- API 不可达回退组 selector_default 并标注待重启生效；旧版直绑节点 ID 原样显示
	local function selnow(slot)
		local out = luci.util.exec("curl -m 2 -s http://127.0.0.1:9097/proxies/selector-pwsel_" .. slot .. " 2>/dev/null") or ""
		local n = out:match('"now": *"([^"]*)"')
		if n then return (n:gsub("^ut%-", "")) end
		return nil
	end
	local st = {}
	require("luci.model.uci").cursor():foreach("pwmaster", "site", function(s)
		if s.enabled == "1" then
			local slot = s[".name"]
			local rv = uciq("passwall2.rulenode.pwsite_" .. slot)
			local shown, hint = nodename(rv), ""
			if rv == "pwsel_" .. slot then
				local hid = selnow(slot)
				if hid then shown, hint = nodename(hid), "<span class='k'>（热切生效中）</span>"
				else shown, hint = nodename(uciq("passwall2.pwsel_" .. slot .. ".selector_default")), "<span class='k'>（待重启生效）</span>" end
			end
			st[#st+1] = esc(slot) .. "（" .. esc(s.domains or "") .. "）已生效：<b>" .. esc(shown)
				.. "</b>" .. hint .. " · 页内指定：" .. ((s.node and s.node ~= "") and esc(nodename(s.node)) or "自动择优")
		end
	end)
	row("站点绑定现况", #st > 0 and table.concat(st, "<br/>") or "无启用中的站点")
	-- 站点应用进度：running 显示进度条并每4s自动刷新；done 显示本次结果、刷新一次后清除
	local sat = luci.util.trim(luci.util.exec("cat /tmp/pwmaster/siteapply.state 2>/dev/null") or "")
	local a, b, c = sat:match("^(%a+)|(.*)|(%d+)$")
	if a == "running" and os.time() - tonumber(c or 0) > 420 then
		row("站点应用进度", "<b style='color:#e60'>无响应（超7分钟，任务可能已中断）</b> —— 见“日志”页 <button class='btn cbi-button' onclick='location.reload()'>刷新</button>")
	elseif a == "running" then
		row("站点应用进度",
			"<style>@keyframes pwbar{0%{margin-left:-45%}100%{margin-left:105%}}</style>" ..
			"<div style='background:#ddd;height:10px;border-radius:5px;overflow:hidden;width:280px'>" ..
			"<div style='background:#3847cf;width:45%;height:100%;border-radius:5px;animation:pwbar 1.4s linear infinite'></div></div>" ..
			"<span class='k'>" .. esc(b) .. " · 页面自动刷新中…</span>" ..
			"<script>setTimeout(function(){location.reload()},4000)</script>")
	elseif (a == "done" or a == "seen") and os.time() - tonumber(c or 0) <= 600 then
		-- 结果保留10分钟（done 渲染后转 seen：自动刷新只发生一次，重开页面仍能看到原因）
		if a == "done" then
			luci.util.exec("sed 's/^done/seen/' /tmp/pwmaster/siteapply.state > /tmp/pwmaster/siteapply.state.t && mv /tmp/pwmaster/siteapply.state.t /tmp/pwmaster/siteapply.state")
		end
		-- 绿=本次已生效；红=探活失败已回滚；橙=未生效/保持原绑（切换没成功要显眼）；灰=无变更/跳过
		local col = "#666"
		if b:find("已生效") then col = "#0a6"
		elseif b:find("回滚") then col = "#e60"
		elseif b:find("未生效") or b:find("不可达") or b:find("维持") or b:find("超时")
			or b:find("放弃") or b:find("失败") or b:find("未同步") or b:find("跳过") then col = "#d80" end
		local tip = a == "done" and "<span class='k'>（2.5s后自动刷新显示最新绑定）</span><script>setTimeout(function(){location.reload()},2500)</script>" or ""
		row("站点应用进度", "<b style='color:" .. col .. "'>" .. esc(b) .. "</b>" .. tip)
	end
	-- M5 起 decide 不再走 crontab（watchd 按页面时间每分钟核对），单列一行避免误读
	local dt = uciq("pwmaster.main.decide_times")
	row("探测调度（页面配置）", (dt ~= "" and esc(dt) .. " · 强制生效 " .. (uciq("pwmaster.main.force_apply") == "1" and "<b>开</b>" or "关")) or "未设置（仅手动按钮触发）")
	row("cron 任务", (esc((luci.util.exec("grep '#pwmaster' /etc/crontabs/root 2>/dev/null | tr '\\n' '; '") or ""):gsub("%s+$",""))) ..
		" · 此为每日自动更新订阅（需保留）；探测不走 cron，见上方“探测调度”")
	local etcsz = luci.util.trim(luci.util.exec("du -sk /etc/pwmaster 2>/dev/null | cut -f1") or "0")
	local mem = luci.util.trim(luci.util.exec("free | awk 'NR==2{printf \"%.0f\", $7/1024}'") or "?")
	local ov = luci.util.trim(luci.util.exec("df -h /overlay 2>/dev/null | awk 'NR==2{print $4}'") or "?")
	row("存储占用", "/etc/pwmaster " .. etcsz .. "KB · overlay 剩 " .. ov .. " · 内存可用 " .. mem .. "MB")
	-- 只提关键动作做摘要，全文留给"日志"tab，两页不重复
	local ev = luci.util.trim(luci.util.exec("grep -hE 'decide|sub done|restart|rollback|frozen|defer|FATAL' /tmp/pwmaster/pwmaster.log 2>/dev/null | tail -4") or "")
	row("最近关键事件", (ev ~= "" and ("<pre>" .. esc(ev) .. "</pre>") or "<pre>（重启后暂无）</pre>") ..
		"<a class='btn cbi-button' style='margin-top:4px' href='log'>查看完整日志 →</a>")
	parts[#parts+1] = "</table>"
	page("状态", table.concat(parts))
end

function page_log()
	local logtext = luci.util.exec("tail -n 200 /tmp/pwmaster/pwmaster.log 2>/dev/null") or "（日志为空；tmpfs 存储，重启后清空）"
	page("日志", "<pre>" .. esc(logtext) .. "</pre><button class='btn cbi-button' onclick='location.reload()'>刷新</button>")
end

function page_snap()
	local body = {}
	body[#body+1] = "<table><tr><th>文件</th><th>大小</th><th>时间</th><th>操作</th></tr>"
	local listing = luci.util.exec("ls -t /etc/pwmaster/snap/ 2>/dev/null; ls /etc/pwmaster/baseline-*.cfg 2>/dev/null | tail -5") or ""
	for line in listing:gmatch("[^\r\n]+") do
		local name = line:match("([^/]+)$")
		if name and name:match("^[%w%.%-]+%.cfg$") then
			local st = nixio.fs.stat("/etc/pwmaster/snap/" .. name) or nixio.fs.stat("/etc/pwmaster/" .. name) or {}
			local sz = st.size and string.format("%.0fKB", st.size/1024) or "?"
			local tm = st.mtime and os.date("%m-%d %H:%M", st.mtime) or "?"
			local path = (name:match("^baseline") and "/etc/pwmaster/" or "/etc/pwmaster/snap/") .. name
			body[#body+1] = "<tr><td>" .. esc(name) .. "</td><td>" .. sz .. "</td><td>" .. tm .. "</td><td>" ..
				"<button class='btn cbi-button cbi-button-negative' onclick=\"postact({op:'rollback',snap:'" .. esc(path) .. "'})\">回滚此项</button></td></tr>"
		end
	end
	body[#body+1] = "</table>"
	body[#body+1] = "<p><button class='btn cbi-button cbi-button-action' onclick=\"postact({op:'subfull'})\">更新订阅并测速回写（后台）</button>" ..
		"<button class='btn cbi-button cbi-button-action' onclick=\"postact({op:'decide'})\">立即测速并回写（后台）</button>" ..
		"<button class='btn cbi-button cbi-button-action' onclick=\"postact({op:'siteapply'})\">立即应用站点绑定</button>" ..
		"<button class='btn cbi-button' onclick=\"postact({op:'sub'})\">立即更新订阅（后台）</button>" ..
		"<button class='btn cbi-button cbi-button-negative' onclick=\"postact({op:'freeze'})\">冻结熔断</button>" ..
		"<button class='btn cbi-button' onclick=\"postact({op:'unfreeze'})\">解冻恢复</button></p>" ..
		"<p class='k'>“更新订阅并测速回写”=订阅→（节点有变则重建站点组）→测速→榜单→回写一条龙，跑完设置页“最近榜单”即最新；原两按钮保留单点功能，但前后脚分点会因任务锁互斥跳过后点的（想订阅后紧接测速请用本合并按钮）。回滚会恢复 PassWall2 配置并重启隧道（约10秒瞬断），并自动补一轮测速回写（约10分钟）——若该快照早于最近一次订阅更新，回滚带回的旧节点ID会失效，靠这轮重建恢复。冻结=停止一切自动动作（探测调度/看护拉起），本页手动按钮不受限；解冻后自动动作恢复——先让隧道UP再解冻，否则本小时重启计数已超会立刻再熔断。<br/>" ..
		"“立即应用站点绑定”=马上按你在设置页改的指定节点应用绑出口并重启隧道生效（快照+探活回滚保护），不必等下个探测时间。</p>"
	page("快照", table.concat(body))
end

function act()
	local http = require "luci.http"
	http.prepare_content("application/json")
	local op = http.formvalue("op") or ""
	if op == "rollback" then
		local s = http.formvalue("snap") or ""
		-- 白名单：仅 /etc/pwmaster(/snap)/ 下的规范 cfg 文件名，且不得含 ..（防越目录）
		-- 注意：本机 Lua 5.1 不支持对捕获组加量词，(snap/)? 恒不匹配，故拆两条模式
		if s:find("%.%.") or not (s:match("^/etc/pwmaster/snap/[%w%.%-]+%.cfg$")
			or s:match("^/etc/pwmaster/[%w%.%-]+%.cfg$")) then
			http.write('{"ok":false,"err":"bad snapshot name"}')
			return
		end
		-- 快照可能早于最近一次订阅更新，restore 带回的节点 ID 已全体悬空
		-- （pwautog 空组/站点组消失）→ 收尾自动补一轮 decide 以当前订阅重建（12-25 同类雷）
		-- 重启必须走 restart.sh（flock 串行+等旧 sing-box 退净/2001 TIME_WAIT 清零，见其头注释），
		-- 且 restore→restart→decide 整链后台化：此前直调 init.d restart 既绕锁、又同步卡死
		-- uhttpd 请求数分钟（前端 fetch 超时假报错），还可能与 watchd/decide 双源竞态 bind
		-- （s 已过白名单：仅 [A-Za-z0-9_.-]，可安全置于单引号 sh -c 内）
		local out = luci.util.exec("nohup sh -c 'sh /usr/share/pwmaster/snapshot.sh restore " .. s .. " >/dev/null 2>&1 && sh /usr/share/pwmaster/restart.sh >/dev/null 2>&1; env PW_MANUAL=1 sh /usr/share/pwmaster/pwmaster.sh decide >/dev/null 2>&1' >/dev/null 2>&1 & echo rollback-started")
		luci.util.exec("echo \"$(date '+%m-%d %H:%M:%S') rollback to " .. s:gsub("/","") .. " by web, re-decide chained\" >> /tmp/pwmaster/pwmaster.log")
		http.write('{"ok":true,"out":"' .. esc(out) .. '"}')
	elseif op == "decide" then
		luci.util.exec("nohup env PW_MANUAL=1 sh /usr/share/pwmaster/pwmaster.sh decide >/dev/null 2>&1 &")
		http.write('{"ok":true,"out":"decide started (约10分钟，见日志)"}')
	elseif op == "subfull" then
		luci.util.exec("nohup env PW_MANUAL=1 sh /usr/share/pwmaster/pwmaster.sh subfull >/dev/null 2>&1 &")
		http.write('{"ok":true,"out":"更新订阅→测速回写 链已启动（约6-12分钟，跑完榜单自动刷新，见日志）"}')
	elseif op == "sub" then
		luci.util.exec("nohup env PW_MANUAL=1 sh /usr/share/pwmaster/pwmaster.sh sub >/dev/null 2>&1 &")
		http.write('{"ok":true,"out":"订阅更新已启动（约1分钟，见日志）"}')
	elseif op == "siteapply" then
		luci.util.exec("nohup env PW_MANUAL=1 sh /usr/share/pwmaster/pwmaster.sh siteapply >/dev/null 2>&1 &")
		http.write('{"ok":true,"out":"站点绑定应用已启动（测可达约1-3分钟，含隧道重启瞬断，见日志）"}')
	elseif op == "freeze" then
		luci.util.exec("touch /etc/pwmaster/frozen; echo \"$(date '+%m-%d %H:%M:%S') frozen by web\" >> /tmp/pwmaster/pwmaster.log")
		http.write('{"ok":true,"out":"frozen"}')
	elseif op == "unfreeze" then
		luci.util.exec("sh /usr/share/pwmaster/pwmaster.sh thaw")
		http.write('{"ok":true,"out":"unfrozen"}')
	else
		http.write('{"ok":false,"err":"bad op"}')
	end
end
