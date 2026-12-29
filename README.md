<p align="center">
  <img src="./assets/readme/hero.svg" width="100%" alt="bbr-v3-pro · Debian 和 Ubuntu VPS 的内核管理与网络调优工具，支持 TCP BBRv3 和 UDP Hysteria2 端口跳跃">
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="#选择调优方案">调优</a> ·
  <a href="#hy2-端口跳跃">Hy2</a> ·
  <a href="#安装-bbrv3-内核">换核</a> ·
  <a href="./docs/operations.md">操作手册</a>
</p>

**bbr-v3-pro** 把 VPS 内核管理、TCP 调优和 Hysteria2 端口跳跃放在同一个 `bbr` 菜单里。

**可以先用现有内核。** 系统已支持 BBR 时，直接选菜单 **3** 启用 BBR + FQ。只想管理 3x-ui 的 Hysteria2 端口跳跃，直接选 **16**。

[内核发布包](https://github.com/DongHua3/bbr-v3-pro/releases) · [双架构构建记录](https://github.com/DongHua3/bbr-v3-pro/actions/workflows/build.yml) · [脚本检查与测试](https://github.com/DongHua3/bbr-v3-pro/actions/workflows/lint.yml)

## 快速开始

本项目仅面向运行 **Debian 12+ / Ubuntu 22.04+** 的 Linux VPS，支持 **x86_64** 和 **ARM64**。换核要求 VPS 能独立引导内核。已用 root 登录时可省略 `sudo`。

```bash
base=https://raw.githubusercontent.com
src=DongHua3/bbr-v3-pro/main/install.sh
curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time 30 "$base/$src" -o bbr.sh &&
  sudo bash ./bbr.sh
```

首次交互运行会检查并补装缺少的依赖，在 `/usr/local/bin/bbr` 注册快捷命令。进入菜单先按 **1** 查看现状。打开菜单不会自动换内核，也不会创建 Hy2 转发规则。

```bash
sudo bbr           # 再次打开菜单
sudo bbr --status  # 查看当前状态
sudo bbr --update  # 只更新管理脚本
```

## 选择调优方案

| 适用场景 | 选择与效果 |
| --- | --- |
| 只切换 TCP 算法和队列 | **3**　启用 BBR + FQ，保留已有缓冲区设置 |
| 小内存 VPS，或还没测过线路 | **5**　按内存分档设置 TCP 和 UDP 缓冲区上限 |
| 已测出可用带宽和往返延迟 | **6**　根据带宽和 RTT 计算缓冲区上限 |
| 主要使用低延迟短链路 | **7**　采用较小的缓冲区，目标上限 8 MiB |

**5、6、7 选一个即可。** 每个预设都会启用 BBR + FQ，后一次会替换前一次的调优参数。想用 CAKE 时，最后选 **4** 切换队列。

例如，768 MiB 的 VPS 可以从 **5** 开始，通常对应 16 MiB 的套接字缓冲区上限。这个数值是上限，不会预先分配给每条连接。使用 **6** 时请填实测带宽，套餐标注的峰值不一定能在目标线路上达到。

[查看计算示例、内存分档和命令行参数](./docs/operations.md#调优参数)

## Hy2 端口跳跃

已有 3x-ui / Xray Hysteria2 入站时，通过菜单 **16** 或 `sudo bbr hy2` 打开[端口跳跃工具](https://github.com/DongHua3/3x-ui-hy2-hop)。Hy2 使用 UDP/QUIC，BBRv3 管理 TCP 拥塞控制，两者可以独立使用。

首次配置时，可以先检查入站并预览转发计划。下面两条命令都不会写入转发规则。

```bash
sudo bbr hy2 --check
sudo bbr hy2 --apply --dry-run
```

1. 进入 **16 → 1** 检查入站。核对 IPv4 / IPv6 监听、端口冲突和云安全组放行的 UDP 端口范围。
2. 在子菜单选 **2** 配置转发。确认目标端口，写入 NAT 规则并启用开机加载。已有可用规则时跳过这一步。
3. 按 **0** 返回主菜单，按需选 **5** 或 **6**。转发生效后再调优，脚本就能在检测到连接追踪时一并调整容量与超时。
4. 进入 **16 → 3** 验证收发。让客户端连接并产生流量，确认跳跃端口上有双向流量。

已有的独立 `hy2` 命令会保留，两个入口共用转发配置。[多入站、依赖与卸载说明](./docs/operations.md#管理-hy2)

## 安装 BBRv3 内核

**只有需要更换内核时才执行这一节。** 运行 `sudo bbr --status`，先看「系统内核版本」和「TCP 拥塞控制」。单独看到 `bbr` 只能说明算法名称，项目脚本识别出第三代实现并启用后会显示 `bbr (v3)`。

> [!IMPORTANT]
> 换核前请保留可启动的发行版内核，并确认能使用云控制台。OpenVZ / LXC 等共享宿主内核的容器无法自行换核。项目内核未签名，安装器检测到 Secure Boot 已启用时默认停止。使用 IPsec、AFS 或第三方 DKMS 模块的主机，请先核对[驱动与引导限制](./docs/operations.md#换核前检查)。

**依赖 DKMS 的 VPS 请先查看[兼容性实测](./docs/build.md#外部模块兼容性)。** 本地 7.4.0 候选包在 Debian 12 和 Ubuntu 22.04 上可以启动，但系统自带的 GCC 和 glibc 无法完成外部模块构建。网卡或磁盘依赖此类模块时，请保留发行版内核。

菜单 **2** 按架构选择同一版本的内核镜像与头文件包，核对 SHA-256 和 deb 元数据。使用私有仓库前请阅读[认证和来源验证](./docs/build.md#从自己的仓库安装)。也可以用下面的命令安装，将重启留到维护窗口。

```bash
sudo bbr --install-kernel --no-reboot
```

安装检查通过后手动重启，重新连接 VPS 并执行 `sudo bbr --status`。例如，安装 Linux 7.4.0 并启用 BBR + FQ 后，可对照以下字段。

```text
系统内核版本   : 7.4.0-bbrv3
TCP 拥塞控制   : bbr (v3)
队列管理算法   : fq
```

[7.4.0 构建记录](https://github.com/DongHua3/bbr-v3-pro/actions/runs/51801630151) · [x86_64 安装包](https://github.com/DongHua3/bbr-v3-pro/releases/tag/x86_64-7.4.0) · [ARM64 安装包](https://github.com/DongHua3/bbr-v3-pro/releases/tag/arm64-7.4.0)

## 更新与回退

| 想做什么 | 使用哪个入口 |
| --- | --- |
| 更新 `bbr` 或升级自建内核 | **12** 更新脚本，**2** 安装内核。新内核需重启加载 |
| 移除持久化调优 | **9** 或 `sudo bbr --clean`。部分运行参数会保留到重启 |
| 回到发行版内核 | 先从发行版内核成功启动，再用 **10** 卸载自建内核。[引导恢复与卸载](./docs/operations.md#回退与卸载) |
| 只卸载管理工具和调优配置 | **11**。自建内核与 Hy2 转发规则会保留 |

[变更记录](./CHANGELOG.md) · [全部菜单与故障排查](./docs/operations.md) · [自行构建内核](./docs/build.md) · [反馈问题](https://github.com/DongHua3/bbr-v3-pro/issues) · [MIT 许可](./LICENSE)
