# argo-autoupdate-fix

修复 fscarmen sing-box 一键脚本在 **Alpine/openrc** 环境下的两类「服务停了就再也起不来」问题：

1. **Argo 隧道自动关闭**：cloudflared 自动更新退出后，openrc 不拉起（`argo` 服务）。
2. **sing-box 主服务崩溃后卡死**：进程被 OOM 杀掉或异常退出后，openrc 不 respawn，`start` 报 "already been started"、`status` 报 "crashed"（`sing-box` 服务）。

两类问题根因不同、改的服务文件也不同，脚本分开提供，别混用。

---

# 一、Argo 隧道自动关闭

## 问题现象

用 `bash <(wget -qO- https://raw.githubusercontent.com/fscarmen/sing-box/main/sing-box.sh)` 部署 reality + hysteria2 + vless Argo 节点，其中固定隧道一开始正常，运行一段时间后 Argo 自动关闭，手动开启失败。

## 根本原因

三个因素叠加：

1. **cloudflared 自动更新**：独立二进制作为服务运行时，内置 autoupdate 默认开启，每隔几小时检查新版本，一旦有更新就下载替换自身并以退出码 11 主动退出，依赖 init 系统重新拉起。
2. **openrc 不自动拉起**：Alpine 的 openrc 服务（`/etc/init.d/argo`）用 `command_background="yes"` 启动，没有 supervisor，cloudflared 退出后不会自动重启，隧道就此停摆。
3. **fscarmen 脚本的疏漏**：脚本给固定隧道（config / token 模式）生成的服务命令**没有带 `--no-autoupdate`**（只有临时隧道 `--url` 模式带），所以固定隧道用户必然中招。

日志特征（`/etc/sing-box/logs/argo.log`）：

    cloudflared has been updated version=2026.11.0
    Initiating shutdown error="cloudflared has been updated to version 2026.11.0"
    Tunnel server stopped

> 注：内存紧张不是本次停机的主因。排查时 `oom_kill` 为 0，没有进程被 OOM 杀掉。

## 两套方案

| | argo-patch.sh（A） | argo-supervise.sh（B） |
|---|---|---|
| 自动更新 | 禁用 | 保留 |
| 靠什么续命 | 不退出，一劳永逸 | 退出后 supervisor 5 秒内拉起 |
| 附带好处 | 版本冻结 | 进程崩溃也能自动复活 |
| 改动 | 加 `--no-autoupdate` | 换成 `supervisor="supervise-daemon"` + `respawn_delay=5` + `respawn_max=0` |

Cloudflare 官方 openrc 服务模板用的是方案 B：`supervisor="supervise-daemon"`，让 cloudflared 更新退出后自动重启加载新版。方案 A 更省事，代价是版本永久冻结。按需选择。

## 用法

三个脚本都需 root 权限。Alpine 默认没有 bash，用管道 `| sh`：

    # 方案 A：禁用自动更新
    wget -qO- https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/argo-patch.sh | sh

    # 方案 B：保留自动更新 + supervisor 保活
    wget -qO- https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/argo-supervise.sh | sh

    # 回滚：列出备份，交互选编号
    wget -qO- https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/argo-restore.sh | sh
    # 或直接还原第 2 个备份（管道模式传参要加 sh -s）
    wget -qO- https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/argo-restore.sh | sh -s 2

curl 版（同样零残留）：

    curl -fsSL https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/argo-patch.sh | sh

装了 bash 的机器也可用进程替换写法：

    bash <(wget -qO- https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/argo-patch.sh)

> `wget -qO-` 的 `-O-` 表示输出到 stdout 不落盘，管道直接喂给 sh，运行完无文件残留。只有 `wget -O 文件名` 才会落地。
>
> 管道模式下脚本从 stdin 执行，**带编号参数要写成 `| sh -s 2`**（`-s` 让 sh 从 stdin 读脚本，后面的数字才是 `$1`）；直接 `| sh 2` 是错的。交互选编号的写法不受影响，脚本通过 `/dev/tty` 读键盘。

## 脚本行为

所有脚本都遵循：检查环境（root / openrc / 服务文件），不符合直接退出不乱改；修改前按时间戳备份；幂等设计，重复运行结果一致；清理残留进程与 openrc 僵死状态（zap + 删 pidfile）。

**验收机制**：启动后轮询日志最多 20 秒，确认本次启动真的出现 `Registered tunnel connection` 才报成功——不只是"进程在、状态 started"。这样 token 失效、网络不通导致进程活着但隧道断掉的情况也能被发现。判断只看启动后新增的日志行（记录启动前行数），不受 UTC 时区影响，也不会被旧记录误判。

**argo-restore.sh** 额外会扫描所有 `argo.bak*` 备份并标注状态（A 态 / B 态 / 混合态 / 原始态），还原前自动另存当前状态为 `argo.bak.pre-restore.XXXX`，选错也能反悔。

## 互转与回滚

两个脚本改的是同一个文件 `/etc/init.d/argo`，且都已归一到干净目标态、双向幂等——**A 和 B 可以直接互相切换，不必绕 restore**：

- A → B：跑 `argo-supervise.sh`（清掉 `--no-autoupdate`，写入 supervisor 三件套）
- B → A：跑 `argo-patch.sh`（清掉 supervisor 行，加回 `--no-autoupdate`，恢复 `command_background="yes"`）
- 想回到某个历史状态：跑 `argo-restore.sh` 选对应备份

备份后缀区分：`argo.bak.XXXX` 是 A 脚本留的，`argo.bak.b.XXXX` 是 B 脚本留的，`argo.bak.pre-restore.XXXX` 是回滚前自动存的当前状态。顶层脚本每次跑都会各自备份，随便折腾都能退回来。

---

# 二、sing-box 主服务崩溃后卡死

## 问题现象

同样是 fscarmen 脚本部署，Argo 隧道正常，但**代理节点全挂**：

    rc-service sing-box status
     * status: crashed

    rc-service sing-box start
     * WARNING: sing-box has already been started

`start` 说已经启动、`status` 说已崩溃，永远起不来。手动 `/etc/sing-box/sing-box run -C /etc/sing-box/conf` 却能正常跑。

## 根本原因

1. **进程被 OOM 杀掉**：低配 NAT VPS 的 cgroup 内存上限常见 128MB，sing-box + cloudflared + nginx + socks5 挤在一起，`/sys/fs/cgroup/memory.events` 里能看到 `oom_kill 1`。
2. **openrc 不 respawn**：`/etc/init.d/sing-box` 用 `command_background="yes"`，进程死了不会自动重启。
3. **started 标记残留**：进程没了但 openrc 的 started 标记还在，于是 `start` 被拒、`status` 显示 crashed，形成死锁。

> 与 Argo 那类问题的区别：这里的进程不是自己 exit 11，而是被内核杀掉；改的服务文件是 `/etc/init.d/sing-box`，不是 `argo`。

## 方案：supervise-daemon 保活

把 `command_background="yes"` 换成 `supervisor="supervise-daemon"` + `respawn_delay=5` + `respawn_max=0`，进程被杀后 5 秒内自动拉起。

**关键差异**：`sing-box` 的 init 脚本自带 `stop()` 和 `reload()` 两个自定义函数，它们用 `start-stop-daemon` 手动操作 pidfile，会绕过 supervisor 导致状态错乱。脚本会把这两个函数整块删掉，交给 openrc 默认流程接管；同时保留 `start_pre`（启动 nginx）和 `stop_post`（停止 nginx）。

| | singbox-supervise.sh |
|---|---|
| 改动文件 | `/etc/init.d/sing-box` |
| 改动 | 删 `command_background`、删自定义 `stop()`/`reload()`、加 supervisor 三件套 |
| 效果 | 进程被 OOM/崩溃后 5 秒内自动拉起 |
| 验收 | 轮询 `:31501` 端口是否监听 |

## 用法

    # 打补丁（需 root）
    wget -qO- https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/singbox-supervise.sh | sh

    # 回滚：列出备份，交互选编号
    wget -qO- https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/singbox-restore.sh | sh

    # 或直接还原第 2 个备份
    wget -qO- https://raw.githubusercontent.com/qianhu111/argo-autoupdate-fix/main/singbox-restore.sh | sh -s 2

## 脚本行为

- 改动前按时间戳备份到 `/etc/init.d/sing-box.bak.b.XXXX`
- 改写后**断言**目标态真的落地（supervisor 行存在、`command_background` 已消失、`stop()`/`reload()` 已删除），任一不满足就自动还原并退出
- `sh -n` 语法校验，失败自动还原
- **先停服务再清进程**：顺序是 `rc-service stop` → `zap` → 杀残留 → 等它真的退出 → `start`。原因有两个，都是实测踩出来的：
  - 若 supervisor 已在运行，直接杀子进程会被 5 秒内 respawn，形成「杀→复活→杀」死循环
  - 旧进程不退干净时，新实例抢不到 `cache.db` 锁，会 `FATAL start service: initialize cache-file: timeout` 反复失败
- 杀进程用 `/proc/<pid>/exe` 精确匹配 `/etc/sing-box/sing-box`，不碰同目录的 `sing-box-socks5`，也不会误伤执行脚本的 shell
- 验收看端口 `:31501` 是否监听（sing-box 主服务没有 tunnel 注册日志，不能用 argo 那套判据）

**singbox-restore.sh** 会扫描 `sing-box.bak*` 并标注状态（supervise 态 / 原始态），还原前把当前状态另存 `.bak.pre-restore.XXXX`。

## 这个补丁不解决什么

它只解决「被杀后能自动起来」，**不解决内存为什么不够**。128MB 挤四个进程，流量大时仍可能反复被杀。想进一步降低复发，可以：

- 给 sing-box 设 `GOMEMLIMIT`（Go 运行时软上限），减少峰值
- 评估 `nginx` 是否必需（sing-box 的 vless-ws 反代用到就留）
- 升级 VPS 内存规格

---

# 注意事项（两类通用）

- 重启期间服务会短暂断连几秒，属正常现象。
- **不要重新运行 `bash sing-box.sh` 或 `sb -d` 等改参数操作**：这些会重写 `/etc/init.d/argo` 和 `/etc/init.d/sing-box`，把补丁冲掉。若重写过，重新执行对应脚本即可补回。
- 验证 Argo 修复：过几小时看 `argo.log`，方案 A 不再出现 `has been updated`；方案 B 出现后几秒内会重新 `Registered tunnel connection`。
- 验证 sing-box 修复：`rc-service sing-box status` 为 started，且 `ps aux | grep '[s]ing-box run'` 有进程；可手动 `kill -9 <pid>` 该进程，约 5~6 秒后应自动重生（这就是 respawn 生效的证据，本项目已实测：kill 后第 6 秒新 pid 拉起、端口恢复）。
- 用 `curl -O` / `wget -O` 下载到本地的脚本文件是真实落盘的，用完可自行删除。

# 文件清单

| 文件 | 作用 |
|---|---|
| `argo-patch.sh` | Argo 方案 A：禁用 cloudflared 自动更新 |
| `argo-supervise.sh` | Argo 方案 B：supervisor 保活 + 保留自动更新 |
| `argo-restore.sh` | Argo 服务文件备份还原 |
| `singbox-supervise.sh` | sing-box 主服务 supervisor 保活 |
| `singbox-restore.sh` | sing-box 服务文件备份还原 |

# 适用环境

Alpine Linux + openrc + fscarmen sing-box 一键脚本部署。所有 supervise 方案另需 `supervise-daemon`（openrc 0.21+ 自带，Alpine 3.x 均满足）。
