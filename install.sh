#!/bin/sh
# pwmaster 安装（增量、可卸载；只加 cron 行/自己的目录/procd 服务/LuCI 页，不碰 passwall2 配置）
set -e
SRC=$(cd "$(dirname "$0")" && pwd)
DST=/usr/share/pwmaster
mkdir -p $DST /etc/pwmaster/snap /etc/pwmaster/reports
[ "$SRC" = "$DST" ] || cp $SRC/pwmaster.sh $SRC/probe.sh $SRC/decision.lua $SRC/snapshot.sh $SRC/cfprobe.sh $SRC/site.sh $SRC/restart.sh $SRC/watchd.sh $SRC/common.sh $SRC/m6patch.lua $SRC/template.sh $SRC/install.sh $SRC/uninstall.sh $DST/
chmod +x $DST/*.sh $DST/decision.lua 2>/dev/null || true
# M6：注入 sing-box 模板补丁（clash_api + _selector）；失败不阻断安装，站点绑定自动回退重启链
sh $DST/template.sh apply || echo "[!] M6 模板补丁未生效（无 passwall2 lua 模板或注入失败），站点热切换不可用，仍走重启链"
# M2/M3 LuCI 页面（controller+cbi+acl），固件没装 luci 则跳过
if [ -d /usr/lib/lua/luci/controller ] && [ -f $SRC/luci-controller-pwmaster.lua ]; then
	mkdir -p /usr/lib/lua/luci/model/cbi/pwmaster /usr/lib/lua/luci/view/pwmaster
	cp $SRC/luci-controller-pwmaster.lua /usr/lib/lua/luci/controller/pwmaster.lua
	cp $SRC/luci-cbi-main.lua /usr/lib/lua/luci/model/cbi/pwmaster/main.lua
	cp $SRC/luci-view-pwmaster-page.htm /usr/lib/lua/luci/view/pwmaster/page.htm
	cp $SRC/rpcd-acl-luci-app-pwmaster.json /usr/share/rpcd/acl.d/luci-app-pwmaster.json
	rm -rf /tmp/luci-indexcache /tmp/luci-modulecache
	/etc/init.d/rpcd reload >/dev/null 2>&1
fi
ls /etc/pwmaster/baseline-*.cfg >/dev/null 2>&1 || cp /etc/config/passwall2 /etc/pwmaster/baseline-$(date +%Y%m%d).cfg
[ -f /etc/config/pwmaster ] || cat > /etc/config/pwmaster <<'EOF'
package pwmaster

config main 'main'
	option enabled '1'
	option dry_run '1'
	option keep_pinned '1'
	option auto_rollback '1'
	option top_n '30'
	option probe_max '120'
	option cf_cap '20'
	option cf_hosts 'www.cloudflare.com one.one.one.one'
	option conn_max '25'
	option decide_times '6:30 18:30'
	option force_apply '0'
	option site_cand '5'
	option site_restart '0'
	option bark_key ''
	option bark_server 'https://api.day.app'

config site 'site1'
	option enabled '0'
	option domains ''

config site 'site2'
	option enabled '0'
	option domains ''

config site 'site3'
	option enabled '0'
	option domains ''
EOF
# M3 迁移：老配置补缺失键（bark_key 留空=通知关闭）
uci -q get pwmaster.main.conn_max >/dev/null || uci set pwmaster.main.conn_max='25'
uci -q get pwmaster.main.bark_server >/dev/null || uci set pwmaster.main.bark_server='https://api.day.app'
# M4 迁移：站点绑出口槽位与新键（site_restart=0 只回写不重启，=1 变更后立即重启）
uci -q get pwmaster.main.site_cand >/dev/null || uci set pwmaster.main.site_cand='5'
uci -q get pwmaster.main.site_restart >/dev/null || uci set pwmaster.main.site_restart='0'
# M5 迁移：探测时间页面可配 + 强制生效开关
uci -q get pwmaster.main.decide_times >/dev/null || uci set pwmaster.main.decide_times='6:30 18:30'
uci -q get pwmaster.main.force_apply >/dev/null || uci set pwmaster.main.force_apply='0'
# M7.1 迁移：CF 状态探针域可配（老配置补默认；若关心特定图床站，改成其域名）
uci -q get pwmaster.main.cf_hosts >/dev/null || uci set pwmaster.main.cf_hosts='www.cloudflare.com one.one.one.one'
for sc in site1 site2 site3; do
	uci -q get pwmaster.$sc >/dev/null || { uci set pwmaster.$sc=site; uci set pwmaster.$sc.enabled='0'; uci set pwmaster.$sc.domains=''; }
done
uci commit pwmaster
# M3 迁移：清掉历史 #pwmaster cron（含旧版 watch/decide 行），仅剩订阅 1 条；
# decide 改由 watchd tick 按页面 decide_times 调度（M5）
sed -i '/#pwmaster/d' /etc/crontabs/root
cat >> /etc/crontabs/root <<'EOF'
0 6 * * * sh /usr/share/pwmaster/pwmaster.sh sub #pwmaster
EOF
/etc/init.d/cron enabled || /etc/init.d/cron enable
/etc/init.d/cron reload 2>/dev/null || /etc/init.d/cron restart
# M3 procd 看护
cp $SRC/init-pwmaster /etc/init.d/pwmaster
chmod +x /etc/init.d/pwmaster
/etc/init.d/pwmaster enable
/etc/init.d/pwmaster restart
echo "installed. 默认 dry_run=1（观察模式：只测速出榜不动配置）。"
echo "转全自动：uci set pwmaster.main.dry_run=0 && uci commit pwmaster（或在 Web 页取消勾选）"
echo "看护：procd watchd 已启动（60s 一轮）；cron 仅剩每日订阅，探测按页面“自动探测时间”由 watchd 调度"
echo "Web：LuCI → 服务 → pwmaster（设置/状态/日志/快照）"
