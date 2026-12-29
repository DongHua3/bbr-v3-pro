# 构建带有 BBRv3 的内核

[返回首页](../README.md) · [安装前检查](./operations.md#换核前检查) · [构建工作流](../.github/workflows/build.yml) · [补丁目录](../patches/)

如果只想在 VPS 上使用已发布的包，选择菜单 **2** 即可。下面的步骤适合维护补丁、修改驱动配置或从自己的仓库发布内核。

## 在 GitHub Actions 构建

1. Fork 仓库并启用 Actions。打开 **Actions → 构建带有BBRv3的内核 → Run workflow**。仓库策略需要允许工作流声明的发布与配置回写权限。
2. 在 `kernel_version` 填入版本号，例如 `7.4.0`。留空时工作流从 kernel.org 获取当前稳定版。手动运行默认勾选 `verify_only`。此模式即使同名标签已存在也会生成 `candidate-架构-版本` 验证包，跳过历史清理、外部通知、Release 和配置回写。
3. 检查 `preflight` 解析的内核标签和提交。x86_64 使用 `ubuntu-24.04`，ARM64 使用 `ubuntu-24.04-arm`。两个[运行器](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)分别验证 UAPI、最终配置、`tcp_bbr.o`、完整内核及 Debian 包，再用解包的 headers 编译外部模块和执行 DKMS 构建。
4. 在每份候选包中检查 `build-info.txt` 和 `SHA256SUMS`。前者记录源码与项目提交、镜像、GCC、glibc、binutils、补丁摘要及应用方式。后者覆盖 image、headers、最终配置和构建记录。两份制品必须齐全且对应相同项目提交和补丁。跨系列回退、使用模糊匹配或内核提交不一致时，工作流只保留候选包。
5. 正式发布时取消勾选 `verify_only`。定时任务按正式流程执行。若两个标签已有完整且通过校验的资产，预检结束后不再编译。缺少一个标签会重新构建两个架构，发布时跳过已有的完整标签。已有资产损坏会中止流程，核实原因后才使用 `force_rebuild` 替换。
6. 发布任务为新上传的候选文件生成 [GitHub 构建来源证明](https://github.com/actions/attest)，回读各项资产并与候选文件逐一核对，再记录已发布配置的摘要。两边发布作业成功后，按架构检查标记和目标分支最新基线的数字版本。缺少标记、版本未知或候选更旧时跳过。并发推送失败时重新取分支比较一次，不强制推送。

两个标签分别上传，上传过程可能部分成功。此时检查两个 Release 的实际内容，暂停回写并处理失败的架构。预检、编译或双架构校验失败都会在上传前阻断发布。

[第 154 次构建](https://github.com/DongHua3/bbr-v3-pro/actions/runs/51801630151) 对应 [x86_64-7.4.0](https://github.com/DongHua3/bbr-v3-pro/releases/tag/x86_64-7.4.0) 和 [arm64-7.4.0](https://github.com/DongHua3/bbr-v3-pro/releases/tag/arm64-7.4.0)。构建成功只验证到打包发布阶段，部署前仍要检查实际主机的引导和驱动。

### 从自己的仓库安装

将示例中的 `OWNER/REPO` 换成实际的 GitHub 仓库名，并先核对目标 Release。

```bash
sudo env BBR_REPO=OWNER/REPO bbr --install-kernel=7.4.0 --no-reboot
```

`GITHUB_REPO` 的优先级高于 `BBR_REPO`。建议仅在本次命令中指定来源。私有仓库需要对该仓库有读取权限的 `GITHUB_TOKEN` 或 `GH_TOKEN`。已通过安全方式导出令牌时，可按本机 sudo 策略保留对应的环境变量。

```bash
sudo --preserve-env=GITHUB_TOKEN env BBR_REPO=OWNER/REPO bbr --install-kernel=7.4.0 --no-reboot
```

安装器只向 GitHub API 发送认证头。[资产 API](https://docs.github.com/en/rest/releases/assets) 返回 302 时，后续 HTTPS 请求不带令牌。认证失败、资产缺失或校验失败会停止。只有显式设置 `BBR_ALLOW_UPSTREAM=1` 且成功查询后找不到匹配版本，才会尝试上游仓库。请勿把令牌写入命令行、脚本或日志。

同一 Release 的 SHA-256 清单用于检查完整性，仍需信任仓库及其发布者。对采用新流程生成的文件，可另行执行 `gh attestation verify 文件名 --repo OWNER/REPO` 核对来源。安装脚本不会自动核验这份证明。该证明只覆盖本次构建的候选文件，不能给内核添加 Secure Boot 签名。

## 外部模块兼容性

这组结果来自本地 `7.4.0-242` 候选包。两种架构都使用 Ubuntu 24.04 构建工具链，ARM64 采用交叉编译。每个环境的结果按**启动和双栈网络 / headers 工具 / 外部模块 / DKMS** 排列。

| VPS 用户空间 | GCC / glibc | x86_64 | ARM64 |
| --- | --- | --- | --- |
| Debian 12 | 12.2 / 2.36 | 通过 / 失败 / 失败 / 失败 | 通过 / 失败 / 失败 / 失败 |
| Debian 13 | 14.2 / 2.41 | 全部通过 | 全部通过 |
| Ubuntu 22.04 | 11.4 / 2.35 | 通过 / 失败 / 失败 / 失败 | 通过 / 失败 / 失败 / 失败 |
| Ubuntu 24.04 | 13.3 / 2.39 | 全部通过 | 全部通过 |

在 Debian 12 和 Ubuntu 22.04 上，`modpost` 等工具要求 `GLIBC_2.38`，系统 GCC 也无法识别 `-fstrict-flex-arrays=3`。**如果 VPS 的网卡或磁盘依赖 DKMS 驱动，请在这两种系统上保留发行版内核。** 单独升级 GCC 不能解决 glibc 缺失。依赖树内驱动的主机仍应核实对应云平台的引导和恢复方式。

本次在 QEMU 中直接启动候选内核两次，测试了 VirtIO 系统盘、VirtIO 网卡、IPv4 和 IPv6 的 TCP BBR 及 nftables UDP 转发。未覆盖云厂商的固件、GRUB、专用驱动与 Secure Boot。不同构建批次需重新验证。

系统版本满足安装条件时，仍需分别验证启动、headers 自带工具、外部模块和 DKMS。下面的本地检查在目标架构的隔离测试机中运行。先把一份通过校验的 headers 包放入空目录，替换以下版本或路径以匹配实际文件。

```bash
(
  set -eu
  extracted=$(mktemp -d)
  trap 'rm -rf -- "$extracted"' EXIT
  dpkg-deb -x ./linux-headers-7.4.0-bbrv3_*.deb "$extracted"
  sudo bash scripts/check-headers.sh "$extracted/usr/src/linux-headers-7.4.0-bbrv3"
)
```

检查脚本打印包内工具的 GLIBC 符号需求，再分别用 make 和 DKMS 构建最小模块。测试模块不安装、不加载。依赖专用驱动时还应实测对应驱动的源码、固件和启动流程。

## 在本机按原生架构构建

以下命令从仓库根目录执行，使用 Debian / Ubuntu 构建主机。准备干净的 `kernel/linux` 目录和足够的工作空间。获取源码需要联网。示例分步执行，上一段报错时不要继续。

### 1. 安装构建依赖

```bash
sudo apt-get update
sudo apt-get install -y git build-essential gawk libncurses-dev libssl-dev libelf-dev \
  bison bc flex rsync debhelper dpkg-dev fakeroot kmod cpio dwarves \
  libdw-dev lz4 zstd xz-utils curl jq dkms
```

### 2. 锁定源码并应用补丁

```bash
version=7.4.0
commit=$(bash scripts/kernel-source.sh resolve "$version") &&
  bash scripts/kernel-source.sh checkout "$version" kernel/linux "$commit"
```

`7.4.0` 对应上游标签 `v7.4`。以下命令先要求 7.4 补丁精确匹配，再调用仓库脚本。补丁脚本统一写入 `MODULE_DESCRIPTION`。`check-uapi.sh` 运行 `make headers_install`，编译用户态 C 用例并打印实际包含的 `linux/tcp.h` 路径。整个过程在子 Shell 中运行，结束后仍位于仓库根目录。

```bash
(
  set -e
  cd kernel/linux
  git apply --check ../../patches/bbrv3-linux-7.4.patch
  bash ../../scripts/apply-bbrv3-port.sh
  grep -F 'MODULE_DESCRIPTION("TCP BBR v3' net/ipv4/tcp_bbr.c
  bash ../../scripts/check-uapi.sh
  grep -E '^#define BBR_VERSION[[:space:]]+3' net/ipv4/tcp_bbr.c
  git diff --check
)
```

### 3. 生成配置、编译并打包

```bash
(
  set -e
  case "$(uname -m)" in
    x86_64) arch=x86_64 ;;
    aarch64) arch=arm64 ;;
    *) echo "仅支持 x86_64 和 ARM64" >&2; exit 1 ;;
  esac
  cd kernel/linux
  export ARCH="$arch"
  bash ../../scripts/prepare-kernel-config.sh "$arch"
  make -j"$(nproc)" net/ipv4/tcp_bbr.o
  bash ../../scripts/prepare-kernel-packaging.sh
  make -j"$(nproc)" bindeb-pkg LOCALVERSION=-bbrv3 KDEB_PKGVERSION="$(make -s kernelversion)-1" KDEB_COMPRESS=gzip skipdbg=true
)
```

生成的 Debian 包位于 `kernel/`。内存有限时请减小并行任务数。正式发布以[工作流](../.github/workflows/build.yml)为准，其中还会设置 Debian 包版本号、核对头文件包里的 `.config`、生成校验和，并在发布成功后回写对应架构的配置基线。

## 上游换系列时

本项目将 [Google BBR v3](https://github.com/google/bbr/tree/v3) 移植到 Linux 稳定版，按系列维护 `patches/bbrv3-linux-X.Y.patch`。当前目录覆盖 7.0 至 7.4。本轮通过精确应用和 UAPI 检查的版本为 7.0.14、7.1、7.2、7.3、7.4。7.0 初版的 `tcp_bbr.c` 与补丁存在冲突，不能据同系列测试推断它可以构建。

- [补丁脚本](../scripts/apply-bbrv3-port.sh)优先精确应用。目标系列缺少补丁时会尝试版本号最高的已有补丁，精确匹配失败后还会尝试模糊匹配。
- 出现模糊匹配警告时，请检查变更上下文和 TCP 回调。若补丁被拒绝，在干净的目标源码上重新移植并生成对应系列的补丁。仅修改文件名无法解决接口差异。
- 重新验证时分别检查两种架构的完整构建。单独编译 `tcp_bbr.o` 无法覆盖 TCP 核心、驱动、头文件打包或实际启动。

[查看内核配置脚本](../scripts/prepare-kernel-config.sh) · [查看头文件打包脚本](../scripts/prepare-kernel-packaging.sh)
