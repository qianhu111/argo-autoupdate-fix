#!/bin/sh
# ============================================================
# sing-box 主服务保活补丁 (Alpine openrc + supervise-daemon)
#
# 解决的问题与 argo-supervise.sh 不同：
#   argo 那条是 cloudflared 自动更新后 exit 11，init 系统不拉起。
#   这一条是 sing-box 主进程被 OOM 杀掉（或任何原因崩溃）后，
#   fscarmen 生成的 /etc/init.d/sing-box 用 command_background="yes"，
#   openrc 不 respawn；且 started 标记残留，导致 start 报
#   "already been started"、status 报 "crashed"，永远起不来。
#
# 做法: 把 command_background="yes" 换成 supervisor="supervise-daemon"
#       + respawn_delay=5 + respawn_max=0，被杀后 5 秒自动拉起。
#       同时删掉该文件自带的 stop() / reload() 自定义函数——
#       它们用 start-stop-daemon 手动操作 pidfile，会绕过 supervisor
#       导致状态错乱；保留 start_pre（启 nginx）与 stop_post（停 nginx）。
#
# 幂等: 重复运行结果一致。
# 回滚: 用自动备份的 /etc/init.d/sing-box.bak.b.XXXX
#       或运行 singbox-restore.sh 选备份。
#
# 用法: wget -qO- .../singbox-supervise.sh | sh   （需 root）
# ============================================================

set -e

SVC="/etc/init.d/sing-box"
PORT_MARK=":31501"
LOG="/etc/sing-box/logs/sing-box.log"

echo "==> 检查环境"
[ "$(id -u)" = "0" ] || { echo "[X] 需要 root 运行"; exit 1; }
[ -s "$SVC" ] || { echo "[X] 找不到 $SVC，你确定装了 sing-box?"; exit 1; }
command -v rc-service >/dev/null 2>&1 || { echo "[X] 不是 openrc 系统，此脚本不适用"; exit 1; }
command -v supervise-daemon >/dev/null 2>&1 || { echo "[X] 找不到 supervise-daemon，openrc 版本太旧?"; exit 1; }
command -v ss >/dev/null 2>&1 || { echo "[X] 找不到 ss（iproute2），无法验收端口"; exit 1; }
echo "[OK] Alpine/openrc + supervise-daemon 就绪"

echo ""
echo "==> 备份"
BAK="${SVC}.bak.b.$(date +%Y%m%d%H%M%S)"
cp "$SVC" "$BAK"
echo "[OK] 备份到 $BAK"

echo ""
echo "==> 改写服务文件（归一到干净 supervise 态）"
TMP="${SVC}.tmp.$$"
awk '
# 删除自定义 reload() 与 stop() 整个函数块（到行首的 } 为止）
/^reload\(\)[[:space:]]*\{/ { skip=1; next }
/^stop\(\)[[:space:]]*\{/   { skip=1; next }
skip==1 && /^\}/           { skip=0; next }
skip==1                    { next }

# 与 supervisor 冲突/重复的行一律先删，保证幂等
/^command_background=/ { next }
/^supervisor=/         { next }
/^respawn_delay=/      { next }
/^respawn_max=/        { next }

{
    print
    if ($0 ~ /^command_args=/) {
        print "supervisor=\"supervise-daemon\""
        print "respawn_delay=5"
        print "respawn_max=0"
    }
}
' "$SVC" > "$TMP"
mv "$TMP" "$SVC"
chmod +x "$SVC"

# 断言：改动必须真的落到目标态，否则立刻还原备份并退出
if ! grep -q '^supervisor="supervise-daemon"' "$SVC" \
   || grep -q '^command_background=' "$SVC" \
   || grep -q '^stop()' "$SVC" \
   || grep -q '^reload()' "$SVC"; then
    echo "[X] 改写结果不符合预期，自动还原"
    cp "$BAK" "$SVC"
    exit 1
fi
sh -n "$SVC" || { echo "[X] 服务文件语法错误，自动还原"; cp "$BAK" "$SVC"; exit 1; }
echo "[OK] 目标状态："
grep -E '^(command_args|supervisor|respawn|command_background)' "$SVC" || true

echo ""
echo "==> 清理旧进程与僵死状态"
# 顺序很重要：先停服务（连 supervise-daemon 一起停），否则 supervisor 会在
# 我们杀子进程后立刻 respawn，形成「杀→复活→杀」死循环。
rc-service sing-box stop 2>/dev/null || true
rc-service sing-box zap 2>/dev/null || true

# 只杀 /etc/sing-box/sing-box 本体，不碰 sing-box-socks5（那是另一个二进制）
# 用 /proc 精确匹配 exe + cmdline，避免 pkill -f 误伤执行脚本的 shell
for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
    [ "$(readlink /proc/$p/exe 2>/dev/null)" = "/etc/sing-box/sing-box" ] || continue
    if tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | grep -q ' run '; then
        echo "  killing stale pid $p"
        kill "$p" 2>/dev/null || true
    fi
done
# 等它真正退出，否则新实例抢不到 cache.db 锁，会 FATAL initialize cache-file: timeout
i=0
still=no
while [ "$i" -lt 15 ]; do
    still=no
    for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
        [ "$(readlink /proc/$p/exe 2>/dev/null)" = "/etc/sing-box/sing-box" ] || continue
        tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | grep -q ' run ' && still=yes
    done
    [ "$still" = "no" ] && break
    i=$((i + 1)); sleep 1
done
if [ "$still" = "no" ]; then
    echo "[OK] 旧进程已退出"
else
    echo "[!] 旧进程仍在，尝试 SIGKILL"
    for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
        [ "$(readlink /proc/$p/exe 2>/dev/null)" = "/etc/sing-box/sing-box" ] || continue
        tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | grep -q ' run ' && kill -9 "$p" 2>/dev/null || true
    done
    sleep 2
fi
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
echo "--- 进程 ---"
ps aux | grep '[s]ing-box run' || echo "(无进程)"
echo "--- 端口 ---"
ss -tlnp 2>/dev/null | grep sing-box | head -6 || true
if [ "$OK" = "yes" ]; then
    echo "[OK] $PORT_MARK 已监听，sing-box 运行中；被杀后 5 秒内会自动拉起"
else
    echo "[!] 端口未监听，检查 $LOG"
fi
echo ""
echo "==> 完成。回滚: cp $BAK $SVC && rc-service sing-box restart"
echo "    或运行 singbox-restore.sh 交互选择备份。"
