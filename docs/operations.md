# bbr 操作手册

[返回首页](../README.md) · [菜单索引](#菜单索引) · [调优参数](#调优参数) · [Hy2](#管理-hy2) · [换核前检查](#换核前检查) · [回退](#回退与卸载) · [排查问题](#排查问题)

## 菜单索引

交互模式用 `sudo bbr`。如果只下载了脚本，还没有注册快捷命令，可以把下表中的 `sudo bbr` 换成 `sudo bash ./bbr.sh`。每次只选一个主操作。

| 编号 | 操作 | 命令 |
| :---: | --- | --- |
| 1 | 查看内核、拥塞控制、队列、内存与连接追踪 | `sudo bbr --status` |
| 2 | 安装或更新自建内核 | `sudo bbr --install-kernel` |
| 3 | 启用 BBR + FQ | `sudo bbr --apply-bbr` |
| 4 | 启用 BBR + CAKE | 仅交互菜单 |
| 5 | AI 网关与跨洋综合调优 | `sudo bbr --tune=ai-gateway` |
| 6 | 按带宽和往返延迟调优 | `sudo bbr --tune=smart` |
| 7 | 亚太低延迟预设 | `sudo bbr --tune=apac` |
| 8 | 检查 TCP / UDP 端口占用 | `sudo bbr --check-ports` |
| 9 | 清除持久化调优 | `sudo bbr --clean` |
| 10 | 卸载自建内核 | `sudo bbr --uninstall-kernel` |
| 11 | 移除工具及调优配置 | `sudo bbr --uninstall-all` |
| 12 | 更新快捷命令 | `sudo bbr --update --yes` |
| 13 | 备份状态并禁用 IPv6 | `sudo bbr --disable-ipv6` |
| 14 | 恢复 IPv6 | `sudo bbr --restore-ipv6` |
| 15 | 应用内核模块黑名单 | `sudo bbr --mitigate-cve` |
| 16 | 管理 3x-ui Hysteria2 端口跳跃 | `sudo bbr hy2` |

菜单内输入 `0` 退出当前层级。用 `bbr --help` 查看参数，用 `bbr --version` 查看脚本版本。内核版本看 `uname -r`。

安装、卸载、调优、IPv6 修改和自更新共用 `/run/bbr-v3-pro.lock`。默认等候 10 秒，超时后先检查正在运行的操作。APT 索引锁与包管理锁各有 60 秒等待限制。请保留系统锁文件。`--status` 与 `--check-ports` 可并行查询。

## 调优参数

### 先选一套预设

**菜单 5** 读取 `/proc/meminfo` 中的 `MemTotal`。例如，768 MiB 对应 786432 KiB，落在第二档。套接字读写缓冲区各有上限，实际内存用量还取决于连接数和应用行为。

| MemTotal（KiB） | 缓冲区上限 | SYN 队列目标 | 连接追踪条目目标 |
| --- | ---: | ---: | ---: |
| 小于 600000 | 8 MiB | 2048 | 32768 |
| 600000 至 1500000 | 16 MiB | 4096 | 65536 |
| 1500001 至 4000000 | 32 MiB | 8192 | 131072 |
| 大于 4000000 | 32 MiB | 8192 | 262144 |

**菜单 6** 需要输入目标链路的可用带宽和往返延迟（RTT）。例如，下列命令按 500 Mbps 和 180 ms 设置上限。请换成自己线路的实测值。

```bash
sudo bbr --tune=smart --bw=500 --rtt=180
```

脚本取 3 倍带宽时延积（BDP）。此例为 `500 × 125000 × 0.18 × 3`，约 32.2 MiB。先按 4 MiB 下限和 128 MiB 默认上限调整，再应用物理内存限制。`BBR_MAX_SOCKET_MB` 可修改默认上限。非交互执行且未指定参数时，脚本采用 100 Mbps 和 180 ms。带宽和 RTT 按十进制解析，正整数上限分别为 1,000,000 Mbps 和 60,000 ms。超过上限会告警并截断。

**菜单 7** 面向低延迟链路，目标缓冲区上限为 8 MiB。选择时看实际 RTT，机房所在地只能作为参考。

### 三套预设的共同设置

- 都会启用 BBR + FQ。菜单 3 和 4 只切换拥塞控制与队列，保留已经写入的调优参数。想用 CAKE 时，先选预设再选 4。
- 读写缓冲区上限各自不超过 `MemTotal` 的 15%。当内存至少为 256 MiB 时，脚本按 10%、25%、40% 计算 `tcp_mem` 的三个水位，按内核页大小换算。它们只作用于 TCP，仍需关注进程和 UDP 内存占用。
- 网卡接收队列 `netdev_max_backlog` 在内存小于 1 GiB 时设为 4096，否则设为 10000。已有的 `somaxconn`、`tcp_max_syn_backlog` 和 `nf_conntrack_max` 达到或超过目标时会保留。
- 检测到 `nf_conntrack_max` 可读时才调连接追踪。脚本还会对可用的 UDP 普通流和双向流超时分别设置 30 秒和 60 秒。这些系统参数也会影响同机其他 NAT 业务。

### 重复调优与队列

重复执行会保留已托管的三个队列与连接表上限。运行值临时升高时，脚本保留原持久化值。外部文件有更高设置时，脚本保留外部配置。遇到重复键、错配段标记或写入失败，请先检查 `/etc/sysctl.d/99-z-bbr-v3-pro.conf` 及输出中的文件名。多文件回滚遇到其他程序的修改会保留现场并提示备份目录。

`default_qdisc` 是新建队列的默认值。现有网卡上的限速 CAKE、分层队列、过滤器、`mq` 和 `noqueue` 可能保持原样。请逐个检查实际出口。部分出口切换失败时，脚本会报告网卡及默认值各自的结果。

### 验证设置

```bash
sudo bbr --status
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
sysctl net.core.rmem_max net.core.wmem_max
tc qdisc show
```

`net.core.default_qdisc` 是新队列的默认值。先用 `ip route show default` 找到出口网卡，再在 `tc qdisc show` 中查看该网卡实际队列。多网卡机器请逐个核对。

脚本把队列和调优参数分段写入 `/etc/sysctl.d/99-z-bbr-v3-pro.conf`。处理同名参数时，可能在其他 sysctl 文件中注释旧行并标记 `[bbr-v3-pro override]`。菜单 9 会尝试恢复这些条目。

## 管理 Hy2

前提是已配置 3x-ui / Xray 的 Hysteria2 入站。需要 Python 3 标准库，检查监听建议安装 `iproute2`。持久化转发还需要 root、运行中的 systemd 和相应协议族的 iptables NAT 支持。

**先预览。** `hy2` 或 `--hy2` 必须紧跟在 `bbr` 后面。下面用主端口 8443 和跳跃端口段 47000–50000 举例，执行前换成实际值。

```bash
sudo bbr hy2 --check --json
sudo bbr hy2 --apply --main-port 8443 --hop-ports 47000-50000 --dry-run
```

**再应用。** 核对目标端口、转发方向、IPv6 监听与云安全组的 UDP 放行范围。确认无误后，去掉预览命令末尾的 `--dry-run` 才会写入。多个入站时可用 `--main-port` 选一个。`--apply --all` 会按已配置的跳跃段重建整套规则，请先用 `sudo bbr hy2 --apply --all --dry-run` 核对。

**最后验证。** 在 VPS 上运行 `sudo bbr hy2 --monitor --main-port 8443`，让客户端重新连接并产生流量，核对收发两个方向。按 Ctrl+C 停止监测。若只有 IPv4 监听，先检查 3x-ui 入站设置，避免把 IPv6 流量转到未监听的端口。

- 初次配置跳跃时可先用菜单 **16 → 2** 应用转发，再回主菜单选 **5** 或 **6**。若之前调优时提示跳过连接追踪，现在可以重新应用所选预设。
- 管理入口锁定 [3x-ui-hy2-hop 的指定版本](https://github.com/DongHua3/3x-ui-hy2-hop/blob/a5fb38dcb90c361ea7b34bf1e0326a371c9c05a2/hy2_hop_tool.sh)。它依次校验独立安装的 `/usr/local/sbin/hy2` 和缓存 `/var/lib/bbr-v3-pro/hy2_hop_tool.sh`。两者均不匹配时才下载，仅执行 SHA-256 匹配的副本。以 root 打开 Hy2 子菜单会缓存新下载的脚本，带参数执行时不写缓存。
- 独立 `hy2` 和 `bbr hy2` 共用 `/etc/hy2-port-hop.conf`、`HY2_PORT_HOP` 链和 `hy2-port-hop.service`。清除转发前用 `sudo bbr hy2 --uninstall --dry-run` 查看范围。执行 `sudo bbr hy2 --uninstall` 会同时影响两个入口管理的转发。

## 换核前检查

适用于使用通用 Linux 引导流程的 x86_64 / ARM64 VPS，例如 KVM、Hyper-V / Azure、Xen 和 VMware。OpenVZ、LXC 等容器共享宿主机内核，可用的调优权限也由宿主机决定。

| 检查项 | 操作前要确认的内容 |
| --- | --- |
| 恢复入口 | 保留可启动的发行版内核，确认云控制台或救援模式可用。建议先做快照 |
| 系统与空间 | Debian 12+ 或 Ubuntu 22.04+。默认检查 `/boot` 至少 150 MiB、`/tmp` 所在分区至少 300 MiB 可用，还需预留安装空间 |
| 引导 | 脚本面向 GRUB。缺少可备份的 `grub.cfg` 时安装会中止，缺少 `update-grub` 时无法完成安装。使用 U-Boot 或厂商专用内核的设备请保留原引导方案 |
| 签名 | 项目内核未做 Shim/MOK 签名。检测到 Secure Boot 已启用时默认拦截。`--allow-secure-boot` 只跳过检查，不能使未签名内核获得信任 |
| 驱动与网络 | 当前构建裁剪部分桌面显卡、音频、无线、IPsec ESP、RxRPC、AFS 和用户态 AEAD 接口。依赖这些功能时请保留发行版内核。两种架构都将 WireGuard 编译为内核模块 |
| eBPF 工具 | 构建时关闭了 `DEBUG_INFO_BTF`。依赖 `/sys/kernel/btf/vmlinux` 的工具可能无法运行，换核前请核对监控和网络组件的要求 |
| 第三方模块 | 头文件包保留 `.config`。DKMS 仍需支持目标内核和编译器。请先看[外部模块兼容性](./build.md#外部模块兼容性)。可对照 [x86_64](../x86-64.config) 与 [ARM64](../arm64.config) 配置 |

### 版本与安装校验

`sudo bbr --install-kernel --no-reboot` 从当前架构的正式发布包中选择版本。要指定版本，可用 `sudo bbr --install-kernel=7.4.0 --no-reboot`。新内核会在后续重启并加载对应引导项后生效。

1. 安装器从同一正式标签中选出唯一的一对 `linux-image` 与 `linux-headers`。校验包名、版本、内核发行号和架构，只把这两个文件传给 `dpkg`。跳过调试包、`linux-libc-dev` 及无关文件。默认要求 `SHA256SUMS` 和对应条目，摘要不匹配时停止。历史包的 `--allow-unverified` 仅放宽缺失清单或条目的检查。
2. 安装前将运行内核、包版本与状态、GRUB 菜单和默认配置保存到 `/var/lib/bbr-v3-pro/bootloader-backup/`。备份失败会停止安装。安装后检查内核镜像、initramfs 和可用的 GRUB 菜单项。安装前优先读取已核验的 headers 中的 `.config`，其次使用有匹配摘要的单独配置。缺少可信配置时仍检查已登记 DKMS 模块的内核版本限制。Hyper-V / Azure 缺少可信配置或关键驱动时停止安装。若存储或网络驱动为模块，安装后还须确认已打入 initramfs。
3. 安装失败会返回非零。只有本次新增、未锁定且未运行的包才允许自动清除。必须能核验备用内核和 APT 模拟结果。跳过清除时按备份恢复，清除成功后再生成菜单。部分清除失败时保留现场。

脚本和自建内核分别更新。`sudo bbr --update` 更新本地快捷命令，可带 `--yes` 或 `-y`。默认下载所选仓库公开可读的 `main/install.sh`，私有 Release 的令牌仅供 API 使用。首次注册和更新都在目标目录创建临时文件，验证项目标识、版本和 Bash 语法后原子替换。语法检查无法确认发布者身份，请先核对来源。下载要求 curl 使用 HTTPS，脚本连接和总超时分别为 8 秒和 30 秒，内核资产分别为 15 秒和 1200 秒。[私有仓库和来源证明](./build.md#从自己的仓库安装)另有说明。发行版的软件包更新也不会自动把本项目发布的新内核装到主机上。请定期检查 [Releases](https://github.com/DongHua3/bbr-v3-pro/releases)。

## IPv6 与模块设置

1. 先准备 IPv4 SSH 和云控制台，检查 Hy2、DNS 与其他 IPv6 业务。菜单 **13** 会检查当前连接、监听端口、`ssh.socket` 和 SSH 进程。发现 IPv6 SSH 或探测结果不可靠时拒绝禁用。
2. 首次禁用将 `default`、`lo` 和各接口开关保存到 `/var/lib/bbr-v3-pro/ipv6-before-disable`。重复操作保留首次快照。只调整默认值与非回环接口，规则写入 `/etc/sysctl.d/99-bbr-v3-pro-ipv6.conf`。使用 systemd-networkd 的主机额外启用 `bbr-v3-pro-ipv6.service`，在网络就绪后重新应用规则。此时已有 IPv6 连接或无法探测连接会跳过重应用。
3. 菜单 **14** 或 `sudo bbr --restore-ipv6` 先撤销持久化规则和上述服务，再恢复各接口并回读。脚本列出地址和路由。请核对 `ip -6 addr`、`ip -6 route`、`ss -6lntup` 和实际业务连接。DHCPv6、路由通告或静态地址可能需要网络管理器重新配置。
4. 旧版快照只有全局值、接口改名或配置被修改时，先保留快照与现有文件，从控制台对照原始网络配置逐接口核查。恢复原接口名或处理冲突后重试。无法推断原值时请用主机备份恢复，并验证回环及外部连接。

### 模块设置

- 菜单 **15** 会写入 `/etc/modprobe.d/99-bbr-v3-pro-security.conf` 并尝试卸载 `esp4`、`esp6`、`rxrpc` 等模块，视内核配置处理 `algif_aead`。先确认 IPsec 等业务没有依赖这些模块。仅打开菜单不会应用黑名单。仓库另附[独立检测脚本](../cve_2026_31431_detector.py)，支持 `--help`、`--json` 和 `--strict`。默认成功完成检查返回 0。严格模式遇到高风险返回 2，没有高风险但存在不确定结果返回 3，其余正常结果返回 0。参数或执行错误返回 1，诊断写入标准错误。

## 回退与卸载

按需要选择操作。若要全部移除，先处理 Hy2 和内核，最后删除管理命令。

| 范围 | 操作与结果 |
| --- | --- |
| Hy2 转发 | 在[管理 Hy2](#管理-hy2)中先预览再卸载，保留独立安装的 `hy2` 命令 |
| 调优 | `sudo bbr --clean` 撤销托管段、模块声明和脚本归档的冲突行。运行值可能保留到重启。脚本列出当前值，不执行全局 `sysctl --system` |
| 内核 | 先从发行版内核成功启动，再执行 `sudo bbr --uninstall-kernel --no-reboot`。检查待删除的包和备用内核，确认引导项后再重启 |
| 工具 | `sudo bbr --uninstall-all` 先恢复 IPv6 和调优文件，再清理可确认归属的快捷命令、缓存和模块规则。保留自建内核、引导备份、独立 Hy2 服务、转发规则和其他文件。恢复失败时保留重试入口 |

`--yes` 会跳过部分交互确认，内核安装和卸载在该模式下默认不立即重启。首次在远程主机操作时建议保留确认步骤。

**引导恢复失败时请勿重启。** 保留现有 SSH 会话并打开救援控制台。用 `uname -r`、`sudo dpkg --audit` 和 `findmnt -T /boot` 检查当前版本、包状态和挂载。对照备份中的 `running`、`packages`、`default_grub`（或缺失记录）及 `grub.cfg`，确认备用内核的 `vmlinuz-版本` 和 `initrd.img-版本` 都非空且版本一致。修复包或挂载问题后，再核对 `/etc/default/grub`，生成并检查对应菜单项。仅在确认备用项可用后从控制台选择它启动。运行内核、锁定包和额外删除保护在 `--yes` 下仍生效。

## 排查问题

**`uname -r` 仍然是旧版本。** 先确认已完成重启，再从云控制台核对实际选择的引导项。安装包存在只能说明已经安装。若新内核无法启动，选择保留的发行版内核进入系统排查。

**只看到 `bbr`，怎么确认是否为 v3？** 查看 `sudo bbr --status`。脚本先检查 `modinfo tcp_bbr` 和 `/sys/module/tcp_bbr/version`，缺少版本信息时再参考 `-bbrv3` 内核后缀。算法栏还应确认当前实际选用的是 `bbr`。

**提示内核拒绝写入。** 记下具体的 sysctl 键，检查容器权限、内核模块和重复配置。保留现有 SSH 会话，确认实际读回值后再继续。仅看到配置文件存在不能证明所有参数都已生效。

**脚本还是旧版本。** 重复执行下载的 `bbr.sh` 不会替换已有快捷命令。请运行 `sudo bbr --update` 后检查 `bbr --version`。若上游缓存尚未刷新，可稍后重试。`--update --force` 允许覆盖相同甚至更旧版本，请先核对来源。

[返回首页](../README.md) · [内核构建说明](./build.md)
