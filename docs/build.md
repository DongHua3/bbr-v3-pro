# 构建带有 BBRv3 的内核

[返回首页](../README.md) · [安装前检查](./operations.md#换核前检查) · [构建工作流](../.github/workflows/build.yml) · [补丁目录](../patches/)

如果只想在 VPS 上使用已发布的包，选择菜单 **2** 即可。下面的步骤适合维护补丁、修改驱动配置或从自己的仓库发布内核。

## 在 GitHub Actions 构建

1. Fork 仓库并启用 Actions。打开 **Actions → 构建带有BBRv3的内核 → Run workflow**。仓库策略需要允许工作流声明的发布与配置回写权限。
2. 在 `kernel_version` 填入版本号，例如 `7.4.0`。留空时工作流从 kernel.org 获取当前稳定版。手动运行默认勾选 `verify_only`。此模式即使同名标签已存在也会生成 `candidate-架构-版本` 验证包，跳过历史清理、外部通知、Release 和配置回写。
3. 检查 `preflight` 解析出的标签、提交 SHA 和补丁系列。工作流在 x86_64 与 ARM64 运行器上分别执行配置检查、`tcp_bbr.o` 预编译、完整编译与打包。
4. 正式发布时取消勾选 `verify_only`。定时任务按正式流程执行。已有标签默认跳过，确需覆盖时才开启 `force_rebuild`。两个架构独立发布。分别核对两个标签下的镜像、头文件、配置文件和 `SHA256SUMS`。已有完整发布包时，后续定时任务可能只完成预检，显示成功并不表示发生过新编译。

预检失败、取消、无需构建或缺少内核 SHA 时，构建不会启动。历史清理独立运行。只有正式构建整体成功，且对应架构同时存在发布成功标记和生成配置时，才会更新该架构基线。

[第 154 次构建](https://github.com/DongHua3/bbr-v3-pro/actions/runs/51801630151) 对应 [x86_64-7.4.0](https://github.com/DongHua3/bbr-v3-pro/releases/tag/x86_64-7.4.0) 和 [arm64-7.4.0](https://github.com/DongHua3/bbr-v3-pro/releases/tag/arm64-7.4.0)。构建成功只验证到打包发布阶段，部署前仍要检查实际主机的引导和驱动。

### 从自己的仓库安装

将示例中的 `OWNER/REPO` 换成实际的 GitHub 仓库名，并先核对目标 Release。

```bash
sudo env BBR_REPO=OWNER/REPO bbr --install-kernel=7.4.0 --no-reboot
```

`GITHUB_REPO` 的优先级高于 `BBR_REPO`。指定的仓库没有匹配包时，脚本默认会停止。只想选内核来源时，建议把该变量限定在这一次安装命令中。

## 在本机按原生架构构建

以下命令从仓库根目录执行，使用 Debian / Ubuntu 构建主机。准备干净的 `kernel/linux` 目录和足够的工作空间。获取源码需要联网。示例分步执行，上一段报错时不要继续。

### 1. 安装构建依赖

```bash
sudo apt-get update
sudo apt-get install -y git build-essential libncurses-dev libssl-dev libelf-dev \
  bison bc flex rsync debhelper dpkg-dev fakeroot kmod cpio dwarves \
  libdw-dev lz4 zstd xz-utils curl jq
```

### 2. 锁定源码并应用补丁

```bash
version=7.4.0
commit=$(bash scripts/kernel-source.sh resolve "$version") &&
  bash scripts/kernel-source.sh checkout "$version" kernel/linux "$commit"
```

`7.4.0` 对应上游标签 `v7.4`。以下命令先要求 7.4 补丁精确匹配，再调用仓库脚本。整个过程在子 Shell 中运行，结束后仍位于仓库根目录。

```bash
(
  set -e
  cd kernel/linux
  git apply --check ../../patches/bbrv3-linux-7.4.patch
  bash ../../scripts/apply-bbrv3-port.sh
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
  make -j"$(nproc)" bindeb-pkg LOCALVERSION=-bbrv3 KDEB_COMPRESS=gzip skipdbg=true
)
```

生成的 Debian 包位于 `kernel/`。内存有限时请减小并行任务数。正式发布以[工作流](../.github/workflows/build.yml)为准，其中还会设置 Debian 包版本号、核对头文件包里的 `.config`、生成校验和，并在发布成功后回写对应架构的配置基线。

## 上游换系列时

本项目将 [Google BBR v3](https://github.com/google/bbr/tree/v3) 移植到 Linux 稳定版，按系列维护 `patches/bbrv3-linux-X.Y.patch`。当前目录覆盖 7.0 至 7.4。

- [补丁脚本](../scripts/apply-bbrv3-port.sh)优先精确应用。目标系列缺少补丁时会尝试版本号最高的已有补丁，精确匹配失败后还会尝试模糊匹配。
- 出现模糊匹配警告时，请检查变更上下文和 TCP 回调。若补丁被拒绝，在干净的目标源码上重新移植并生成对应系列的补丁。仅修改文件名无法解决接口差异。
- 重新验证时分别检查两种架构的完整构建。单独编译 `tcp_bbr.o` 无法覆盖 TCP 核心、驱动、头文件打包或实际启动。

[查看内核配置脚本](../scripts/prepare-kernel-config.sh) · [查看头文件打包脚本](../scripts/prepare-kernel-packaging.sh)
