#!/bin/sh
# pwmaster 卸载：恢复基线配置 → 清 cron → 删文件，回到 pwmaster 之前的正常状态
echo "[!] 将恢复 passwall2 基线配置并重启隧道（约10s瞬断），pwmaster 全部痕迹清除。"
# 先停 watchd 服务：否则 revert 之后、删脚本之前，watchd 循环里的 template.sh check
# 可能把补丁又打回（虽 30 分钟节流降低概率，但卸载须确定性还原）。disable 也一并前置。
/etc/init.d/pwmaster stop >/dev/null 2>&1 || true
/etc/init.d/pwmaster disable >/dev/null 2>&1 || true
# M6：再还原 passwall2 lua 模板（删 clash_api/_selector 注入），须在删文件目录之前
sh /usr/share/pwmaster/template.sh revert 2>/dev/null || true
b=$(ls /etc/pwmaster/baseline-*.cfg 2>/dev/null | tail -1)
[ -n "$b" ] && { cp "$b" /etc/config/passwall2; uci commit passwall2; } || {
	# 无基线时兜底清 pwmaster 分流痕迹
	for i in $(uci show passwall2 2>/dev/null | sed -n "s/^passwall2\.\(pwsite_[^.]*\)=.*/\1/p" | tr -d "'"); do
		uci -q delete passwall2.rulenode.$i; uci -q delete passwall2.$i
	done
	# M6：清站点出口组残留（基线恢复路径整文件覆盖已含此效果，此处兜底）
	for i in $(uci show passwall2 2>/dev/null | sed -n "s/^passwall2\.\(pwsel_[^.]*\)=.*/\1/p" | tr -d "'"); do
		uci -q delete passwall2.$i
	done
	uci -q commit passwall2
	sg=$(uci -q get passwall2.rulenode.shunt_group)
	[ -n "$sg" ] && uci set passwall2.rulenode.shunt_group="$(echo $sg | tr ' ' '\n' | grep -v '^pwsite_' | tr '\n' ' ' | sed 's/[[:space:]]*$//')" && uci commit passwall2
}
rm -f /etc/config/pwmaster
sed -i '/#pwmaster/d' /etc/crontabs/root
rm -f /etc/init.d/pwmaster
rm -f /usr/lib/lua/luci/controller/pwmaster.lua /usr/share/rpcd/acl.d/luci-app-pwmaster.json
rm -rf /usr/lib/lua/luci/model/cbi/pwmaster /usr/lib/lua/luci/view/pwmaster /tmp/luci-indexcache /tmp/luci-modulecache
/etc/init.d/rpcd reload >/dev/null 2>&1
rm -rf /usr/share/pwmaster /etc/pwmaster /tmp/pwmaster /var/lock/pwmaster*.lock
# 重启 passwall2 必须等旧 sing-box 退净+2001 上 TIME_WAIT 清零，否则 sing-box bind 报
# address already in use（无 SO_REUSEADDR），卸载后主隧道反而起不来——正是 restart.sh 根治之雷，
# 但 restart.sh 已随目录删除无法复用，故此处内联同款等待逻辑
/etc/init.d/passwall2 stop >/dev/null 2>&1
down() { busybox pgrep -f 'bin/[s]ing-box' >/dev/null && return 0; netstat -tan 2>/dev/null | grep -q ':2001 ' && return 0; return 1; }
i=0
while down; do
	[ $i -ge 70 ] && break
	i=$((i+1)); sleep 1
done
if down; then busybox pgrep -f 'bin/[s]ing-box' 2>/dev/null | xargs -r kill -9 2>/dev/null; sleep 1; fi
/etc/init.d/passwall2 start >/dev/null 2>&1
sleep 8
curl -m 6 -o /dev/null -s -x socks5h://127.0.0.1:1070 -w 'health %{http_code}\n' https://www.gstatic.com/generate_204
echo "uninstalled."
