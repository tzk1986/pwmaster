#!/bin/sh
# pwmaster M6 模板补丁管理：apply（幂等注入）| revert（还原）| check（升级覆盖后自愈）
# 安全链：备份→lua 注入→loadfile 语法校验→任一失败立即还原备份
T=/usr/lib/lua/luci/passwall2/util_sing-box.lua
SP=/usr/share/pwmaster
. $SP/common.sh	# log

apply() {
	[ -f "$T" ] || { log "tpl: no template, skip M6"; return 1; }
	grep -q pwmaster-m6 "$T" && { log "tpl: already patched"; return 0; }
	cp -a "$T" "$T.pwbak" || { log "tpl: backup fail"; return 1; }
	if ! lua "$SP/m6patch.lua" >/dev/null 2>&1; then
		log "tpl: patch fail, restore"
		cp -a "$T.pwbak" "$T"
		return 1
	fi
	if ! lua -e "assert(loadfile('$T'))" 2>/dev/null; then
		log "tpl: syntax fail, restore"
		cp -a "$T.pwbak" "$T"
		return 1
	fi
	log "tpl: patched ok (restart passwall2 to take effect)"
	return 0
}

revert() {
	if [ -f "$T.pwbak" ]; then
		cp -a "$T.pwbak" "$T" && rm -f "$T.pwbak"
		log "tpl: reverted to original"
	fi
}

case "$1" in
apply) apply ;;
revert) revert ;;
check)
	# passwall2 升级会覆盖模板：发现补丁丢失自动补回（随下次隧道重启生效，不主动重启）
	# watchd 每分钟调用，此处 30 分钟节流：补丁持续失败（升级改锚点）时不刷爆日志
	now=$(date +%s); last=$(cat /tmp/pwmaster/tplcheck.ts 2>/dev/null)
	[ -n "$last" ] && [ $((now-last)) -lt 1800 ] && exit 0
	mkdir -p /tmp/pwmaster 2>/dev/null; echo "$now" > /tmp/pwmaster/tplcheck.ts
	[ -f "$T" ] && ! grep -q pwmaster-m6 "$T" && apply
	;;
*) echo "usage: template.sh apply|revert|check" >&2; exit 1 ;;
esac
