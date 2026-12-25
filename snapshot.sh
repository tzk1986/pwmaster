#!/bin/sh
# 快照管理：save [tag] | restore <file> | list | rollback [n=最近一份]
DIR=/etc/pwmaster/snap
KEEP=10
case "$1" in
save)
	mkdir -p "$DIR"
	f="$DIR/$(date +%Y%m%d-%H%M%S)-${2:-auto}.cfg"
	cp /etc/config/passwall2 "$f" && echo "$f"
	ls -1t "$DIR"/*.cfg 2>/dev/null | tail -n +$((KEEP+1)) | xargs -r rm -f
	;;
restore)
	[ -f "$2" ] || { echo "no such snapshot: $2" >&2; exit 1; }
	cp "$2" /etc/config/passwall2
	uci commit passwall2
	;;
list) ls -1t "$DIR"/*.cfg 2>/dev/null ;;
rollback)
	f=$(ls -1t "$DIR"/*.cfg 2>/dev/null | sed -n "${2:-1}p")
	[ -n "$f" ] || { echo "no snapshot" >&2; exit 1; }
	sh "$0" restore "$f"; echo "rolled back to $f"
	;;
*) echo "usage: snapshot.sh save|restore|list|rollback" >&2; exit 1 ;;
esac
