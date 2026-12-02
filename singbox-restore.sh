#!/bin/sh
# ============================================================
# sing-box 服务文件备份还原 (配套 singbox-supervise.sh)
#
# 自动扫描 /etc/init.d/sing-box.bak*，列出并标注每个备份的状态：
#   supervise 态 / 原始态（command_background）
# 选中后还原到 /etc/init.d/sing-box，重启并验收端口。
#
# 用法:
#   sh singbox-restore.sh        # 列出备份，交互选编号
#   sh singbox-restore.sh 2      # 直接还原第 2 个（非交互）
#
# 安全: 还原前自动把当前状态另存 .bak.pre-restore.XXXX，选错可反悔。
# ============================================================

set -e

SVC="/etc/init.d/sing-box"
PREFIX="/etc/init.d/sing-box.bak"
PORT_MARK=":31501"
LOG="/etc/sing-box/logs/sing-box.log"

echo "==> 检查环境"
[ "$(id -u)" = "0" ] || { echo "[X] 需要 root 运行"; exit 1; }
command -v rc-service >/dev/null 2>&1 || { echo "[X] 不是 openrc 系统"; exit 1; }

BACKUPS=$(ls -1 ${PREFIX}* 2>/dev/null | grep -v 'pre-restore' | sort || true)
[ -n "$BACKUPS" ] || { echo "[X] 没找到任何备份文件"; exit 1; }

label() {
    f="$1"
    sp=$(grep -c '^supervisor=' "$f" 2>/dev/null || true)
    cb=$(grep -c '^command_background=' "$f" 2>/dev/null || true)
    if [ "$sp" -gt 0 ]; then
        echo "supervise 态（保活）"
    elif [ "$cb" -gt 0 ]; then
        echo "原始态（command_background，无 respawn）"
    else
        echo "未知态"
    fi
}

echo ""
echo "==> 找到的备份："
i=0
printf '%s\n' "$BACKUPS" | while read -r b; do
    i=$((i + 1))
    printf '  [%s] %s  ->  %s\n' "$i" "$(basename "$b")" "$(label "$b")"
done

TOTAL=$(printf '%s\n' "$BACKUPS" | wc -l)

if [ -n "$1" ]; then
    choice="$1"
else
    printf "\n输入要还原的编号 (1-%s): " "$TOTAL"
    read -r choice </dev/tty
fi

case "$choice" in
    ''|*[!0-9]*) echo "[X] 编号不合法"; exit 1 ;;
esac
[ "$choice" -ge 1 ] 2>/dev/null && [ "$choice" -le "$TOTAL" ] 2>/dev/null || { echo "[X] 编号超出范围"; exit 1; }

TARGET=$(printf '%s\n' "$BACKUPS" | sed -n "${choice}p")
echo ""
echo "[i] 选定: $(basename "$TARGET")  ->  $(label "$TARGET")"

echo ""
echo "==> 还原中"
CUR_BAK="${SVC}.bak.pre-restore.$(date +%Y%m%d%H%M%S)"
cp "$SVC" "$CUR_BAK"
echo "[OK] 当前状态已另存: $(basename "$CUR_BAK")"
cp "$TARGET" "$SVC"
chmod +x "$SVC"
rc-service sing-box zap 2>/dev/null || true
rm -f /var/run/sing-box.pid
rc-service sing-box start

echo ""
echo "==> 验收（轮询端口最多 20 秒）"
rc-service sing-box status || true
OK=no
i=0
while [ "$i" -lt 10 ]; do
    if ss -tln 2>/dev/null | grep -q "$PORT_MARK"; then OK=yes; break; fi
    i=$((i + 1)); sleep 2
done
echo "--- 服务文件关键行 ---"
grep -E '^(command_args|supervisor|respawn|command_background)' "$SVC" || true
echo "--- 进程 ---"
ps aux | grep '[s]ing-box run' || echo "(无进程)"
if [ "$OK" = "yes" ]; then
    echo "[OK] $PORT_MARK 已监听，sing-box 运行中"
else
    echo "[!] 端口未监听，检查 $LOG"
fi
echo ""
echo "==> 完成。反悔就用: cp $CUR_BAK $SVC && rc-service sing-box restart"
