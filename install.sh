#!/usr/bin/env bash
# ==============================================================================
#  项目名称: bbr-v3-pro
#  定位: 生产级 Linux 双栈网络调优、拥塞控制与 BBRv3 管理系统
#  快捷唤醒: bbr
#  特点: 纯净无广告、无 Emoji、TCP+UDP 双栈优化、小内存防 OOM 钳位、原子化安全防砖
# ==============================================================================

set -u

# 脚本版本。改动本脚本时请一并递增，便于判断本地副本（如 /usr/local/bin/bbr
# 的缓存）是否已过期。用 `--version` 或 `--status` 查看。
#
# 版本规则（语义化版本）：
#   主版本 不兼容变更（配置文件路径、CLI 参数语义、菜单编号调整）
#   次版本 新增功能（新调优预设、新 CLI 参数、新检查项）
#   修订号 缺陷修复、文案与显示修正
BBR_SCRIPT_VERSION="2.4.1"

# 源码加载守卫：仅在被 source 且显式设置 BBR_SOURCE_ONLY=1 时跳过顶层环境检查与入口执行
# 直接运行脚本时设置 BBR_SOURCE_ONLY=1 无法绕过 root/发行版/架构检查。
BBR_SOURCED=0
if [[ "${BASH_SOURCE[0]}" != "$0" && "${BBR_SOURCE_ONLY:-0}" == "1" ]]; then
    BBR_SOURCED=1
fi

# 核心路径与仓库常量（提前定义，供 self_update、早期参数解析与测试环境注入复用）
QUICK_COMMAND_PATH="${QUICK_COMMAND_PATH:-/usr/local/bin/bbr}"
UPSTREAM_REPO="DongHua3/bbr-v3-pro"
GITHUB_REPO="${GITHUB_REPO:-${BBR_REPO:-$UPSTREAM_REPO}}"
GITHUB_API_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
ASSUME_YES="${BBR_ASSUME_YES:-0}"
NO_REBOOT="${BBR_NO_REBOOT:-0}"
ALLOW_UNVERIFIED="${BBR_ALLOW_UNVERIFIED:-0}"
ALLOW_SECURE_BOOT="${BBR_ALLOW_SECURE_BOOT:-0}"
CLI_BW="${BBR_BW:-}"
CLI_RTT="${BBR_RTT:-}"
BBR_MAX_SOCKET_MB="${BBR_MAX_SOCKET_MB:-128}"
BBR_MIN_BOOT_MB="${BBR_MIN_BOOT_MB:-150}"
BBR_MIN_WORKDIR_MB="${BBR_MIN_WORKDIR_MB:-300}"
SELF_UPDATED=0

# 与独立 hy2 共用配置和服务。升级时同时更新提交和脚本摘要。
HY2_REV="a5fb38dcb90c361ea7b34bf1e0326a371c9c05a2"
HY2_SHA256="0d0fb059800d9bb5c386ad8e5c8ab67f83e96fac4a253d6ef90fb7f516792aac"
HY2_STANDALONE="/usr/local/sbin/hy2"
HY2_CACHE_DIR="${HY2_CACHE_DIR:-/var/lib/bbr-v3-pro}"

# 校验 owner/repo 格式，防止环境变量注入非法 URL
is_valid_github_repo() {
    [[ "${1:-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]
}

# ==============================================================================
#  自更新：把快捷命令更新到最新版
#  返回 0=成功/已最新，1=失败或被拒绝
#
#  注意：本函数定义在脚本顶部，因为 --update 参数分支在 root 与发行版检查
#  之前就要用到它（更新自身不应依赖被更新的环境）。
# ==============================================================================
self_update() {
    local force="${1:-0}"
    local target="$QUICK_COMMAND_PATH"
    local repo="${GITHUB_REPO:-$UPSTREAM_REPO}"
    local url tmp new target_dir stage_tmp
    SELF_UPDATED=0

    if ! is_valid_github_repo "$repo"; then
        echo "[ERROR] 非法的仓库地址格式: $repo（期望 owner/repo）" >&2
        return 1
    fi
    url="https://raw.githubusercontent.com/${repo}/main/install.sh"
    echo "当前版本: v$BBR_SCRIPT_VERSION"
    echo "正在获取最新版..."

    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        echo "[ERROR] 需要 curl 或 wget 才能更新。" >&2
        return 1
    fi

    tmp="$(mktemp)"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -H 'Cache-Control: no-cache' -o "$tmp" "$url" \
            || { echo "[ERROR] 下载失败，请检查网络。" >&2; rm -f "$tmp"; return 1; }
    else
        wget -q -O "$tmp" "$url" \
            || { echo "[ERROR] 下载失败，请检查网络。" >&2; rm -f "$tmp"; return 1; }
    fi

    # 校验下载到的确实是本项目脚本，避免把坏文件写进 PATH
    if ! grep -q 'QUICK_COMMAND_PATH=' "$tmp" 2>/dev/null; then
        echo "[ERROR] 下载内容校验失败（不是本项目脚本），已放弃更新。" >&2
        rm -f "$tmp"; return 1
    fi

    new="$(grep -m1 '^BBR_SCRIPT_VERSION=' "$tmp" | cut -d'"' -f2)"
    if [[ -z "$new" ]]; then
        echo "[ERROR] 无法识别新版本号，已放弃更新。" >&2
        rm -f "$tmp"; return 1
    fi

    # 版本比较：raw.githubusercontent.com 的边缘缓存不尊重 Cache-Control，
    # 刚推送后可能仍返回旧版本。不区分"相同"与"更旧"会让用户误判。
    if [[ "$new" == "$BBR_SCRIPT_VERSION" ]]; then
        if (( force )); then
            echo "远端与本地同为 v$new，已指定强制覆盖，继续写入。"
        else
            echo "已是最新版本 v$new，无需更新。"
            echo "（若确认远端已发布更新版，可能是 raw CDN 缓存未刷新，"
            echo "  可等待几分钟后重试；或执行：$0 --update --force）"
            rm -f "$tmp"
            return 0
        fi
    fi

    if (( force == 0 )) && [[ "$new" != "$BBR_SCRIPT_VERSION" ]] \
        && ! printf '%s\n%s\n' "$BBR_SCRIPT_VERSION" "$new" | sort -V -C; then
        echo "[WARN] 远端版本 v$new 低于本地 v$BBR_SCRIPT_VERSION，" >&2
        echo "       通常是 raw CDN 缓存尚未刷新，本次不做覆盖以免降级。" >&2
        echo "       如确认要强制覆盖：$0 --update --force" >&2
        rm -f "$tmp"
        return 1
    fi

    # 在目标目录创建临时文件并原子 mv 替换（新 inode），
    # 避免菜单内执行自更新时原地覆盖正在运行的脚本 inode 导致 bash 偏移错位。
    target_dir="$(dirname "$target")"
    if [[ $EUID -ne 0 ]]; then
        if ! command -v sudo >/dev/null 2>&1; then
            echo "[ERROR] 需要 root 权限写入 $target（且系统无 sudo）。" >&2
            rm -f "$tmp"; return 1
        fi
        stage_tmp="$(sudo mktemp "${target_dir}/.bbr.update.XXXXXX" 2>/dev/null || true)"
        if [[ -z "$stage_tmp" ]] || ! sudo cp "$tmp" "$stage_tmp" || ! sudo chmod 755 "$stage_tmp" || ! sudo mv -f "$stage_tmp" "$target"; then
            [[ -n "$stage_tmp" ]] && sudo rm -f "$stage_tmp" 2>/dev/null || true
            echo "[ERROR] 写入 $target 失败。" >&2
            rm -f "$tmp"; return 1
        fi
    else
        stage_tmp="$(mktemp "${target_dir}/.bbr.update.XXXXXX" 2>/dev/null || true)"
        if [[ -z "$stage_tmp" ]] || ! cp "$tmp" "$stage_tmp" || ! chmod 755 "$stage_tmp" || ! mv -f "$stage_tmp" "$target"; then
            [[ -n "$stage_tmp" ]] && rm -f "$stage_tmp" 2>/dev/null || true
            echo "[ERROR] 写入 $target 失败。" >&2
            rm -f "$tmp"; return 1
        fi
    fi
    rm -f "$tmp"
    SELF_UPDATED=1

    echo "[OK] 已更新: v$BBR_SCRIPT_VERSION -> v$new  ($target)"
    return 0
}

# 色彩定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;36m'
PLAIN='\033[0m'
BOLD='\033[1m'

# 日志格式化打印函数
log_info()    { echo -e "${BLUE}[INFO]${PLAIN} $*"; }
log_success() { echo -e "${GREEN}[OK]${PLAIN} $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${PLAIN} $*"; }
log_error()   { echo -e "${RED}[ERROR]${PLAIN} $*"; }

hy2_verified() {
    local digest
    digest="$(sha256sum < "$1")" || return 1
    [[ "${digest%% *}" == "$HY2_SHA256" ]]
}

fetch_hy2() {
    local file="$1" url
    for url in \
        "https://raw.githubusercontent.com/DongHua3/3x-ui-hy2-hop/$HY2_REV/hy2_hop_tool.sh" \
        "https://api.github.com/repos/DongHua3/3x-ui-hy2-hop/contents/hy2_hop_tool.sh?ref=$HY2_REV"; do
        if command -v curl >/dev/null 2>&1; then
            curl -q -fsSL --proto '=https' --connect-timeout 8 --max-time 30 \
                -H 'Accept: application/vnd.github.raw+json' -o "$file" "$url" || continue
        elif command -v wget >/dev/null 2>&1; then
            wget -q --https-only --timeout=15 --tries=1 \
                --header='Accept: application/vnd.github.raw+json' -O "$file" "$url" || continue
        else
            log_error "获取 Hy2 工具需要 curl 或 wget。" >&2
            return 1
        fi
        hy2_verified "$file" && return 0
    done
    log_error "Hy2 工具下载失败或 SHA-256 不匹配，已停止执行。" >&2
    return 1
}

cache_hy2() {
    local stage
    mkdir -p "$HY2_CACHE_DIR" || return 1
    stage="$(mktemp "$HY2_CACHE_DIR/.hy2.XXXXXX")" || return 1
    if cp -- "$1" "$stage" && mv -fT -- "$stage" "$HY2_CACHE_DIR/hy2_hop_tool.sh"; then
        return 0
    fi
    rm -f -- "$stage"
    return 1
}

# 使用子进程隔离 Hy2 自己的 trap、退出码与交互输入。诊断信息不混入 JSON。
run_hy2() (
    local arg mode="" json=0 tmp candidate
    # 上游 argparse 允许长选项缩写，且 --uninstall 优先于 --check。
    # 不允许缩写或混用主操作，避免体检命令意外改动转发。
    for arg in "$@"; do
        case "$arg" in
            --check|--apply|--uninstall|--monitor)
                if [[ -n "$mode" && "$mode" != "$arg" ]]; then
                    log_error "Hy2 操作冲突：$mode 与 $arg" >&2
                    return 1
                fi
                mode="$arg" ;;
            --json) json=1 ;;
            --help|-h|--all|--dry-run|--force-v6|--main-port|--main-port=*|--hop-ports|--hop-ports=*) ;;
            -*) log_error "未知 Hy2 选项：$arg，请查看 bbr hy2 --help。" >&2; return 1 ;;
        esac
    done
    if (( json )) && [[ -n "$mode" && "$mode" != --check ]]; then
        log_error "Hy2 的 --json 仅用于 --check 体检。" >&2
        return 1
    fi

    command -v python3 >/dev/null 2>&1 || { log_error "Hy2 工具需要 Python 3。" >&2; return 1; }
    command -v sha256sum >/dev/null 2>&1 || { log_error "缺少 sha256sum，无法校验 Hy2。" >&2; return 1; }
    tmp="$(mktemp)" || return 1
    trap 'rm -f -- "$tmp"' EXIT
    # 校验并执行同一份私有副本，不从 PATH 查找同名命令，不覆盖独立安装。
    for candidate in "$HY2_STANDALONE" "$HY2_CACHE_DIR/hy2_hop_tool.sh"; do
        if [[ -f "$candidate" && -r "$candidate" ]] && cp -- "$candidate" "$tmp" && hy2_verified "$tmp"; then
            bash "$tmp" "$@"
            return $?
        fi
    done
    fetch_hy2 "$tmp" || return 1
    # 仅在 root 打开子菜单时缓存。命令行体检和预览不写入持久文件。
    if (( EUID == 0 && $# == 0 )); then
        cache_hy2 "$tmp" || log_warn "无法缓存 Hy2 工具，本次使用已校验的临时副本。" >&2
    fi
    bash "$tmp" "$@"
)

# 以 root 运行时不需要 sudo。精简镜像/容器里常常没有安装 sudo，
# 此时 `sudo xxx` 会以 "command not found" 失败，导致所有 sysctl 写入、
# modprobe、模块探测被误判为失败（明明权限足够）。
# 因此统一走 $SUDO：root 下为空，非 root 下为 sudo。
# 注意：必须在任何引用 $SUDO 的代码之前定义（set -u 下引用未定义变量会直接退出）。
if [[ $EUID -eq 0 ]]; then
    SUDO=""
else
    SUDO="sudo"
fi

# 仅接受规范的普通文件路径，禁止通过目录软链接清理其他位置。
safe_file_path() {
    local path=$1 physical logical
    [[ -n "$path" && "$path" != / && ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || return 1
    physical=$(realpath -m -- "$path") && logical=$(realpath -ms -- "$path") &&
        [[ "$physical" == "$logical" ]]
}

# 锁由最外层命令持有；子函数不重复获取，菜单等输入时不占锁。
with_write_lock() (
    local lock="${BBR_LOCK_FILE:-/run/bbr-v3-pro.lock}" fd
    safe_file_path "$lock" || return 1
    exec {fd}>>"$lock" || return 1
    if ! flock -w "${BBR_LOCK_TIMEOUT:-10}" "$fd"; then
        log_error "无法获取写锁 $lock，请检查 flock 或等待其他 bbr 操作结束。"
        return 1
    fi
    "$@"
)

show_help() {
    echo "bbr-v3-pro v$BBR_SCRIPT_VERSION"
    echo "用法: $0 [选项]"
    echo "  --version                  查看脚本版本"
    echo "  --update [--force]         把快捷命令 bbr 更新到最新版（--force 强制覆盖）"
    echo "  --status                   查看当前网络状态与内核版本"
    echo "  --install-kernel           安装/更新最新版 BBRv3 内核"
    echo "  --install-kernel=<ver>     安装指定版本 BBRv3 内核（如 7.3.1）"
    echo "  --allow-unverified         允许在缺少 SHA256SUMS 时继续安装内核（不推荐）"
    echo "  --allow-secure-boot        允许在已开启 Secure Boot 的主机上继续安装内核（风险自负）"
    echo "  --apply-bbr                启用系统原生 BBR + FQ"
    echo "  --tune=ai-gateway          应用 AI 网关与跨洋全栈优化（推荐默认）"
    echo "  --tune=smart               应用智能 BDP 动态带宽优化（可配合 --bw= 与 --rtt=）"
    echo "  --tune=apac                应用亚太短链路低延迟优化"
    echo "  --disable-ipv6             逐接口禁用 IPv6，保留 lo，SSH 状态不明时中止"
    echo "  --restore-ipv6             恢复禁用前的 IPv6 状态"
    echo "  --check-ports              检查关键端口占用状态"
    echo "  hy2 [参数]                 3x-ui Hysteria2 端口跳跃管理（也可用 --hy2）"
    echo "                             体检用 bbr hy2 --check，预览用 bbr hy2 --apply --dry-run"
    echo "  --clean                    撤销托管的持久化调优，部分运行值保留至重启"
    echo "  --mitigate-cve             应用 Dirty Frag 与 CVE-2026-31431 安全缓解 (写入黑名单并卸载高危模块)"
    echo "  --uninstall-kernel         先从备用发行版内核启动，运行中或锁定的包禁止删除"
    echo "  --uninstall-all            卸载 bbr 与调优配置，保留 Hy2 转发和服务"
    echo "  --yes, -y                  无人值守自动确认（默认不立即重启）"
    echo "  --no-reboot                安装/卸载内核后不触发重启"
    echo "  --bw=<Mbps> --rtt=<ms>     配合 --tune=smart 指定非交互式带宽与延迟"
    echo "  --help                     查看此帮助信息"
}

ARCH="${ARCH:-$(uname -m)}"

if (( ! BBR_SOURCED )); then
    # 子命令独立解析，避免 --help 被 bbr 截获或体检触发 apt 安装。
    if [[ "${1:-}" == hy2 || "${1:-}" == --hy2 ]]; then
        shift
        run_hy2 "$@"
        exit $?
    fi

    # 信息类与自更新参数提前处理：不依赖 root 与发行版，支持任意参数顺序（如 --force --update）
    if [[ $# -gt 0 ]]; then # 信息操作无需写锁
        _early_action=""
        _early_force=0
        _early_extra=()
        for _earg in "$@"; do
            case "$_earg" in
                --version|-V)
                    _early_action="version"
                    ;;
                --help|-h)
                    _early_action="help"
                    ;;
                --update|--self-update)
                    _early_action="update"
                    ;;
                --force|-f)
                    _early_force=1
                    ;;
                *)
                    _early_extra+=("$_earg")
                    ;;
            esac
        done
        if [[ -n "$_early_action" ]]; then
            case "$_early_action" in
                version)
                    echo "bbr-v3-pro v$BBR_SCRIPT_VERSION"
                    exit 0
                    ;;
                help)
                    show_help
                    exit 0
                    ;;
                update)
                    if (( ${#_early_extra[@]} > 0 )); then
                        log_error "与 --update 不兼容的额外参数: ${_early_extra[*]}"
                        exit 1
                    fi
                    if (( EUID != 0 )) && is_valid_github_repo "$GITHUB_REPO"; then
                        sudo bash "$0" "$@"
                        exit $?
                    fi
                    is_valid_github_repo "$GITHUB_REPO" || { log_error "非法的仓库地址格式: $GITHUB_REPO"; exit 1; }
                    with_write_lock self_update "$_early_force"
                    exit $?
                    ;;
            esac
        fi
    fi

    # 确保以 root 权限执行
    if [[ $EUID -ne 0 ]]; then
        log_error "请使用 root 权限运行此脚本 (例如: sudo bash $0)"
        exit 1
    fi

    # 检查系统发行版
    if ! command -v apt-get &> /dev/null; then
        log_error "当前脚本仅支持基于 Debian / Ubuntu 的系统。"
        exit 1
    fi

    # 检测系统架构
    if [[ "$ARCH" != "aarch64" && "$ARCH" != "x86_64" ]]; then
        log_error "不支持的系统架构: $ARCH (仅支持 x86_64 与 aarch64)"
        exit 1
    fi
fi

# 核心路径常量（支持环境变量覆盖以方便自动化测试隔离）
SYSCTL_CONF="${SYSCTL_CONF:-/etc/sysctl.d/99-z-bbr-v3-pro.conf}"
SYSCTL_D_DIR="${SYSCTL_D_DIR:-/etc/sysctl.d}"
OLD_SYSCTL_CONF="${OLD_SYSCTL_CONF:-/etc/sysctl.d/99-bbr-v3-pro.conf}"
LEGACY_SYSCTL_CONF="${LEGACY_SYSCTL_CONF:-/etc/sysctl.conf}"
MODULES_CONF="${MODULES_CONF:-/etc/modules-load.d/bbr-v3-pro-qdisc.conf}"
CONNTRACK_MODULES_CONF="${CONNTRACK_MODULES_CONF:-/etc/modules-load.d/bbr-v3-pro-conntrack.conf}"
CONNTRACK_PROC_DIR="${CONNTRACK_PROC_DIR:-/proc/sys/net/netfilter}"
SECURITY_MODPROBE_CONF="${SECURITY_MODPROBE_CONF:-/etc/modprobe.d/99-bbr-v3-pro-security.conf}"
IPV6_SYSCTL_CONF="${IPV6_SYSCTL_CONF:-/etc/sysctl.d/99-bbr-v3-pro-ipv6.conf}"
IPV6_BACKUP_STATE="${IPV6_BACKUP_STATE:-/var/lib/bbr-v3-pro/ipv6-before-disable}"
BOOTLOADER_BACKUP_DIR="${BOOTLOADER_BACKUP_DIR:-/var/lib/bbr-v3-pro/bootloader-backup}"
DMI_ID_DIR="${DMI_ID_DIR:-/sys/class/dmi/id}"
VMBUS_DIR="${VMBUS_DIR:-/sys/bus/vmbus}"
BOOT_DIR="${BOOT_DIR:-/boot}"
GRUB_CFG_PATH="${GRUB_CFG_PATH:-/boot/grub/grub.cfg}"
EFIVARS_DIR="${EFIVARS_DIR:-/sys/firmware/efi/efivars}"
DKMS_LIB_DIR="${DKMS_LIB_DIR:-/var/lib/dkms}"
SSHD_CONFIG_PATH="${SSHD_CONFIG_PATH:-/etc/ssh/sshd_config}"
PROC_VZ_DIR="${PROC_VZ_DIR:-/proc/vz}"
PROC_BC_DIR="${PROC_BC_DIR:-/proc/bc}"
PROC_BEANCOUNTERS="${PROC_BEANCOUNTERS:-/proc/user_beancounters}"
PROC_INIT_ENVIRON="${PROC_INIT_ENVIRON:-/proc/1/environ}"
DOCKERENV_PATH="${DOCKERENV_PATH:-/.dockerenv}"
CONTAINERENV_PATH="${CONTAINERENV_PATH:-/run/.containerenv}"
SSHD_CONFIG_D_DIR="${SSHD_CONFIG_D_DIR:-/etc/ssh/sshd_config.d}"
IPV6_CONF_DIR="${IPV6_CONF_DIR:-/proc/sys/net/ipv6/conf}"
GRUB_DEFAULT_PATH="${GRUB_DEFAULT_PATH:-/etc/default/grub}"
FSTAB_PATH="${FSTAB_PATH:-/etc/fstab}"
APT_SOURCES_DIR="${APT_SOURCES_DIR:-/etc/apt/sources.list.d}"

# 不移动系统源文件。仅当 Caddy 源出错时用私有目录重试。
apt_refresh() (
    local tmp f out deadline=$((SECONDS + 60)) filtered=0
    local -a opts=(-o APT::Update::Error-Mode=any)
    tmp=$(mktemp -d) || return 1
    trap 'rm -rf -- "$tmp"' EXIT
    trap 'exit 130' HUP INT TERM
    while :; do
        if out=$(LC_ALL=C apt-get "${opts[@]}" update 2>&1); then return 0; fi
        printf '%s\n' "$out" >&2
        if grep -Eq 'Could not get lock|Unable to acquire.*lock|Unable to lock directory' <<< "$out"; then
            (( SECONDS < deadline )) || return 1
            sleep 1
        elif (( !filtered )) && grep -qi 'caddy' <<< "$out"; then
            filtered=1
            for f in "$APT_SOURCES_DIR"/*.list "$APT_SOURCES_DIR"/*.sources; do
                [[ -f "$f" && "${f##*/}" != caddy* ]] || continue
                cp -L -- "$f" "$tmp/" || return 1
            done
            opts+=(-o "Dir::Etc::sourceparts=$tmp" -o APT::Get::List-Cleanup=false)
        else
            return 1
        fi
    done
)

# 依赖修复与检查
check_and_install_deps() {
    local missing_pkgs=()
    command -v curl >/dev/null 2>&1   || missing_pkgs+=("curl")
    command -v wget >/dev/null 2>&1   || missing_pkgs+=("wget")
    command -v jq >/dev/null 2>&1     || missing_pkgs+=("jq")
    command -v dpkg >/dev/null 2>&1   || missing_pkgs+=("dpkg")
    command -v awk >/dev/null 2>&1    || missing_pkgs+=("gawk")
    command -v sed >/dev/null 2>&1    || missing_pkgs+=("sed")
    command -v sysctl >/dev/null 2>&1 || missing_pkgs+=("procps")
    if ! command -v ip >/dev/null 2>&1 || ! command -v ss >/dev/null 2>&1; then
        missing_pkgs+=("iproute2")
    fi

    if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
        # 去重
        local -A seen=()
        local unique_pkgs=()
        for p in "${missing_pkgs[@]}"; do
            if [[ -z "${seen[$p]:-}" ]]; then
                seen[$p]=1
                unique_pkgs+=("$p")
            fi
        done

        log_info "检测到缺失必要依赖包: ${unique_pkgs[*]}，正在自动安装..."
        
        apt_refresh || { log_error "软件源更新失败或锁等待超时，未安装依赖。"; return 1; }
        if ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y "${unique_pkgs[@]}"; then
            log_error "自动安装依赖失败，请手动排查 apt 软件源后重试。"
            exit 1
        fi
        log_success "所有依赖环境已准备就绪。"
    fi
}

# 判断 $0 是否是一个可以安全复制成快捷命令的真实脚本文件。
# 反例：`sudo bash install.sh` 时 $0 是字面量 "bash"，而 bash 确实是 PATH 里的
# 一个可读文件，旧实现会直接把 /bin/bash 复制成 /usr/local/bin/bbr。
is_self_script_file() {
    local f="${1:-}"
    [[ -n "$f" ]] || return 1
    case "$f" in
        /dev/fd/*|/proc/*|bash|sh|dash|-bash|sudo) return 1 ;;
    esac

    # 规范化相对路径（如 ./install.sh）为绝对路径
    if [[ "$f" != /* ]]; then
        if command -v realpath >/dev/null 2>&1; then
            f="$(realpath "$f" 2>/dev/null || echo "$f")"
        elif command -v readlink >/dev/null 2>&1; then
            f="$(readlink -f "$f" 2>/dev/null || echo "$f")"
        elif [[ -e "$f" ]]; then
            f="$(cd "$(dirname "$f")" 2>/dev/null && pwd -P)/$(basename "$f")"
        fi
    fi

    [[ "$f" == /* && -f "$f" && -r "$f" ]] || return 1
    head -n 1 "$f" 2>/dev/null | grep -Eq '^#!.*\b(bash|sh)\b' || return 1
    # 内容指纹：确认是本项目管理脚本，避免把无关脚本装成 bbr
    grep -q 'QUICK_COMMAND_PATH=' "$f" 2>/dev/null || return 1
    return 0
}

# 默认自动注册快捷命令 bbr (安全校验管道路径，防止把 /dev/fd/* 复制为空文件)
ensure_quick_command() {
    [[ -f "$QUICK_COMMAND_PATH" ]] && return 0

    # 函数内用 BASH_SOURCE 比 $0 可靠，退化到 $0
    local self="${BASH_SOURCE[0]:-$0}"
    if [[ -n "$self" && "$self" != /* ]]; then
        if command -v realpath >/dev/null 2>&1; then
            self="$(realpath "$self" 2>/dev/null || echo "$self")"
        elif command -v readlink >/dev/null 2>&1; then
            self="$(readlink -f "$self" 2>/dev/null || echo "$self")"
        elif [[ -e "$self" ]]; then
            self="$(cd "$(dirname "$self")" 2>/dev/null && pwd -P)/$(basename "$self")"
        fi
    fi

    local target_dir stage_tmp
    target_dir="$(dirname "$QUICK_COMMAND_PATH")"

    if is_self_script_file "$self"; then
        stage_tmp="$(mktemp "${target_dir}/.bbr.install.XXXXXX" 2>/dev/null || true)"
        if [[ -n "$stage_tmp" ]] && cp "$self" "$stage_tmp" && chmod 755 "$stage_tmp" && mv -f "$stage_tmp" "$QUICK_COMMAND_PATH"; then
            return 0
        fi
        [[ -n "$stage_tmp" ]] && rm -f "$stage_tmp" 2>/dev/null || true
    fi

    # 管道执行或文件名不可靠时走网络；写入临时文件校验后再原子替换，避免留下残缺文件
    if ! is_valid_github_repo "$GITHUB_REPO"; then
        log_warn "GITHUB_REPO 格式非法 ($GITHUB_REPO)，跳过快捷命令自动安装。"
        return 0
    fi
    local dl_tmp
    dl_tmp="$(mktemp "${target_dir}/.bbr.install.XXXXXX" 2>/dev/null || mktemp)"
    if curl -fsSL "https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh" -o "$dl_tmp" 2>/dev/null \
        && grep -q 'QUICK_COMMAND_PATH=' "$dl_tmp" 2>/dev/null \
        && chmod 755 "$dl_tmp" \
        && mv -f "$dl_tmp" "$QUICK_COMMAND_PATH"; then
        return 0
    fi
    rm -f "$dl_tmp" 2>/dev/null || true
    log_warn "快捷命令 $QUICK_COMMAND_PATH 安装失败，不影响本次运行。"
}

# ==============================================================================
#  安全缓解 (Dirty Frag / CVE-2026-31431 风险面收敛)
#  说明: 本项目 v2.1.0+ 自建内核已在编译期关闭 IPsec ESP / RxRPC / AEAD
#  (CONFIG_XFRM_ESP / CONFIG_INET_ESP / CONFIG_INET6_ESP / CONFIG_AF_RXRPC /
#  CONFIG_CRYPTO_USER_API_AEAD)。本组函数面向发行版默认内核或旧版内核提供
#  运行期 modprobe 黑名单缓解，仅在显式执行 --mitigate-cve 或菜单对应项时写入。
# ==============================================================================

# 当前运行内核是否已关闭 AEAD 用户态接口
current_kernel_disables_aead() {
    local kernel_release boot_config
    kernel_release=$(uname -r)
    boot_config="${BOOT_DIR}/config-$kernel_release"

    if [[ -r "$boot_config" ]]; then
        grep -q '^# CONFIG_CRYPTO_USER_API_AEAD is not set' "$boot_config"
        return $?
    fi

    if [[ -r /proc/config.gz ]] && command -v gzip >/dev/null 2>&1; then
        gzip -dc /proc/config.gz 2>/dev/null \
            | grep -q '^# CONFIG_CRYPTO_USER_API_AEAD is not set'
        return $?
    fi

    return 1
}

# 幂等追加一条 modprobe 规则
ensure_security_rule() {
    local rule="$1"
    local changed_var="$2"
    if ! grep -Fqx "$rule" "$SECURITY_MODPROBE_CONF" 2>/dev/null; then
        echo "$rule" | $SUDO tee -a "$SECURITY_MODPROBE_CONF" >/dev/null
        printf -v "$changed_var" '%s' 1
    fi
}

module_loaded() {
    lsmod 2>/dev/null | awk -v name="${1//-/_}" '$1==name {found=1} END {exit !found}'
}

apply_security_mitigations() {
    local unload_modules="${1:-0}"
    local changed=0 managed_marker="# Managed by bbr-v3-pro"

    $SUDO touch "$SECURITY_MODPROBE_CONF" 2>/dev/null || {
        log_warn "无法写入 $SECURITY_MODPROBE_CONF，跳过安全缓解。"
        return 1
    }

    if ! grep -Fqx "$managed_marker" "$SECURITY_MODPROBE_CONF" 2>/dev/null; then
        echo "$managed_marker" | $SUDO tee -a "$SECURITY_MODPROBE_CONF" >/dev/null
        changed=1
    fi

    # Dirty Frag 风险面: esp4 / esp6 / rxrpc
    ensure_security_rule "blacklist esp4" changed
    ensure_security_rule "install esp4 /bin/false" changed
    ensure_security_rule "blacklist esp6" changed
    ensure_security_rule "install esp6 /bin/false" changed
    ensure_security_rule "blacklist rxrpc" changed
    ensure_security_rule "install rxrpc /bin/false" changed

    # CVE-2026-31431: AEAD 用户态接口当前仍开启，写入 algif_aead 黑名单收敛；
    # 一旦内核配置侧关闭该接口（current_kernel_disables_aead 为真），
    # 则移除黑名单，避免留下无用规则掩盖真实配置状态。
    if current_kernel_disables_aead; then
        local removed=0
        if grep -Eq '^(blacklist algif_aead|install algif_aead /bin/false)$' "$SECURITY_MODPROBE_CONF" 2>/dev/null; then
            $SUDO sed -i '/^blacklist algif_aead$/d' "$SECURITY_MODPROBE_CONF"
            $SUDO sed -i '/^install algif_aead \/bin\/false$/d' "$SECURITY_MODPROBE_CONF"
            removed=1
            log_info "当前内核已关闭 CRYPTO_USER_API_AEAD，已移除多余的 algif_aead 黑名单。"
        fi
        (( removed )) && changed=1
    else
        ensure_security_rule "blacklist algif_aead" changed
        ensure_security_rule "install algif_aead /bin/false" changed
    fi

    # 已加载的模块仅在显式请求时卸载，避免菜单启动时打断已有 IPsec VPN 隧道
    if (( unload_modules )); then
        local mod
        for mod in esp4 esp6 rxrpc algif_aead; do
            if module_loaded "$mod"; then
                if $SUDO modprobe -r "$mod" 2>/dev/null; then
                    log_info "已卸载模块 $mod，当前会话缓解已生效。"
                else
                    log_warn "模块 $mod 正被占用，黑名单将在重启后生效。"
                fi
            fi
        done
    fi

    if (( changed )); then
        log_success "安全缓解规则已写入: $SECURITY_MODPROBE_CONF"
    else
        log_info "安全缓解规则已存在，无需变更。"
    fi
    return 0
}

# 安全缓解状态（0=已启用 1=未完全启用）
security_mitigation_status() {
    local rule
    for rule in "blacklist esp4" "blacklist esp6" "blacklist rxrpc"; do
        grep -Fqx "$rule" "$SECURITY_MODPROBE_CONF" 2>/dev/null || return 1
    done
    if ! current_kernel_disables_aead; then
        grep -Fqx "blacklist algif_aead" "$SECURITY_MODPROBE_CONF" 2>/dev/null || return 1
    fi
    return 0
}

# ==============================================================================
#  内存安全计算引擎 (Memory Safety Clamp) - 针对 512M/768M/1G 小机器防 OOM 核心算法
# ==============================================================================
get_safe_memory_limits() {
    local mem_kb
    mem_kb=$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 1048576)
    MEM_TOTAL_MB=$(( mem_kb / 1024 ))

    # 内核页面大小：net.ipv4.tcp_mem 的单位是【内核页面数】而非字节。
    # 硬编码 4096 在 64KB 页面的 ARM64 内核上会把允许页数放大约 16 倍，
    # 使内存钳位完全失效。改用 getconf 探测，探测失败才回退 4KB。
    local page_size
    page_size=$(getconf PAGESIZE 2>/dev/null || true)
    if ! [[ "$page_size" =~ ^[0-9]+$ ]] || (( page_size <= 0 )); then
        page_size=4096
        log_warn "无法探测内核页面大小，按 4KB 计算 tcp_mem 水位。"
    fi

    # 1. 计算全局 TCP 内存池水位 (net.ipv4.tcp_mem，单位为内核页面数)
    # min: 物理内存 10% | pressure: 物理内存 25% | max: 物理内存 40%
    TCP_MEM_MIN=$(( (mem_kb * 1024 * 10 / 100) / page_size ))
    TCP_MEM_PRESSURE=$(( (mem_kb * 1024 * 25 / 100) / page_size ))
    TCP_MEM_MAX=$(( (mem_kb * 1024 * 40 / 100) / page_size ))

    # 2. 计算单连接 Socket 缓冲区硬性物理上限 (Byte)
    # 严格钳位在物理内存的 15% 以内，杜绝多并发时打穿内存
    MAX_SOCKET_BYTES=$(( mem_kb * 1024 * 15 / 100 ))

    # 预设档位限制 (768M 机器上限约 16MB，1G 机器上限约 24MB)
    local default_cap=$(( 16 * 1024 * 1024 ))
    if (( mem_kb < 600000 )); then
        default_cap=$(( 8 * 1024 * 1024 ))
    elif (( mem_kb > 1500000 )); then
        default_cap=$(( 32 * 1024 * 1024 ))
    fi

    if (( default_cap > MAX_SOCKET_BYTES )); then
        TARGET_SOCKET_BYTES=$MAX_SOCKET_BYTES
    else
        TARGET_SOCKET_BYTES=$default_cap
    fi

    # 按内存分档的网卡接收队列、TCP 半连接队列与 conntrack 上限
    TARGET_BACKLOG=4096
    (( MEM_TOTAL_MB >= 1024 )) && TARGET_BACKLOG=10000

    TARGET_SYN_BACKLOG=4096
    TARGET_CONNTRACK_MAX=65536
    if (( mem_kb < 600000 )); then
        TARGET_SYN_BACKLOG=2048
        TARGET_CONNTRACK_MAX=32768
    elif (( mem_kb > 4000000 )); then
        TARGET_SYN_BACKLOG=8192
        TARGET_CONNTRACK_MAX=262144
    elif (( mem_kb > 1500000 )); then
        TARGET_SYN_BACKLOG=8192
        TARGET_CONNTRACK_MAX=131072
    fi
}

# ==============================================================================
#  sysctl 持久化管理函数
#
#  为什么用"段标记"而不是拆成多个文件：
#  /etc/sysctl.d/ 按【文件名字典序】加载，后加载者覆盖先加载者。'-'(0x2d) 小于
#  '.'(0x2e)，因此 99-bbr-v3-pro-qdisc.conf 会排在 99-bbr-v3-pro.conf 之前，
#  拆文件会让调优段永久压过算法段（用户"切 cake 后重启"会静默回到 fq）。
#  单文件分段可以保证"段间互不清除"，前提是两个段的键集合不重叠。
# ==============================================================================

# 段标记不配对（文件被截断）时拒绝改写，避免静默吞掉后续内容
assert_sysctl_sections_intact() {
    [[ -e "$SYSCTL_CONF" ]] || return 0
    awk '
        /^# >>> / { if (s || NF!=3 || seen[$3]++ || $3!~/^(tune|qdisc)$/) exit 1; s=$3; next }
        /^# <<< / { if (!s || NF!=3 || $3!=s) exit 1; s=""; next }
        s && /^[[:space:]]*[^#[:space:]][^=]*=/ {
            k=$0; sub(/=.*/, "", k); gsub(/[[:space:]]/, "", k)
            if (keys[k]++) exit 1
        }
        END { if (s) exit 1 }
    ' "$SYSCTL_CONF" || { log_error "配置段标记或键重复，请检查 $SYSCTL_CONF"; return 1; }
}

# 在当前操作内登记每个目标文件的原始内容和最后写入的摘要。
# 回滚仅触及仍与本次写入一致的文件，保留并发的外部修改。
NET_TX=""
net_digest() {
    if [[ ! -e "$1" ]]; then echo absent; else sha256sum < "$1"; fi
}

net_save() {
    local f=$1
    safe_file_path "$f" || return 1
    [[ -n "$NET_TX" ]] || return 0
    if [[ -n "${tx_id[$f]:-}" ]]; then
        [[ "$(net_digest "$f")" == "${tx_after[$f]}" ]]
        return
    fi
    local n=${#tx_files[@]}
    if [[ -e "$f" ]]; then cp -p -- "$f" "$NET_TX/$n" || return 1; fi
    tx_files+=("$f")
    tx_id[$f]=$((n+1))
    tx_after[$f]=$(net_digest "$f")
}

net_write() {
    net_save "$1" && atomic_write "$1" || return 1
    if [[ -n "$NET_TX" ]]; then tx_after[$1]=$(net_digest "$1"); fi
}

net_remove() {
    [[ -e "$1" || -L "$1" ]] || return 0
    net_save "$1" && rm -f -- "$1" || return 1
    if [[ -n "$NET_TX" ]]; then tx_after[$1]=absent; fi
}

net_finish() {
    local rc=$1 i f key failed=0
    trap - EXIT HUP INT TERM
    if (( rc )); then
        for ((i=${#tx_files[@]}-1;i>=0;i--)); do
            f=${tx_files[i]}
            if ! safe_file_path "$f" || [[ "$(net_digest "$f")" != "${tx_after[$f]}" ]]; then
                log_warn "$f 已被外部修改，保留现场。"; failed=1
            elif [[ -f "$NET_TX/$i" ]]; then
                atomic_write "$f" < "$NET_TX/$i" && chmod --reference="$NET_TX/$i" "$f" || failed=1
            else
                rm -f -- "$f" || failed=1
            fi
        done
        for key in "${!tx_new[@]}"; do
            [[ "$(sysctl -n "$key" 2>/dev/null)" == "${tx_new[$key]}" ]] || continue
            sysctl -w "$key=${tx_old[$key]}" >/dev/null || failed=1
        done
    fi
    if (( failed )); then log_error "回滚不完整，请检查 $NET_TX"; else rm -rf -- "$NET_TX"; fi
    exit "$rc"
}

network_transaction() (
    local -a tx_files=()
    local -A tx_id=() tx_after=() tx_old=() tx_new=()
    local key PENDING_QDISC=""
    NET_TX=$(mktemp -d) || return 1
    trap 'net_finish $?' EXIT
    trap 'exit 130' HUP INT TERM
    assert_sysctl_sections_intact || return 1
    "$@" || return 1
    for key in "${!tx_new[@]}"; do
        if [[ "$(sysctl -n "$key" 2>/dev/null)" != "${tx_new[$key]}" ]]; then
            log_error "最终回读失败：$key"; return 1
        fi
    done
    if [[ -n "$PENDING_QDISC" ]]; then
        apply_qdisc_to_active_interfaces "$PENDING_QDISC" || {
            log_warn "部分网卡未切换，默认值已持久化。请逐个核对出口。"
            report_qdisc_application "$PENDING_QDISC"
            trap - EXIT; rm -rf -- "$NET_TX"; return 1
        }
        report_qdisc_application "$PENDING_QDISC"
    fi
)

detect_virtualization_type() {
    local virt=""
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        virt="$(systemd-detect-virt 2>/dev/null || true)"
        if [[ -n "$virt" && "$virt" != "none" ]]; then
            echo "$virt"
            return 0
        fi
    fi
    if [[ ( -d "$PROC_VZ_DIR" || -f "$PROC_BEANCOUNTERS" ) && ! -d "$PROC_BC_DIR" ]]; then
        echo "openvz"
        return 0
    fi
    if [[ -r "$PROC_INIT_ENVIRON" ]]; then
        local ctype
        ctype="$(tr '\0' '\n' < "$PROC_INIT_ENVIRON" 2>/dev/null | awk -F= '/^container=/ {print $2; exit}' || true)"
        if [[ -n "$ctype" ]]; then
            echo "$ctype"
            return 0
        fi
    fi
    if [[ -f "$DOCKERENV_PATH" ]]; then
        echo "docker"
        return 0
    fi
    if [[ -f "$CONTAINERENV_PATH" ]]; then
        echo "podman"
        return 0
    fi
    if is_hyperv_system; then
        echo "microsoft"
        return 0
    fi
    echo "unknown"
}

is_container_vps() {
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        if systemd-detect-virt --container --quiet 2>/dev/null; then
            return 0
        fi
    fi
    if [[ ( -d "$PROC_VZ_DIR" || -f "$PROC_BEANCOUNTERS" ) && ! -d "$PROC_BC_DIR" ]]; then
        return 0
    fi
    if [[ -r "$PROC_INIT_ENVIRON" ]]; then
        if tr '\0' '\n' < "$PROC_INIT_ENVIRON" 2>/dev/null \
            | grep -Eq '^container=(lxc|lxc-libvirt|openvz|docker|podman|systemd-nspawn|oci)$'; then
            return 0
        fi
    fi
    if [[ -f "$DOCKERENV_PATH" || -f "$CONTAINERENV_PATH" ]]; then
        return 0
    fi
    return 1
}

assert_not_container_environment() {
    if is_container_vps; then
        local vtype
        vtype="$(detect_virtualization_type)"
        log_error "检测到容器型虚拟化环境 (${vtype})：容器型 VPS 共享宿主机内核，无法安装或卸载内核，已拒绝执行。"
        log_info "提示: 如需调整允许范围内的网络参数，可改用 --apply-bbr 或 --tune=*。"
        return 1
    fi
    return 0
}

warn_if_container_tuning() {
    if is_container_vps; then
        local vtype
        vtype="$(detect_virtualization_type)"
        log_warn "检测到容器型 VPS (${vtype})：部分内核参数（如 tcp_mem / netdev_max_backlog / conntrack）可能受宿主机限制无法写入，BBR 是否可用取决于宿主机内核；将继续尝试应用并按回读结果如实报告。"
    fi
}

# 规范化真实文件路径，用于去重并避免 sed -i 破坏符号链接
resolve_real_path() {
    local p="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath "$p" 2>/dev/null || echo "$p"
    elif command -v readlink >/dev/null 2>&1; then
        readlink -f "$p" 2>/dev/null || echo "$p"
    else
        echo "$p"
    fi
}

# 从文本内容中提取非注释的 sysctl 键，转义点号并拼接为 ERE 正则
collect_sysctl_keys_regex_from_text() {
    local text="$1"
    printf '%s\n' "$text" | awk '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        /=/ {
            key = $0
            sub(/=.*/, "", key)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            if (key != "" && !seen[key]++) {
                gsub(/\./, "\\.", key)
                keys = (keys == "" ? key : keys "|" key)
            }
        }
        END { if (keys != "") print keys }
    '
}

# 收集除 $SYSCTL_CONF 之外的去重真实 sysctl 配置文件路径（解析软链接，不直接改写软链接本身）
collect_unique_other_sysctl_files() {
    local sysctl_dir="${SYSCTL_D_DIR:-/etc/sysctl.d}"
    local legacy_conf="${LEGACY_SYSCTL_CONF:-/etc/sysctl.conf}"
    local self_real=""
    [[ -n "${SYSCTL_CONF:-}" ]] && self_real="$(resolve_real_path "$SYSCTL_CONF")"

    local -a candidates=()
    [[ -e "$legacy_conf" ]] && candidates+=("$legacy_conf")
    if [[ -d "$sysctl_dir" ]]; then
        local extra_conf
        for extra_conf in "$sysctl_dir"/*.conf; do
            [[ -e "$extra_conf" ]] || continue
            [[ -n "${SYSCTL_CONF:-}" && "$extra_conf" == "$SYSCTL_CONF" ]] && continue
            candidates+=("$extra_conf")
        done
    fi

    local -A seen_real=()
    local cand real_p
    for cand in "${candidates[@]}"; do
        real_p="$(resolve_real_path "$cand")"
        [[ -f "$real_p" && ! -L "$real_p" ]] || continue
        [[ -n "$self_real" && "$real_p" == "$self_real" ]] && continue
        if [[ -z "${seen_real[$real_p]:-}" ]]; then
            seen_real[$real_p]=1
            printf '%s\n' "$real_p"
        fi
    done
}

# 统计系统中被 [bbr-v3-pro override] 归档的历史条目数
count_sysctl_overrides() {
    local total=0 f c
    while IFS= read -r f; do
        [[ -r "$f" ]] || continue
        c="$(grep -c '\[bbr-v3-pro override\]' "$f" 2>/dev/null || true)"
        [[ "$c" =~ ^[0-9]+$ ]] && total=$((total + c))
    done < <(collect_unique_other_sysctl_files)
    echo "$total"
}

# ==============================================================================
#  清理 /etc/sysctl.conf 与 /etc/sysctl.d/*.conf 中的冲突旧参数
#
#  背景与必要性：
#  Linux sysctl --system 会按字典序加载配置并最后读取 /etc/sysctl.conf。
#  如果其他脚本已写入同名旧键，会覆盖 bbr-v3-pro 的参数。
#  关键保护：只针对【本次实际写入段】的非注释键执行归档，避免误注释用户
#  更高值的受保护参数（如被"只升不降"跳过的 somaxconn / nf_conntrack_max），
#  也避免 --apply-bbr 误伤用户的缓冲区设置；同时解析符号链接的真实路径，
#  不破坏 /etc/sysctl.d/99-sysctl.conf -> ../sysctl.conf。
# ==============================================================================
neutralize_sysctl_conf_conflicts() {
    local section_content="${1:-}"

    # 旧版配置可能混有管理员设置，与其他文件一样仅归档冲突行。
    # 2. 按本次写入段构造需要中和的键集合（避免波及跳过项或其他未改动参数）
    local keys_regex=""
    if (( $# >= 1 )); then
        keys_regex="$(collect_sysctl_keys_regex_from_text "$section_content")"
        [[ -n "$keys_regex" ]] || return 0
    elif [[ -n "${SYSCTL_CONF:-}" && -r "${SYSCTL_CONF:-}" ]]; then
        keys_regex="$(collect_sysctl_keys_regex_from_text "$(cat "$SYSCTL_CONF" 2>/dev/null || true)")"
        [[ -n "$keys_regex" ]] || return 0
    else
        keys_regex='net\.core\.default_qdisc|net\.ipv4\.tcp_congestion_control|net\.core\.rmem_max|net\.core\.wmem_max|net\.core\.netdev_max_backlog|net\.core\.somaxconn|net\.ipv4\.tcp_max_syn_backlog|net\.ipv4\.tcp_rmem|net\.ipv4\.tcp_wmem|net\.ipv4\.tcp_mem|net\.ipv4\.tcp_limit_output_bytes|net\.ipv4\.tcp_slow_start_after_idle|net\.ipv4\.tcp_window_scaling|net\.ipv4\.tcp_mtu_probing|net\.ipv4\.tcp_notsent_lowat|net\.netfilter\.nf_conntrack_max|net\.netfilter\.nf_conntrack_tcp_timeout_time_wait|net\.netfilter\.nf_conntrack_tcp_timeout_syn_recv|net\.netfilter\.nf_conntrack_udp_timeout|net\.netfilter\.nf_conntrack_udp_timeout_stream'
    fi

    # 3. 收集去重后的真实目标文件（不通过软链接做 sed -i，保护软链接本身）
    local -a target_files=()
    local f
    while IFS= read -r f; do
        [[ -n "$f" ]] && target_files+=("$f")
    done < <(collect_unique_other_sysctl_files)

    (( ${#target_files[@]} == 0 )) && return 0

    local target_file found=0 changed
    for target_file in "${target_files[@]}"; do
        if grep -Eq "^[[:space:]]*(${keys_regex})[[:space:]]*=" "$target_file"; then
            changed=$(sed -E "s/^([[:space:]]*(${keys_regex})[[:space:]]*=.*)$/# [bbr-v3-pro override] \1/" "$target_file") || return 1
            net_write "$target_file" <<< "$changed" || return 1
            found=$((found + 1))
        fi
    done

    if (( found > 0 )); then
        log_info "已自动归档系统中 ${found} 份配置里的同名冲突旧参数（仅限本次写入项），确保 bbr-v3-pro 生效且不破坏未改动项。"
    fi
    return 0
}

# 按段替换：删除同名段后重写。
#
# 实现要点（教训）：绝不能在这里用 awk 的 nextfile。
# nextfile 的语义是"停止处理当前文件"，因此当目标段【不是最后一段】时，
# 它会把目标段之后的所有内容一并丢掉 —— 实测中"写 qdisc 段把后面的
# tune 段整个截断"就是这么发生的，正好毁掉本机制要保护的东西。
# 正确做法是用 skip 标志在流式处理中跳过目标段，其余内容原样保留。
replace_sysctl_section() {
    local section="$1" content next original=/dev/null
    if [[ -z "$NET_TX" ]]; then network_transaction replace_sysctl_section "$section"; return; fi
    [[ ! -e "$SYSCTL_CONF" ]] || original=$SYSCTL_CONF
    content=$(cat) || return 1
    next=$(awk -v s="$section" '
        $0 == "# >>> " s {skip=1; next}
        $0 == "# <<< " s {skip=0; next}
        !skip {print}
    ' "$original") || return 1
    [[ -z "$next" ]] || next+=$'\n'
    next+="# >>> $section"$'\n'"$content"$'\n'"# <<< $section"
    net_write "$SYSCTL_CONF" <<< "$next" || return 1
    assert_sysctl_sections_intact && neutralize_sysctl_conf_conflicts "$content"
}

SYSCTL_FAILURES=0
SYSCTL_FAIL_KEYS=""

sysctl_norm() {
    printf '%s' "$1" | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//'
}

sysctl_apply_verify() {
    local key="$1" val="$2" want got
    if [[ -n "$NET_TX" && -z "${tx_old[$key]+x}" ]]; then
        tx_old[$key]=$(sysctl -n "$key" 2>/dev/null) || {
            SYSCTL_FAILURES=$((SYSCTL_FAILURES+1)); SYSCTL_FAIL_KEYS+=" $key"; return 1; }
    fi
    if ! $SUDO sysctl -w "$key=$val" >/dev/null 2>&1; then
        SYSCTL_FAILURES=$((SYSCTL_FAILURES + 1))
        SYSCTL_FAIL_KEYS="${SYSCTL_FAIL_KEYS} ${key}"
        log_warn "内核拒绝写入 ${key}=${val}（可能超出上限或该内核不支持）"
        return 1
    fi
    want="$(sysctl_norm "$val")"
    got=$(sysctl -n "$key" 2>/dev/null || true)
    if [[ -n "$NET_TX" ]]; then tx_new[$key]=$got; fi
    got=$(sysctl_norm "$got")
    if [[ "$got" != "$want" ]]; then
        SYSCTL_FAILURES=$((SYSCTL_FAILURES + 1))
        SYSCTL_FAIL_KEYS="${SYSCTL_FAIL_KEYS} ${key}"
        log_warn "${key} 未被完全采纳：期望 [${want}]，实际 [${got}]"
        return 1
    fi
    return 0
}

sysctl_report() {
    if (( SYSCTL_FAILURES > 0 )); then
        log_warn "本次共 ${SYSCTL_FAILURES} 个参数未完全生效：${SYSCTL_FAIL_KEYS}"
        log_warn "常见原因：内核未编译该参数、值超出内核硬上限、或小内存机器水位偏低。"
        return 1
    fi
    log_success "全部内核参数已写入并通过回读校验。"
    return 0
}

# 每个顶层操作开始时复位计数器，保证一次操作只出一份报告。
# 调优函数会调用 apply_bbr_and_qdisc（它自己也会 report 一次），
# 若不复位就会出现"同一次操作报告两遍"的重复输出。
sysctl_reset_counters() {
    SYSCTL_FAILURES=0
    SYSCTL_FAIL_KEYS=""
}

# ==============================================================================
#  调优参数的安全取值（避免影响同机其它服务）
#
#  注意：这两个函数在"跳过"时会设置 SKIP_* 标记，持久化写入必须据此
#  决定是否落盘、或落盘为当前实际值。否则会出现"运行态正确跳过、配置文件
#  却写死一个更小的值"，重启后被静默降级（例如 somaxconn 系统默认 8192，
#  配置文件写 4096，重启即从 8192 降到 4096）。
# ==============================================================================

# tcp_mem 是全局 TCP 内存池水位。小于 256MB 的机器按 10/25/40% 算出的水位
# 会低于内核默认值（默认量级 9501/12669/19003 pages），反而收紧吞吐，因此跳过。
apply_safe_tcp_mem() {
    local mem_mb="${MEM_TOTAL_MB:-0}"
    SKIP_TCP_MEM=0
    if (( mem_mb > 0 && mem_mb < 256 )); then
        log_warn "物理内存 ${mem_mb}MB 偏小，按比例算得的 tcp_mem 水位低于内核默认值，已跳过该项。"
        SKIP_TCP_MEM=1
        return 0
    fi
    sysctl_apply_verify net.ipv4.tcp_mem "$TCP_MEM_MIN $TCP_MEM_PRESSURE $TCP_MEM_MAX"
}

# somaxconn 是全系统 listen backlog 上限，影响同机所有服务（Caddy/Nginx/Redis）。
# 只在系统当前值偏小时提高；若当前值已经更高，则运行态不动、持久化也不写死，
# 避免重启后把系统降到 4096。
sysctl_conf_manages_key() {
    [[ -f "$SYSCTL_CONF" ]] || return 1
    awk -F= -v key="$1" '
      /^# >>> tune$/ {inside=1;next}
      /^# <<< tune$/ {inside=0}
      inside && NF==2 {
        gsub(/[[:space:]]/,"",$1); sub(/[[:space:]#]*#.*/,"",$2); gsub(/[[:space:]]/,"",$2)
        if ($1==key && $2~/^[0-9]+$/) {print $2; found=1}
      }
      END {exit !found}' "$SYSCTL_CONF"
}

guard_limit() {
    local key=$1 target=$2 skip=$3 value=$4 current old f external=0 restored
    printf -v "$skip" 1
    if ! current=$(sysctl -n "$key") || [[ ! "$current" =~ ^[0-9]+$ ]]; then
        SYSCTL_FAILURES=$((SYSCTL_FAILURES+1)); SYSCTL_FAIL_KEYS+=" $key"; return 1
    fi
    old=$(sysctl_conf_manages_key "$key" || :)
    while read -r f; do
        [[ -f "$f" ]] || continue
        if awk -v key="$key" -v t="$target" '
            {sub(/^# \[bbr-v3-pro override\] /,""); sub(/#.*/,""); gsub(/[[:space:]]/,""); split($0,p,"=")}
            p[1]==key && p[2]~/^[0-9]+$/ && p[2]+0>=t {found=1}
            END {exit !found}' "$f"; then
            external=1
            if grep -Fq '# [bbr-v3-pro override]' "$f"; then
                restored=$(awk -v k="$key" -v t="$target" '
                    /^# \[bbr-v3-pro override\] / {
                        line=$0; sub(/^# \[bbr-v3-pro override\] /,"",line); split(line,a,"="); gsub(/[[:space:]]/,"",a[1])
                        if(a[1]==k && a[2]+0>=t) $0=line
                    } {print}' "$f") || return 1
                net_write "$f" <<< "$restored" || return 1
            fi
        fi
    done < <(collect_unique_other_sysctl_files)
    if (( 10#$current < target )); then
        sysctl_apply_verify "$key" "$target" || return 1
    elif [[ -z "$old" ]]; then return 0
    elif (( 10#$current > target )); then target=$old
    fi
    (( external == 0 )) || return 0
    printf -v "$value" '%s' "$target"
    printf -v "$skip" 0
}

apply_safe_somaxconn() {
    guard_limit net.core.somaxconn 4096 SKIP_SOMAXCONN SAVE_SOMAXCONN
}

apply_safe_syn_backlog() {
    guard_limit net.ipv4.tcp_max_syn_backlog "${TARGET_SYN_BACKLOG:-4096}" SKIP_SYN_BACKLOG SAVE_SYN
}

# 条件式 conntrack 调优：仅当内核已加载/激活 nf_conntrack（如启用了 NAT、
# UFW、Docker 或 Hy2 端口跳跃）时才扩容连接追踪表并收紧超时；
# 纯直连未加载该模块时不强行加载，保持零额外内核开销。
apply_safe_conntrack() {
    local target_ct="${TARGET_CONNTRACK_MAX:-65536}"
    CONNTRACK_ACTIVE=0
    SKIP_CONNTRACK_MAX=0
    CONNTRACK_TIMEOUT_LINES=""

    if [[ ! -r "${CONNTRACK_PROC_DIR}/nf_conntrack_max" ]] \
        && ! sysctl -n net.netfilter.nf_conntrack_max >/dev/null 2>&1; then
        log_info "未检测到 nf_conntrack（当前未启用 NAT/连接追踪），已跳过连接表调优（保持零额外开销）。"
        return 0
    fi

    CONNTRACK_ACTIVE=1
    guard_limit net.netfilter.nf_conntrack_max "$target_ct" SKIP_CONNTRACK_MAX SAVE_CT || return 1

    # 收紧残留半开/TIME_WAIT/旧端口跳跃 UDP 超时，加快释放槽位
    local pair key val
    for pair in \
        "net.netfilter.nf_conntrack_tcp_timeout_time_wait=30" \
        "net.netfilter.nf_conntrack_tcp_timeout_syn_recv=20" \
        "net.netfilter.nf_conntrack_udp_timeout=30" \
        "net.netfilter.nf_conntrack_udp_timeout_stream=60"; do
        key="${pair%%=*}"
        val="${pair#*=}"
        if sysctl -n "$key" >/dev/null 2>&1; then
            sysctl_apply_verify "$key" "$val" || return 1
        elif ! val=$(sysctl_conf_manages_key "$key"); then
            continue
        fi
        CONNTRACK_TIMEOUT_LINES+="${CONNTRACK_TIMEOUT_LINES:+$'\n'}${key} = ${val}"
    done

    # 若 nf_conntrack 以模块编译，则声明开机加载，防止重启后 sysctl 早于 iptables 执行而忽略调优
    if [[ -f "$CONNTRACK_MODULES_CONF" && "$(cat "$CONNTRACK_MODULES_CONF")" != nf_conntrack ]]; then
        log_error "保留自定义模块配置：$CONNTRACK_MODULES_CONF"; return 1
    fi
    if modinfo nf_conntrack >/dev/null 2>&1 || module_loaded nf_conntrack; then
        net_write "$CONNTRACK_MODULES_CONF" <<< nf_conntrack || return 1
    else
        net_remove "$CONNTRACK_MODULES_CONF" || return 1
    fi
    return 0
}

# 生成受保护的持久化条目（somaxconn / tcp_max_syn_backlog / tcp_mem / conntrack）。
# 被跳过时输出提示注释而不是写死数值，保证"重启后不会比现在更差"。
emit_guarded_tune_lines() {
    if (( ${SKIP_SOMAXCONN:-0} )); then
        echo "# net.core.somaxconn 保持不变（系统当前值已不低于 4096，本次未改动）"
    else
        echo "net.core.somaxconn = ${SAVE_SOMAXCONN:-4096}"
    fi
    if (( ${SKIP_SYN_BACKLOG:-0} )); then
        echo "# net.ipv4.tcp_max_syn_backlog 保持不变（系统当前值已不低于 ${TARGET_SYN_BACKLOG:-4096}，本次未改动）"
    else
        echo "net.ipv4.tcp_max_syn_backlog = ${SAVE_SYN:-4096}"
    fi
    if (( ${SKIP_TCP_MEM:-0} )); then
        echo "# net.ipv4.tcp_mem 保持不变（物理内存偏小，本次未改动）"
    else
        echo "net.ipv4.tcp_mem = $TCP_MEM_MIN $TCP_MEM_PRESSURE $TCP_MEM_MAX"
    fi
    if (( ${CONNTRACK_ACTIVE:-0} )); then
        if (( ${SKIP_CONNTRACK_MAX:-0} )); then
            echo "# net.netfilter.nf_conntrack_max 保持不变（系统当前值已不低于 ${TARGET_CONNTRACK_MAX:-65536}，本次未改动）"
        else
            echo "net.netfilter.nf_conntrack_max = ${SAVE_CT:-65536}"
        fi
        if [[ -n "${CONNTRACK_TIMEOUT_LINES:-}" ]]; then
            printf '%s\n' "$CONNTRACK_TIMEOUT_LINES"
        fi
    elif [[ -f "$SYSCTL_CONF" ]]; then
        # 模块暂不可用时不接管新键，也不丢弃上次已持久化的值。
        awk '/^# >>> tune$/ {inside=1} /^# <<< tune$/ {inside=0}
             inside && /^[[:space:]]*net\.netfilter\.nf_conntrack_[a-z_]+[[:space:]]*=[[:space:]]*[0-9]+[[:space:]]*(#.*)?$/ {print}' "$SYSCTL_CONF"
    fi
}

# 加载队列调度内核模块（探测函数：只判断可用性，不产生校验副作用）
load_qdisc_module() {
    local qdisc_name="$1"
    local module_name="sch_$qdisc_name"
    if ! module_loaded "$module_name"; then
        $SUDO modprobe "$module_name" 2>/dev/null || true
    fi
    # 内建调度器可能没有模块，由随后的 sysctl 写入与读回确认可用性。
    return 0
}

# ==============================================================================
#  网卡队列即时切换
#  net.core.default_qdisc 只影响【新建】队列，已经挂在出口网卡上的 root qdisc
#  不会随之改变。因此除写 sysctl 外，还需对当前默认路由出口网卡执行
#  `tc qdisc replace`，这才是真正的"立即生效"。
# ==============================================================================

# 取默认路由（v4 + v6）的出口网卡名
get_default_route_ifaces() {
    { ip -o route show default 2>/dev/null || true
      ip -o -6 route show default 2>/dev/null || true
    } | awk '{for (i = 1; i <= NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u
}

# 把队列调度模块声明为开机加载。
#
# 背景：fq 是内核内置（CONFIG_NET_SCH_FQ=y），开机即可用；
# 而 cake / fq_codel / fq_pie 在本项目内核中是模块（=m）。
# 若只在运行时 modprobe、不写 modules-load.d，重启后 systemd-sysctl
# 应用 net.core.default_qdisc=cake 时模块可能尚未加载，该行会被忽略，
# 队列静默回退 —— 表现为"设置成功但重启后失效"。
persist_qdisc_module() {
    local qdisc="$1"
    local module_name="sch_$qdisc"

    if [[ -f "$MODULES_CONF" && ! "$(cat "$MODULES_CONF")" =~ ^sch_(fq|cake|fq_codel|fq_pie)$ ]]; then
        log_error "保留自定义模块配置：$MODULES_CONF"; return 1
    fi
    # fq 为内核内置，无需声明；同时清理可能残留的旧声明
    if [[ "$qdisc" == "fq" ]]; then
        net_remove "$MODULES_CONF" || return 1
        return 0
    fi

    # 确认模块确实存在再写，避免写入一个加载不了的条目
    if modinfo "$module_name" >/dev/null 2>&1 || module_loaded "$module_name"; then
        net_write "$MODULES_CONF" <<< "$module_name" || return 1
        log_info "已声明开机加载模块: $module_name ($MODULES_CONF)"
    else
        # 可能是内置或该内核不支持，清理旧声明并如实说明
        net_remove "$MODULES_CONF" || return 1
        log_warn "$module_name 不可作为模块加载（可能内置或内核不支持），未写入开机加载声明。"
    fi
    return 0
}

# 把出口网卡的 root qdisc 替换为指定算法。
# 只有内核默认、无自定义句柄的简单队列允许替换。多出口逐个报告。
apply_qdisc_to_active_interfaces() {
    local qdisc=$1 iface before after prev handle filters classes failures=0
    command -v tc >/dev/null || { log_warn "缺少 tc，仅设置默认队列。"; return 0; }
    while read -r iface; do
        [[ -n "$iface" ]] || continue
        before=$(tc qdisc show dev "$iface") || { failures=1; continue; }
        read -r _ prev handle _ <<< "$before"
        if [[ "$before" == *$'\n'* || "$before" != *" root "* || "$handle" != 0: ||
              ! "$prev" =~ ^(fq|fq_codel|pfifo_fast)$ ]]; then
            log_warn "保留 $iface 的自定义或多队列配置：$before"; continue
        fi
        [[ "$prev" != "$qdisc" ]] || continue
        # handle 0: 也可能带限速或非默认参数，单凭类型无法重建。
        if [[ ! "$before" =~ [[:space:]]root([[:space:]]+refcnt[[:space:]]+[0-9]+)?[[:space:]]*$ ]]; then
            log_warn "保留 $iface 的队列参数：$before"; continue
        fi
        filters=$(tc filter show dev "$iface" root) && classes=$(tc class show dev "$iface") ||
            { log_warn "无法核对 $iface 层级，保留原配置。"; continue; }
        if [[ -n "$filters$classes" ]]; then log_warn "保留 $iface 的过滤器与类别。"; continue; fi
        if tc qdisc replace dev "$iface" root "$qdisc" &&
            after=$(tc qdisc show dev "$iface") && [[ "$after" == "qdisc $qdisc "*" root "* ]]; then
            log_info "$iface 已切换为 $qdisc"
        else
            failures=1
            after=$(tc qdisc show dev "$iface") || { log_warn "$iface 无法回读，请检查。"; continue; }
            if [[ "$after" == "$before" ]]; then log_warn "$iface 切换失败，原队列未变。"
            elif [[ "$after" == "qdisc $qdisc "*" root "* && "$after" != *$'\n'* ]]; then
                if ! tc qdisc replace dev "$iface" root "$prev" ||
                    ! after=$(tc qdisc show dev "$iface") || [[ "$after" != "$before" ]]; then
                    log_error "$iface 恢复 $prev 后未通过核验，请检查 tc qdisc show dev $iface"
                fi
            else log_warn "$iface 队列状态已变化，请人工核对。"; fi
        fi
    done < <(get_default_route_ifaces)
    return "$failures"
}

# 回读网卡实际队列，并区分"sysctl 已生效"与"网卡已切换"两个层次
report_qdisc_application() {
    local qdisc="$1" iface cur matched=0
    command -v tc >/dev/null 2>&1 || return 0

    while IFS= read -r iface; do
        [[ -n "$iface" ]] || continue
        cur="$(tc qdisc show dev "$iface" 2>/dev/null | awk '/^qdisc/ {print $2; exit}')"
        if [[ "$cur" == "$qdisc" ]]; then
            log_success "网卡 $iface 实际队列: $cur（已即时生效）"
            matched=1
        else
            log_warn "网卡 $iface 实际队列: ${cur:-未知}，期望 $qdisc"
        fi
    done < <(get_default_route_ifaces)

    if (( matched == 0 )); then
        log_warn "网卡层未即时切换：内核参数 default_qdisc 已生效，但既有队列要到网卡重置或重启后才替换。"
        log_warn "自定义、分层和多队列设备请保留原有策略。"
    fi
    return 0
}

# 应用拥塞控制算法与队列
apply_bbr_and_qdisc() {
    if [[ -z "$NET_TX" ]]; then network_transaction apply_bbr_and_qdisc "$@"; return; fi
    local algo="${1:-bbr}"
    local qdisc="${2:-fq}"
    local defer_finalize="${3:-0}"

    sysctl_reset_counters
    warn_if_container_tuning
    log_info "正在配置拥塞算法 [$algo] 与队列调度 [$qdisc]..."
    load_qdisc_module "$qdisc" || true

    sysctl_apply_verify net.core.default_qdisc "$qdisc"
    sysctl_apply_verify net.ipv4.tcp_congestion_control "$algo"

    # 网卡层即时生效（sysctl 只影响新建队列）
    PENDING_QDISC="$qdisc"

    # 算法只写 qdisc 段，不触碰 tune 段（调优参数会原样保留）
    (( SYSCTL_FAILURES == 0 )) || { sysctl_report; return 1; }
    replace_sysctl_section "qdisc" <<EOF || return 1
# bbr-v3-pro: congestion control & qdisc
net.core.default_qdisc = $qdisc
net.ipv4.tcp_congestion_control = $algo
EOF

    # 模块化编译的队列算法必须在开机早期加载：
    # fq 是内核内置（CONFIG_NET_SCH_FQ=y），无需处理；
    # cake / fq_codel / fq_pie 均为模块（=m），若不在 modules-load.d 中
    # 声明，重启后 systemd-sysctl 应用 default_qdisc 时模块可能尚未加载，
    # 该行会被忽略，队列静默回退到默认值 —— 表现为"设置成功但重启后失效"。
    persist_qdisc_module "$qdisc" || return 1

    if (( defer_finalize )); then
        return 0
    fi

    sysctl_report || return 1

    log_success "配置已生效并持久化至: $SYSCTL_CONF"
    log_info "  当前拥塞控制算法: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 未知)"
    local eff_qdisc; eff_qdisc="$(current_effective_qdisc)"
    if [[ -n "$eff_qdisc" ]]; then
        log_info "  当前队列调度算法: ${eff_qdisc} (网卡实际生效)"
    else
        log_info "  当前队列调度算法: $(sysctl -n net.core.default_qdisc 2>/dev/null || echo 未知) (内核默认)"
    fi
    # 算法部分的成败已在上面 report 过，这里清空计数，避免调用方
    # （如 AI 预设）的最终报告把同一批失败重复统计一遍。
    sysctl_reset_counters
    return 0
}

# 复位调优保护标记，避免多次调用预设间残留跳过状态
reset_tune_guard_flags() {
    SKIP_SOMAXCONN=0
    SKIP_SYN_BACKLOG=0
    SKIP_TCP_MEM=0
    CONNTRACK_ACTIVE=0
    SKIP_CONNTRACK_MAX=0
    CONNTRACK_TIMEOUT_LINES=""
}

# ==============================================================================
#  方案 4: 静态预设优化 (AI 网关 / 跨洋大带宽 / TCP+UDP 复合)
# ==============================================================================
apply_ai_gateway_tuning() {
    if [[ -z "$NET_TX" ]]; then network_transaction apply_ai_gateway_tuning; return; fi
    log_info "正在计算系统物理内存边界并应用 AI 网关 & 跨洋全栈优化预设..."
    get_safe_memory_limits

    local algo="bbr"
    local qdisc="fq"
    local output_bytes="4194304"

    # 算法归 qdisc 段，本函数只负责 tune 段（defer_finalize=1 避免重复 sysctl --system）
    apply_bbr_and_qdisc "$algo" "$qdisc" 1 || return 1

    # 1. 运行时立即应用（算法参数已由 apply_bbr_and_qdisc 写入并校验）
    reset_tune_guard_flags
    sysctl_apply_verify net.core.rmem_max "$TARGET_SOCKET_BYTES"
    sysctl_apply_verify net.core.wmem_max "$TARGET_SOCKET_BYTES"
    sysctl_apply_verify net.core.netdev_max_backlog "$TARGET_BACKLOG"
    apply_safe_somaxconn || return 1
    apply_safe_syn_backlog || return 1
    sysctl_apply_verify net.ipv4.tcp_rmem "4096 87380 $TARGET_SOCKET_BYTES"
    sysctl_apply_verify net.ipv4.tcp_wmem "4096 65536 $TARGET_SOCKET_BYTES"
    apply_safe_tcp_mem || return 1
    apply_safe_conntrack || return 1
    sysctl_apply_verify net.ipv4.tcp_limit_output_bytes "$output_bytes"
    sysctl_apply_verify net.ipv4.tcp_slow_start_after_idle "0"
    sysctl_apply_verify net.ipv4.tcp_window_scaling "1"
    sysctl_apply_verify net.ipv4.tcp_mtu_probing "1"
    sysctl_apply_verify net.ipv4.tcp_notsent_lowat "16384"

    # 2. 持久化写入（只替换 tune 段）
    (( SYSCTL_FAILURES == 0 )) || { sysctl_report; return 1; }
    replace_sysctl_section "tune" <<EOF || return 1
# bbr-v3-pro: AI Gateway & High-Throughput Cross-Pacific Tuning
# UDP / QUIC Buffer (Optimized for Hysteria 2 & Caddy HTTP/3)
net.core.rmem_max = $TARGET_SOCKET_BYTES
net.core.wmem_max = $TARGET_SOCKET_BYTES
net.core.netdev_max_backlog = $TARGET_BACKLOG
$(emit_guarded_tune_lines)

# TCP Buffer & Low Latency (Optimized for VLESS & AI Model Streaming)
net.ipv4.tcp_rmem = 4096 87380 $TARGET_SOCKET_BYTES
net.ipv4.tcp_wmem = 4096 65536 $TARGET_SOCKET_BYTES
net.ipv4.tcp_limit_output_bytes = $output_bytes
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 16384
EOF

    sysctl_report || return 1

    log_success "AI 网关与跨洋全栈优化预设已写入：$SYSCTL_CONF（tune 段）"
    echo -e "  ${BOLD}核心调优摘要：${PLAIN}"
    echo -e "  - 拥塞控制 / 队列 : ${GREEN}$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 未知) + $(sysctl -n net.core.default_qdisc 2>/dev/null || echo 未知)${PLAIN}"
    echo -e "  - 单 Socket 缓冲区: ${GREEN}$((TARGET_SOCKET_BYTES / 1024 / 1024)) MB${PLAIN} (已实施小内存安全钳位)"
    if (( ${SKIP_TCP_MEM:-0} )); then
        echo -e "  - 全局 TCP 水位线 : ${YELLOW}保持内核默认 (物理内存 < 256MB，已跳过压缩)${PLAIN}"
    else
        echo -e "  - 全局 TCP 水位线 : ${GREEN}${TCP_MEM_MIN} / ${TCP_MEM_PRESSURE} / ${TCP_MEM_MAX} Pages${PLAIN} (最大占内存 40%)"
    fi
    echo -e "  - 网卡接收队列    : ${GREEN}${TARGET_BACKLOG}${PLAIN} (按物理内存 ${MEM_TOTAL_MB}MB 分档，防 Hy2 端口跳跃瞬时丢包)"
    echo -e "  - 空闲慢启动降速  : ${GREEN}已禁用 (tcp_slow_start_after_idle=0，大模型提示响应零延迟)${PLAIN}"
    echo -e "  - MTU 黑洞探测    : ${GREEN}已启用 (防跨洋大 Token 长上下文丢包)${PLAIN}"
    return 0
}

# ==============================================================================
#  方案 5: BBR v3 智能带宽动态优化 (基于 BDP 带宽时延积计算模型)
# ==============================================================================
apply_smart_bandwidth_tuning() {
    if [[ -z "$NET_TX" ]]; then network_transaction apply_smart_bandwidth_tuning; return; fi
    echo -e "\n${BOLD}================= BBR v3 智能带宽优化 (BDP 计算引擎) =================${PLAIN}"
    echo -e "根据您的【实际线路带宽】与【真实网络延迟(RTT)】，科学计算最佳吞吐缓冲区大小。"
    echo -e "------------------------------------------------------------------------"
    
    get_safe_memory_limits
    local algo="bbr"
    local qdisc="fq"
    local output_bytes="4194304"

    local user_bw="${CLI_BW:-}"
    local rtt_ms="${CLI_RTT:-}"

    if [[ -z "$user_bw" ]]; then
        if [[ -t 0 && "${ASSUME_YES:-0}" != "1" ]]; then
            read -r -p "请输入 VPS 峰值带宽 (Mbps，直接回车默认 100): " user_bw
        else
            user_bw="100"
        fi
    fi
    user_bw=$(echo "$user_bw" | tr -d '[:space:]')
    if [[ -n "$user_bw" ]] && ! user_bw=$(decimal_value "$user_bw" 1 1000000 cap); then
        log_warn "无效的带宽参数 [${user_bw}]，已回退为默认值 100 Mbps。"
        user_bw=100
    fi
    [[ -z "$user_bw" ]] && user_bw=100

    if [[ -n "$rtt_ms" ]] && ! rtt_ms=$(decimal_value "$rtt_ms" 1 60000 cap); then
        log_warn "无效的延迟参数 [${rtt_ms}]，将使用默认延迟 180 ms。"
        rtt_ms=""
    fi

    if [[ -z "$rtt_ms" ]]; then
        if [[ -t 0 && "${ASSUME_YES:-0}" != "1" ]]; then
            echo -e "\n请选择您的主要目标链路延迟特征："
            echo -e "  1. 美西 / 欧美长链路 (RTT 约 150ms ~ 250ms，美区住宅/VPS 推荐)"
            echo -e "  2. 亚太近距离链路 (RTT 约 30ms ~ 80ms，香港/日本/新加坡)"
            echo -e "  3. 自定义输入延迟 (ms)"
            read -r -p "请选择 [1-3] (回车默认 1): " rtt_choice
            rtt_choice=$(echo "$rtt_choice" | tr -d '[:space:]')

            rtt_ms=180
            case "$rtt_choice" in
                2) rtt_ms=60 ;;
                3)
                    read -r -p "请输入真实往返延迟 RTT (毫秒，例如 180): " user_rtt
                    user_rtt=$(echo "$user_rtt" | tr -d '[:space:]')
                    if rtt_ms=$(decimal_value "$user_rtt" 1 60000 cap); then
                        :
                    else
                        rtt_ms=180
                        log_warn "无效的自定义 RTT [${user_rtt}]，已回退默认值 180 ms。"
                    fi
                    ;;
                *) rtt_ms=180 ;;
            esac
        else
            rtt_ms=180
        fi
    fi

    # BDP 计算公式: BDP(Bytes) = (带宽(Mbps) * 10^6 / 8) * (延迟(ms) / 1000)
    # 结合 BBR 的动态拥塞窗口增益系数 (~2.5x - 3x BDP) 留足突发空间
    local bdp_raw=$(( (user_bw * 125000 * rtt_ms) / 1000 ))
    local calculated_buffer=$(( bdp_raw * 3 ))

    # 设定下限保底 4MB，默认单连接封顶 BBR_MAX_SOCKET_MB (默认 128MB)，且不能击穿小内存 15% 钳位线
    local min_floor=$(( 4 * 1024 * 1024 ))
    local max_socket_mb="${BBR_MAX_SOCKET_MB:-128}"
    if ! max_socket_mb=$(decimal_value "$max_socket_mb" 4 2047); then
        log_warn "套接字上限无效，回退到 128 MiB。"
        max_socket_mb=128
    fi
    local max_cap_bytes=$(( max_socket_mb * 1024 * 1024 ))
    (( calculated_buffer < min_floor )) && calculated_buffer=$min_floor
    if (( calculated_buffer > max_cap_bytes )); then
        calculated_buffer=$max_cap_bytes
        log_warn "计算结果超出单连接上限，已封顶为 ${max_socket_mb} MB（可通过环境变量 BBR_MAX_SOCKET_MB 调整）。"
    fi
    if (( calculated_buffer > MAX_SOCKET_BYTES )); then
        calculated_buffer=$MAX_SOCKET_BYTES
        log_warn "计算结果超出小内存安全线，已触发安全钳位限制为: $((MAX_SOCKET_BYTES / 1024 / 1024)) MB"
    fi

    # 算法归 qdisc 段，本函数只负责 tune 段（defer_finalize=1 避免重复 sysctl --system）
    apply_bbr_and_qdisc "$algo" "$qdisc" 1 || return 1

    reset_tune_guard_flags
    sysctl_apply_verify net.core.rmem_max "$calculated_buffer"
    sysctl_apply_verify net.core.wmem_max "$calculated_buffer"
    sysctl_apply_verify net.core.netdev_max_backlog "$TARGET_BACKLOG"
    apply_safe_somaxconn || return 1
    apply_safe_syn_backlog || return 1
    sysctl_apply_verify net.ipv4.tcp_rmem "4096 87380 $calculated_buffer"
    sysctl_apply_verify net.ipv4.tcp_wmem "4096 65536 $calculated_buffer"
    apply_safe_tcp_mem || return 1
    apply_safe_conntrack || return 1
    sysctl_apply_verify net.ipv4.tcp_limit_output_bytes "$output_bytes"
    sysctl_apply_verify net.ipv4.tcp_slow_start_after_idle "0"
    sysctl_apply_verify net.ipv4.tcp_window_scaling "1"
    sysctl_apply_verify net.ipv4.tcp_mtu_probing "1"
    sysctl_apply_verify net.ipv4.tcp_notsent_lowat "16384"

    (( SYSCTL_FAILURES == 0 )) || { sysctl_report; return 1; }
    replace_sysctl_section "tune" <<EOF || return 1
# bbr-v3-pro: Smart BDP Dynamic Tuning (BW: ${user_bw}Mbps, RTT: ${rtt_ms}ms)
net.core.rmem_max = $calculated_buffer
net.core.wmem_max = $calculated_buffer
net.core.netdev_max_backlog = $TARGET_BACKLOG
$(emit_guarded_tune_lines)
net.ipv4.tcp_rmem = 4096 87380 $calculated_buffer
net.ipv4.tcp_wmem = 4096 65536 $calculated_buffer
net.ipv4.tcp_limit_output_bytes = $output_bytes
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 16384
EOF

    sysctl_report || return 1

    log_success "BBR v3 智能带宽动态调优已完成并持久化生效！"
    echo -e "  - 输入基准      : ${GREEN}${user_bw} Mbps / RTT ${rtt_ms} ms${PLAIN}"
    echo -e "  - 计算所得套接字: ${GREEN}$((calculated_buffer / 1024 / 1024)) MB${PLAIN} (理论 BDP 黄金窗口)"
    if (( ${SKIP_TCP_MEM:-0} )); then
        echo -e "  - 物理安全线    : 物理内存 < 256MB，tcp_mem 保持内核默认"
    else
        echo -e "  - 物理安全线    : 全局 TCP 限制在物理内存 40% 水位内，仍需关注其他内存占用"
    fi
    return 0
}

# ==============================================================================
#  方案 6: 亚太短链路低延迟调优 (适用于香港 / 日本 / 新加坡等直连)
# ==============================================================================
apply_apac_tuning() {
    if [[ -z "$NET_TX" ]]; then network_transaction apply_apac_tuning; return; fi
    log_info "正在应用亚太短链路低延迟调优 (RTT < 80ms)..."
    get_safe_memory_limits

    local algo="bbr"
    local qdisc="fq"
    local output_bytes="4194304"

    local apac_buffer=$(( 8 * 1024 * 1024 ))
    if (( apac_buffer > MAX_SOCKET_BYTES )); then
        apac_buffer=$MAX_SOCKET_BYTES
    fi

    # 算法归 qdisc 段，本函数负责完整生效 BBR + FQ（defer_finalize=1 避免重复 sysctl --system）
    apply_bbr_and_qdisc "$algo" "$qdisc" 1 || return 1

    # 1. 运行时立即应用并回读校验
    reset_tune_guard_flags
    sysctl_apply_verify net.core.rmem_max "$apac_buffer"
    sysctl_apply_verify net.core.wmem_max "$apac_buffer"
    sysctl_apply_verify net.core.netdev_max_backlog "$TARGET_BACKLOG"
    apply_safe_somaxconn || return 1
    apply_safe_syn_backlog || return 1
    sysctl_apply_verify net.ipv4.tcp_rmem "4096 131072 $apac_buffer"
    sysctl_apply_verify net.ipv4.tcp_wmem "4096 16384 $apac_buffer"
    apply_safe_tcp_mem || return 1
    apply_safe_conntrack || return 1
    sysctl_apply_verify net.ipv4.tcp_slow_start_after_idle "0"
    sysctl_apply_verify net.ipv4.tcp_limit_output_bytes "$output_bytes"
    sysctl_apply_verify net.ipv4.tcp_window_scaling "1"
    sysctl_apply_verify net.ipv4.tcp_mtu_probing "1"
    sysctl_apply_verify net.ipv4.tcp_notsent_lowat "16384"

    # 2. 持久化写入（只替换 tune 段）
    (( SYSCTL_FAILURES == 0 )) || { sysctl_report; return 1; }
    replace_sysctl_section "tune" <<EOF || return 1
# bbr-v3-pro: APAC Low-Latency Tuning
net.core.rmem_max = $apac_buffer
net.core.wmem_max = $apac_buffer
net.core.netdev_max_backlog = $TARGET_BACKLOG
$(emit_guarded_tune_lines)
net.ipv4.tcp_rmem = 4096 131072 $apac_buffer
net.ipv4.tcp_wmem = 4096 16384 $apac_buffer
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_limit_output_bytes = $output_bytes
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 16384
EOF

    sysctl_report || return 1
    log_success "亚太机器低延迟优化已生效。"
    return 0
}

# ==============================================================================
#  清空网络优化配置 (一键回滚出厂默认)
# ==============================================================================
clear_network_tuning() {
    if [[ -z "$NET_TX" ]]; then network_transaction clear_network_tuning; return; fi
    log_info "正在撤销由 bbr-v3-pro 管理的持久化配置..."
    local cleaned
    if [[ -f "$SYSCTL_CONF" ]] && grep -Eq '^# >>> (qdisc|tune)$' "$SYSCTL_CONF"; then
        cleaned=$(awk '/^# >>> /{skip=1} !skip{print} /^# <<< /{skip=0}' "$SYSCTL_CONF") || return 1
        if [[ -n "$cleaned" ]]; then net_write "$SYSCTL_CONF" <<< "$cleaned" || return 1
        else net_remove "$SYSCTL_CONF" || return 1; fi
    fi
    if [[ -f "$MODULES_CONF" && "$(cat "$MODULES_CONF")" =~ ^sch_(fq|cake|fq_codel|fq_pie)$ ]]; then
        net_remove "$MODULES_CONF" || return 1
    fi
    if [[ -f "$CONNTRACK_MODULES_CONF" && "$(cat "$CONNTRACK_MODULES_CONF")" == nf_conntrack ]]; then
        net_remove "$CONNTRACK_MODULES_CONF" || return 1
    fi

    # 还原曾被 bbr-v3-pro 自动注释归档的旧条目（解析软链接目标，绝不破坏软链接）
    local f
    while IFS= read -r f; do
        [[ -f "$f" && ! -L "$f" && -w "$f" ]] || continue
        if grep -q '\[bbr-v3-pro override\]' "$f" 2>/dev/null; then
            cleaned=$(sed -E 's|^# \[bbr-v3-pro override\] ||' "$f") || return 1
            net_write "$f" <<< "$cleaned" || return 1
            log_info "已恢复 $f 中被暂存的旧配置参数。"
        fi
    done < <(collect_unique_other_sysctl_files)

    # 不全量重载其他组件的配置。运行态由用户核对后在维护窗口重启。

    # 删配置只能清掉"开机重新加载"的来源，当前内核里已写入的运行态值不会
    # 自动回退。这里把仍在生效的键列出来，避免用户以为已经还原干净。
    local key cur
    echo -e "${BOLD}以下运行态参数仍然生效（重启后由系统配置决定）：${PLAIN}"
    for key in net.core.default_qdisc net.ipv4.tcp_congestion_control \
               net.core.rmem_max net.core.wmem_max net.core.netdev_max_backlog \
               net.core.somaxconn net.ipv4.tcp_max_syn_backlog \
               net.ipv4.tcp_rmem net.ipv4.tcp_wmem \
               net.ipv4.tcp_mem \
               net.ipv4.tcp_limit_output_bytes net.ipv4.tcp_slow_start_after_idle \
               net.ipv4.tcp_notsent_lowat net.ipv4.tcp_window_scaling \
               net.ipv4.tcp_mtu_probing \
               net.netfilter.nf_conntrack_max \
               net.netfilter.nf_conntrack_tcp_timeout_time_wait \
               net.netfilter.nf_conntrack_tcp_timeout_syn_recv \
               net.netfilter.nf_conntrack_udp_timeout \
               net.netfilter.nf_conntrack_udp_timeout_stream; do
        cur="$(sysctl -n "$key" 2>/dev/null || true)"
        [[ -n "$cur" ]] && printf '    %-38s = %s\n' "$key" "$cur"
    done

    log_success "已移除本工具的持久化调优段。"
    log_warn "以上运行态参数将保持到重启；重启后系统按发行版默认值运行。"
    return 0
}

# ==============================================================================
#  端口冲突检测工具 (支持核心端口 + 交互式自定义端口查验)
# ==============================================================================
# 转进 Bash 算术前先按十进制字符串长度及字典序限幅。
decimal_value() {
    local LC_ALL=C digits=$1 min=$2 max=$3 policy=${4:-reject}
    [[ "$digits" =~ ^[0-9]+$ ]] || return 1
    digits=${digits#"${digits%%[!0]*}"}
    digits=${digits:-0}
    if (( ${#digits} > ${#max} )) || { (( ${#digits} == ${#max} )) && [[ "$digits" > "$max" ]]; }; then
        [[ "$policy" == cap ]] || return 1
        log_warn "输入超过上限，按 $max 计算。" >&2
        digits=$max
    fi
    (( 10#$digits >= min )) || return 1
    printf '%d\n' "$((10#$digits))"
}

check_port_conflicts() {
    echo -e "\n${BOLD}================= 系统关键端口占用探测 =================${PLAIN}"
    local default_ports=("80:tcp" "443:tcp" "443:udp" "8443:tcp" "8443:udp")
    
    printf "%-12s | %-8s | %-16s | %-24s\n" "端口" "协议" "监听状态" "占用进程 (PID/名称)"
    echo "------------------------------------------------------------------------"
    
    for p in "${default_ports[@]}"; do
        local port="${p%%:*}"
        local proto="${p##*:}"
        local state="空闲 (可使用)"
        local pinfo="无"
        local raw=""
        
        if [ "$proto" == "tcp" ]; then
            raw=$(ss -tlpn "sport = :$port" 2>/dev/null | grep -E ":$port\b" || true)
        else
            raw=$(ss -ulpn "sport = :$port" 2>/dev/null | grep -E ":$port\b" || true)
        fi
        
        if [ -n "$raw" ]; then
            state="${RED}已占用${PLAIN}"
            pinfo=$(echo "$raw" | awk '{print $NF}' | sed -E 's/users:\(\((.*)\)\)/\1/' | head -n 1)
        else
            state="${GREEN}空闲${PLAIN}"
        fi
        printf "%-12s | %-8s | %-22b | %-24s\n" "$port" "${proto^^}" "$state" "$pinfo"
    done
    echo "------------------------------------------------------------------------"
    echo -e "${BLUE}[最佳协同实践参考]${PLAIN}"
    echo -e "  - Caddy 反代: 监听 TCP 80/443 (若开启 HTTP/3 独占 UDP 443)"
    echo -e "  - Hysteria 2: 监听 8443 + 端口跳跃 (避开 UDP 443，互不冲突)"
    echo ""
    if [[ -t 0 && "${ASSUME_YES:-0}" != "1" ]]; then
        read -r -p "是否需要自定义查询特定端口？(输入端口号，回车跳过): " custom_p
        custom_p=$(echo "$custom_p" | tr -d '[:space:]')
        if custom_p=$(decimal_value "$custom_p" 1 65535); then
            echo -e "\n${BOLD}正在查询自定义端口 $custom_p...${PLAIN}"
            local tcp_raw udp_raw
            tcp_raw=$(ss -tlpn "sport = :$custom_p" 2>/dev/null | grep -E ":$custom_p\b" || true)
            udp_raw=$(ss -ulpn "sport = :$custom_p" 2>/dev/null | grep -E ":$custom_p\b" || true)
            if [ -n "$tcp_raw" ]; then
                echo -e "  TCP 状态: ${RED}已占用${PLAIN} 进程: $(echo "$tcp_raw" | awk '{print $NF}')"
            else
                echo -e "  TCP 状态: ${GREEN}空闲${PLAIN}"
            fi
            if [ -n "$udp_raw" ]; then
                echo -e "  UDP 状态: ${RED}已占用${PLAIN} 进程: $(echo "$udp_raw" | awk '{print $NF}')"
            else
                echo -e "  UDP 状态: ${GREEN}空闲${PLAIN}"
            fi
        fi
    fi
}

# ==============================================================================
#  BBRv3 版本判定
#  背景: 本项目内核把拥塞控制编进内核 (CONFIG_TCP_CONG_BBR=y)，
#  内建模块没有独立 .ko，modinfo 取不到内容，只靠 modinfo 会必然误判为
#  "非 v3"。因此增加 sysfs version 与内核发行版本命名两条交叉验证路径。
# ==============================================================================
bbr_is_v3() {
    local bbr_mod bbr_ver krel
    bbr_mod=$(modinfo tcp_bbr 2>/dev/null || true)
    bbr_ver=$(echo "$bbr_mod" | awk '/^version:/ {print $2}')
    [[ "$bbr_ver" == "3" ]] && return 0

    # sysfs version 强校验
    if [[ -r /sys/module/tcp_bbr/version ]]; then
        [[ "$(cat /sys/module/tcp_bbr/version 2>/dev/null)" == "3" ]] && return 0
        return 1
    fi

    # 内核发行版本强校验（杜绝官方原版 BBRv1 内核误报，如 6.12.0-bbrv3）
    krel="$(uname -r 2>/dev/null || true)"
    if [[ "$krel" =~ -bbrv3 ]]; then
        return 0
    fi

    return 1
}

# 读取当前出口网卡【实际生效】的 root qdisc。
# 为什么需要它：net.core.default_qdisc 只是"新建队列的默认值"，网卡上已经存在的
# root qdisc 不会随之改变。只显示 default_qdisc 会误导用户 ——
# 例如切到 cake 后 default_qdisc 仍显示 fq，而网卡实际已经在用 cake。
current_effective_qdisc() {
    local iface cur
    command -v tc >/dev/null 2>&1 || { echo ""; return 0; }
    while IFS= read -r iface; do
        [[ -n "$iface" ]] || continue
        cur="$(tc qdisc show dev "$iface" 2>/dev/null | awk '/^qdisc/ {print $2; exit}')"
        [[ -n "$cur" ]] && { echo "$cur"; return 0; }
    done < <(get_default_route_ifaces)
    echo ""
}

# ==============================================================================
#  获取当前网络核心状态 (用于顶部仪表盘与状态检查)
# ==============================================================================
get_network_metrics() {
    METRIC_KERNEL=$(uname -r)
    METRIC_ALGO=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "未知")
    METRIC_QDISC_DEFAULT=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "未知")
    METRIC_QDISC_IFACE=$(current_effective_qdisc)
    if [[ -n "$METRIC_QDISC_IFACE" && "$METRIC_QDISC_IFACE" != "$METRIC_QDISC_DEFAULT" ]]; then
        METRIC_QDISC="${METRIC_QDISC_IFACE} (网卡实际) / ${METRIC_QDISC_DEFAULT} (内核默认)"
    elif [[ -n "$METRIC_QDISC_IFACE" ]]; then
        METRIC_QDISC="$METRIC_QDISC_IFACE"
    else
        METRIC_QDISC="$METRIC_QDISC_DEFAULT"
    fi

    if bbr_is_v3; then
        METRIC_ALGO_DISPLAY="${METRIC_ALGO} (v3)"
    else
        METRIC_ALGO_DISPLAY="${METRIC_ALGO}"
    fi

    local cur_rmem
    cur_rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo "212992")
    if (( cur_rmem >= 10485760 )); then
        METRIC_UDP_BUFFER="$((cur_rmem / 1024 / 1024)) MB (AI/Hy2 专属大水管)"
    else
        METRIC_UDP_BUFFER="$((cur_rmem / 1024)) KB (系统默认)"
    fi

    local mem_total
    mem_total=$(awk '/MemTotal:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo "0")
    if [[ -f "$SYSCTL_CONF" ]] && grep -Eq '^[[:space:]]*net\.ipv4\.tcp_mem[[:space:]]*=' "$SYSCTL_CONF" 2>/dev/null; then
        METRIC_MEM_DISPLAY="${mem_total} MB (已开启 40% 防 OOM 保护)"
    else
        METRIC_MEM_DISPLAY="${mem_total} MB (系统默认)"
    fi

    local ct_max ct_cnt ct_pct
    ct_max="$(cat "${CONNTRACK_PROC_DIR}/nf_conntrack_max" 2>/dev/null || sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || true)"
    ct_cnt="$(cat "${CONNTRACK_PROC_DIR}/nf_conntrack_count" 2>/dev/null || sysctl -n net.netfilter.nf_conntrack_count 2>/dev/null || echo 0)"
    if [[ "$ct_max" =~ ^[0-9]+$ ]] && (( ct_max > 0 )); then
        [[ "$ct_cnt" =~ ^[0-9]+$ ]] || ct_cnt=0
        ct_pct=$(( ct_cnt * 100 / ct_max ))
        if (( ct_max < 32768 )); then
            METRIC_CONNTRACK_DISPLAY="${YELLOW}${ct_cnt} / ${ct_max} (${ct_pct}%, 上限偏低，高并发 NAT/Hy2 易满表丢包)${PLAIN}"
        elif (( ct_pct >= 75 )); then
            METRIC_CONNTRACK_DISPLAY="${RED}${ct_cnt} / ${ct_max} (${ct_pct}%, 连接表接近饱和)${PLAIN}"
        else
            METRIC_CONNTRACK_DISPLAY="${GREEN}${ct_cnt} / ${ct_max} (${ct_pct}%)${PLAIN}"
        fi
    else
        METRIC_CONNTRACK_DISPLAY="${GREEN}未激活 (纯直连无额外开销)${PLAIN}"
    fi

    local vtype
    vtype="$(detect_virtualization_type)"
    if is_container_vps; then
        METRIC_VIRT_DISPLAY="${YELLOW}${vtype} (容器型 VPS，不支持换核)${PLAIN}"
    else
        METRIC_VIRT_DISPLAY="${GREEN}${vtype}${PLAIN}"
    fi

    if security_mitigation_status; then
        if current_kernel_disables_aead; then
            METRIC_SECURITY_DISPLAY="${GREEN}已启用 (esp4/esp6/rxrpc 黑名单; 内核已编译期禁用 algif_aead)${PLAIN}"
        else
            METRIC_SECURITY_DISPLAY="${GREEN}已启用 (esp4/esp6/rxrpc/algif_aead 黑名单)${PLAIN}"
        fi
    else
        METRIC_SECURITY_DISPLAY="${YELLOW}未启用${PLAIN}"
    fi
}

check_bbr_status() {
    get_network_metrics
    local syn_cur override_cnt
    syn_cur="$(sysctl -n net.ipv4.tcp_max_syn_backlog 2>/dev/null || echo 未知)"
    override_cnt="$(count_sysctl_overrides)"
    echo -e "\n${BOLD}==================== BBR 状态与系统体检 ====================${PLAIN}"
    echo -e "脚本版本       : ${GREEN}$BBR_SCRIPT_VERSION${PLAIN}"
    echo -e "虚拟化类型     : ${METRIC_VIRT_DISPLAY}"
    echo -e "系统内核版本   : ${GREEN}$METRIC_KERNEL${PLAIN}"
    echo -e "TCP 拥塞控制   : ${GREEN}$METRIC_ALGO_DISPLAY${PLAIN}"
    echo -e "UDP 套接字缓冲 : ${GREEN}$METRIC_UDP_BUFFER${PLAIN}"
    echo -e "队列管理算法   : ${GREEN}$METRIC_QDISC${PLAIN}"
    echo -e "物理内存状态   : ${GREEN}$METRIC_MEM_DISPLAY${PLAIN}"
    echo -e "SYN 半连接队列 : ${GREEN}${syn_cur}${PLAIN}"
    echo -e "连接追踪状态   : ${METRIC_CONNTRACK_DISPLAY}"

    if [ -f "$SYSCTL_CONF" ]; then
        echo -e "持久化优化配置 : ${GREEN}已加载 ($SYSCTL_CONF)${PLAIN}"
    else
        echo -e "持久化优化配置 : ${YELLOW}未加载 (当前运行系统默认参数)${PLAIN}"
    fi
    if [[ "$override_cnt" =~ ^[0-9]+$ ]] && (( override_cnt > 0 )); then
        echo -e "历史归档参数   : ${YELLOW}${override_cnt} 条 ([bbr-v3-pro override]，如需还原原配置可执行 --clean)${PLAIN}"
    fi
    echo -e "安全缓解状态   : ${METRIC_SECURITY_DISPLAY}"
}

# ==============================================================================
#  安全可逆 IPv6 开关（含当前 SSH 会话防失联检测与状态快照备份）
# ==============================================================================
get_sshd_listen_ports() {
    local -a ports=()
    local p cfg

    if command -v ss >/dev/null 2>&1; then
        while IFS= read -r p; do
            [[ "$p" =~ ^[0-9]+$ ]] && ports+=("$p")
        done < <(ss -tlpn 2>/dev/null | awk '/"sshd"/ {print $4}' | awk -F: '{print $NF}' | sort -u)
    fi

    if command -v systemctl >/dev/null 2>&1; then
        while read -r p; do
            [[ "$p" =~ ^[0-9]+$ ]] && ports+=("$p")
        done < <(systemctl show -p Listen --value ssh.socket 2>/dev/null |
            awk '{for(i=1;i<=NF;i++){sub(/^.*:/,"",$i); if($i~/^[0-9]+$/)print $i}}')
    fi
    for cfg in "$SSHD_CONFIG_PATH" "$SSHD_CONFIG_D_DIR"/*.conf; do
        [[ -r "$cfg" ]] || continue
        while IFS= read -r p; do
            [[ "$p" =~ ^[0-9]+$ ]] && ports+=("$p")
        done < <(awk 'tolower($1)=="port" && $2 ~ /^[0-9]+$/ {print $2}' "$cfg" 2>/dev/null || true)
    done

    if (( ${#ports[@]} == 0 )); then
        echo "22"
        return 0
    fi
    printf '%s\n' "${ports[@]}" | sort -un
}

has_active_ipv6_ssh_session() {
    local client="${SSH_CONNECTION:-${SSH_CLIENT:-}}" sessions ports
    client=${client%% *}
    if [[ "$client" == *:* && "${client,,}" != ::ffff:* ]]; then return 0; fi
    sessions=$(ss -tnpH state established 2>/dev/null) ||
        sessions=$(ss -tnH state established 2>/dev/null) || return 2
    ports=$(get_sshd_listen_ports) || return 2
    local line local_addr peer port
    while read -r line; do
        [[ -n "$line" ]] || continue
        read -r _ _ local_addr peer _ <<< "$line"
        [[ "$local_addr" == *:* && "$peer" == *:* ]] || return 2
        [[ "$peer" == *:*:* && "${peer,,}" != *::ffff:* ]] || continue
        port="${local_addr##*:}"
        if [[ "$line" == *'"sshd"'* || "$line" == *'"sshd-session"'* ]] ||
            grep -Fxq "$port" <<< "$ports"; then
            return 0
        fi
        # 没有进程信息且端口不明，不能证明是非 SSH 连接。
        [[ "$line" == *'users:('* ]] || return 2
    done <<< "$sessions"
    return 1
}

# 从 stdin 写入，在同一文件系统上原子替换。
atomic_write() (
    local file=$1 tmp
    safe_file_path "$file" || { log_error "路径不安全：$file" >&2; return 1; }
    tmp=$(mktemp "$file.tmp.XXXXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    if [[ -f "$file" ]]; then cp -p -- "$file" "$tmp" || return 1; fi
    cat >"$tmp" && mv -fT -- "$tmp" "$file"
)

ipv6_snapshot() {
    local path dev val key found=0
    echo '# bbr-v3-pro IPv6 snapshot v2'
    for path in "$IPV6_CONF_DIR"/*/disable_ipv6; do
        [[ -f "$path" ]] || return 1
        dev=${path%/*}; dev=${dev##*/}
        [[ "$dev" != all ]] || continue
        [[ "$dev" =~ ^[a-zA-Z0-9_.:-]+$ ]] || return 1
        key="net/ipv6/conf/$dev/disable_ipv6"
        val=$(sysctl -n "$key") && [[ "$val" =~ ^[01]$ ]] || return 1
        printf '%s=%s\n' "$key" "$val"
        [[ "$dev" != default ]] || found=1
    done
    (( found ))
}

ipv6_snapshot_valid() {
    awk -F= '
        NR==1 {if ($0!="# bbr-v3-pro IPv6 snapshot v2") exit 1; next}
        NF!=2 || $1!~/^net\/ipv6\/conf\/[a-zA-Z0-9_.:-]+\/disable_ipv6$/ ||
        $1~/\/(all|\.|\.\.)\// || $2!~/^[01]$/ || seen[$1]++ {exit 1}
        END {if (!seen["net/ipv6/conf/default/disable_ipv6"] || !seen["net/ipv6/conf/lo/disable_ipv6"]) exit 1}'
}

ipv6_rules() {
    awk -F= 'BEGIN{print "# Managed by bbr-v3-pro: disable IPv6"} /^net\// && !/\/lo\// {print $1 "=1"}'
}

# 只回放白名单键，斜线分隔符保留 VLAN 名中的点。
ipv6_apply() {
    local data=$1 mode=$2 key val dev fail=0 got
    while IFS='=' read -r key val; do
        [[ "$key" == '# '* || -z "$key" ]] && continue
        [[ "$key" =~ ^net/ipv6/conf/([a-zA-Z0-9_.:-]+)/disable_ipv6$ && "$val" =~ ^[01]$ ]] || return 1
        dev=${key%/*}; dev=${dev##*/}
        [[ "$dev" != all && "$dev" != . && "$dev" != .. ]] || return 1
        if [[ ! -f "$IPV6_CONF_DIR/$dev/disable_ipv6" ]]; then
            log_error "接口 $dev 不存在，保留快照。"; fail=1; continue
        fi
        got=$(sysctl -n "$key") || { fail=1; continue; }
        if [[ "$dev" == lo ]]; then
            [[ "$got" == "$val" ]] || { log_error "lo 状态已变化，请核对。"; fail=1; }
            continue
        fi
        [[ "$mode" != disable ]] || val=1
        if [[ "$got" != "$val" ]]; then sysctl_apply_verify "$key" "$val" || fail=1; fi
    done <<< "$data"
    return "$fail"
}

# systemd-networkd 可能在 systemd-sysctl 之后重新启用链路本地 IPv6。
# 只为固定的系统配置生成服务，绝不把调用者传入的文件路径写进 unit。
ipv6_boot_rule() {
    local mode=$1 unit=bbr-v3-pro-ipv6.service path body
    path="/etc/systemd/system/$unit"
    [[ "$IPV6_SYSCTL_CONF" == /etc/sysctl.d/99-bbr-v3-pro-ipv6.conf &&
       "$IPV6_BACKUP_STATE" == /var/lib/bbr-v3-pro/ipv6-before-disable && -d /run/systemd/system ]] || return 0
    safe_file_path "$path" || return 1
    body=$(cat <<'UNIT'
# Managed by bbr-v3-pro
[Unit]
Description=Reapply per-interface IPv6 settings after network setup
Wants=network-online.target
After=network-online.target
ConditionPathExists=/etc/sysctl.d/99-bbr-v3-pro-ipv6.conf
ConditionPathExists=/var/lib/bbr-v3-pro/ipv6-before-disable

[Service]
Type=oneshot
ExecCondition=/bin/sh -c 'peers=$$(/usr/bin/ss -6tnH state established) || exit 1; test -z "$$peers"'
ExecStart=/usr/sbin/sysctl -p /etc/sysctl.d/99-bbr-v3-pro-ipv6.conf

[Install]
WantedBy=multi-user.target
UNIT
    )
    if [[ -e "$path" && "$(cat "$path")" != "$body" ]]; then
        log_error "$path 包含外部修改，未覆盖。"; return 1
    fi
    if [[ "$mode" == remove ]]; then
        [[ -f "$path" ]] || return 0
        systemctl disable --now "$unit" && rm -- "$path" && systemctl daemon-reload
    else
        systemctl is-active --quiet systemd-networkd || return 0
        if [[ ! -e "$path" ]]; then
            atomic_write "$path" <<< "$body" && chmod 644 "$path" || return 1
        fi
        systemctl daemon-reload && systemctl enable "$unit"
    fi
}

disable_ipv6() (
    local rc=0 before rules previous=""
    has_active_ipv6_ssh_session || rc=$?
    case "$rc" in
        0) log_error "检测到 IPv6 SSH 会话，拒绝禁用。"; return 1 ;;
        1) ;;
        *) log_error "无法可靠判断 SSH 会话，拒绝禁用。"; return 1 ;;
    esac
    [[ ! -f /etc/hy2-port-hop.conf ]] || log_warn "禁用 IPv6 会影响 Hy2 客户端。"
    safe_file_path "$IPV6_BACKUP_STATE" && safe_file_path "$IPV6_SYSCTL_CONF" || return 1
    if [[ -e "$IPV6_SYSCTL_CONF" ]]; then
        previous=$(cat "$IPV6_SYSCTL_CONF") || return 1
        [[ "$previous" == '# Managed by bbr-v3-pro: disable IPv6'* ]] || return 1
    fi
    before=$(ipv6_snapshot) || { log_error "读取 IPv6 状态失败。"; return 1; }
    ipv6_snapshot_valid <<< "$before" || return 1
    rules=$(ipv6_rules <<< "$before") || return 1
    if [[ -n "$previous" && "$previous" != "$rules" ]]; then
        log_error "接口或配置发生变化，已保留 $IPV6_SYSCTL_CONF，请先核对快照。"; return 1
    fi
    if [[ -e "$IPV6_BACKUP_STATE" ]]; then
        ipv6_snapshot_valid < "$IPV6_BACKUP_STATE" || {
            log_error "存在旧版或不完整的快照，请先核对 $IPV6_BACKUP_STATE"; return 1; }
        diff -q <(cut -d= -f1 "$IPV6_BACKUP_STATE") <(cut -d= -f1 <<< "$before") >/dev/null ||
            { log_error "接口列表变化，请先恢复或检查原快照。"; return 1; }
    else
        [[ ! -e "$IPV6_SYSCTL_CONF" ]] || { log_error "已有 IPv6 配置但缺失快照。"; return 1; }
        mkdir -p "$(dirname "$IPV6_BACKUP_STATE")" || return 1
        atomic_write "$IPV6_BACKUP_STATE" <<< "$before" || return 1
    fi
    sysctl_reset_counters
    trap 'if [[ -n "$previous" ]]; then atomic_write "$IPV6_SYSCTL_CONF" <<< "$previous"
          else ipv6_boot_rule remove; rm -f -- "$IPV6_SYSCTL_CONF"; fi
          ipv6_apply "$before" restore; exit 130' INT TERM HUP
    if ! ipv6_apply "$before" disable || ! atomic_write "$IPV6_SYSCTL_CONF" <<< "$rules"; then
        ipv6_apply "$before" restore || log_error "部分接口无法回滚，请检查 $IPV6_BACKUP_STATE"
        return 1
    fi
    if ! ipv6_boot_rule install; then
        if [[ -n "$previous" ]]; then atomic_write "$IPV6_SYSCTL_CONF" <<< "$previous"
        else ipv6_boot_rule remove || log_warn "请检查 bbr-v3-pro-ipv6.service"; rm -f -- "$IPV6_SYSCTL_CONF"; fi
        ipv6_apply "$before" restore || log_error "网络恢复不完整，请检查快照。"
        log_error "无法配置开机加载，请检查 systemd 和 IPv6 备份。"
        return 1
    fi
    trap - INT TERM HUP
    log_success "IPv6 目标接口已禁用，保留 lo。快照：$IPV6_BACKUP_STATE"
)

restore_ipv6() {
    local data
    safe_file_path "$IPV6_BACKUP_STATE" && safe_file_path "$IPV6_SYSCTL_CONF" || return 1
    [[ -e "$IPV6_BACKUP_STATE" || -e "$IPV6_SYSCTL_CONF" ]] || return 0
    data=$(cat "$IPV6_BACKUP_STATE") || return 1
    if ! ipv6_snapshot_valid <<< "$data"; then
        log_error "旧快照或快照不完整，无法推断各接口原值。请从控制台逐接口恢复，已保留 $IPV6_BACKUP_STATE"
        return 1
    fi
    if [[ -e "$IPV6_SYSCTL_CONF" && "$(cat "$IPV6_SYSCTL_CONF")" != "$(ipv6_rules <<< "$data")" ]]; then
        log_error "配置与快照不匹配，请核对 $IPV6_SYSCTL_CONF 和 $IPV6_BACKUP_STATE"; return 1
    fi
    ipv6_boot_rule remove || return 1
    if [[ -e "$IPV6_SYSCTL_CONF" ]]; then
        rm -f -- "$IPV6_SYSCTL_CONF" || return 1
    fi
    sysctl_reset_counters
    ipv6_apply "$data" restore || return 1
    ip -6 addr show && ip -6 route show || return 1
    rm -f -- "$IPV6_BACKUP_STATE" || return 1
    log_success "各接口 IPv6 开关已恢复，请核对地址、路由和服务连通性。"
}

# ==============================================================================
#  原子化安全内核安装逻辑 (防砖架构 + 吸收自 Actions-bbr-v3 的多重校验)
# ==============================================================================
version_ge() {
    local current="$1"
    local required="$2"
    [[ "$(printf '%s\n' "$required" "$current" | sort -V | head -n 1)" == "$required" ]]
}

debian_version_from_codename() {
    case "${1:-}" in
        bookworm) echo "12" ;;
        trixie) echo "13" ;;
        forky) echo "14" ;;
        sid|unstable) echo "999" ;;
        *) return 1 ;;
    esac
}

assert_supported_kernel_install_system() {
    if [[ ! -r /etc/os-release ]]; then
        log_error "无法识别当前系统版本，已拒绝安装主线内核。"
        return 1
    fi
    local os_id="" os_version="" os_codename="" os_name="" min_version="" distro_name=""
    # shellcheck disable=SC1091
    . /etc/os-release
    os_id="${ID:-}"
    os_version="${VERSION_ID:-}"
    os_codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
    os_name="${PRETTY_NAME:-${NAME:-未知系统}}"

    case "$os_id" in
        ubuntu)
            min_version="22.04"
            distro_name="Ubuntu"
            ;;
        debian)
            min_version="12"
            distro_name="Debian"
            if [[ -z "$os_version" ]]; then
                os_version="$(debian_version_from_codename "$os_codename" || true)"
            fi
            ;;
        *)
            log_error "当前系统为 $os_name，不在主线内核安装白名单内。"
            log_warn "最低要求支持: Ubuntu 22.04+ / Debian 12+，以避免旧系统引导链路导致 kernel panic。"
            return 1
            ;;
    esac

    if [[ -z "$os_version" ]] || ! version_ge "$os_version" "$min_version"; then
        log_error "当前系统版本过旧: $os_name。已拒绝安装主线内核。"
        log_warn "最低要求: ${distro_name} ${min_version}+。请先升级系统后再运行。"
        return 1
    fi
    return 0
}

gh_api_get() {
    local url="$1"
    if [[ -n "$GITHUB_API_TOKEN" ]]; then
        curl -fsSL -H "Authorization: Bearer $GITHUB_API_TOKEN" -H "Accept: application/vnd.github+json" "$url"
    else
        curl -fsSL "$url"
    fi
}

check_release_api_response() {
    local response="${1:-}"
    local repo="${2:-$GITHUB_REPO}"
    if [[ -z "$response" ]]; then
        log_error "访问 GitHub Releases API 失败（返回为空），请检查网络或代理设置。"
        return 1
    fi
    local api_msg
    api_msg="$(echo "$response" | jq -r 'if type=="object" and has("message") then .message else "" end' 2>/dev/null || true)"
    if [[ -n "$api_msg" ]]; then
        log_error "GitHub API 返回错误 ($repo): $api_msg"
        if [[ "$api_msg" == *"rate limit"* ]]; then
            log_info "提示: 可通过 export GITHUB_TOKEN=你的令牌 避免匿名 API 限流。"
        fi
        return 1
    fi
    return 0
}

is_hyperv_system() {
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        local virt
        virt="$(systemd-detect-virt 2>/dev/null || true)"
        [[ "$virt" == "microsoft" ]] && return 0
    fi
    if [[ -d "$VMBUS_DIR" ]]; then
        return 0
    fi
    local dmi_file
    for dmi_file in "${DMI_ID_DIR}/sys_vendor" "${DMI_ID_DIR}/chassis_vendor" "${DMI_ID_DIR}/board_vendor"; do
        [[ -f "$dmi_file" && -r "$dmi_file" ]] || continue
        if grep -qiE 'Microsoft Corporation|Hyper-V' "$dmi_file" 2>/dev/null; then
            return 0
        fi
    done
    if [[ -f "${DMI_ID_DIR}/product_name" && -r "${DMI_ID_DIR}/product_name" ]]; then
        if grep -qiE 'Hyper-V' "${DMI_ID_DIR}/product_name" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

is_secure_boot_enabled() {
    if command -v mokutil >/dev/null 2>&1; then
        if mokutil --sb-state 2>/dev/null | grep -qi 'SecureBoot enabled'; then
            return 0
        fi
    fi
    local sb_var sb_val
    for sb_var in "${EFIVARS_DIR}"/SecureBoot-*; do
        [[ -f "$sb_var" && -r "$sb_var" ]] || continue
        sb_val="$(tail -c 1 "$sb_var" 2>/dev/null | od -An -tu1 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "$sb_val" == "1" ]]; then
            return 0
        fi
    done
    return 1
}

assert_secure_boot_disabled() {
    if is_secure_boot_enabled; then
        if [[ "${ALLOW_SECURE_BOOT:-0}" == "1" ]]; then
            log_warn "检测到系统已开启 UEFI Secure Boot，但已指定 --allow-secure-boot，继续安装（未签名内核重启可能无法启动）。"
            return 0
        fi
        log_error "检测到系统已开启 UEFI Secure Boot（如 Azure Trusted Launch / GCP Shielded VM）。"
        log_error "本项目自建内核未做 Shim/MOK 签名，直接安装重启将因 bad shim signature 失联，已拒绝执行。"
        log_info "请先在云控制台关闭 Secure Boot，或自行完成 MOK 签名后通过 --allow-secure-boot 覆盖。"
        return 1
    fi
    return 0
}

assert_boot_disk_space() {
    local work_parent="${1:-/tmp}"
    local min_boot_mb="${BBR_MIN_BOOT_MB:-150}"
    local min_work_mb="${BBR_MIN_WORKDIR_MB:-300}"
    min_boot_mb=$(decimal_value "$min_boot_mb" 1 2147483647) || min_boot_mb=150
    min_work_mb=$(decimal_value "$min_work_mb" 1 2147483647) || min_work_mb=300

    local boot_avail_kb work_avail_kb
    if [[ -d "$BOOT_DIR" ]]; then
        boot_avail_kb="$(df -Pk "$BOOT_DIR" 2>/dev/null | awk 'NR==2 {print $4}')"
        if [[ "$boot_avail_kb" =~ ^[0-9]+$ ]] && (( boot_avail_kb < min_boot_mb * 1024 )); then
            log_error "${BOOT_DIR} 可用空间不足：当前仅 $((boot_avail_kb / 1024)) MB，至少需要 ${min_boot_mb} MB。"
            log_info "请先执行 $SUDO apt-get autoremove --purge 清理旧内核释放空间后重试。"
            return 1
        fi
    fi

    if [[ -d "$work_parent" ]]; then
        work_avail_kb="$(df -Pk "$work_parent" 2>/dev/null | awk 'NR==2 {print $4}')"
        if [[ "$work_avail_kb" =~ ^[0-9]+$ ]] && (( work_avail_kb < min_work_mb * 1024 )); then
            log_error "下载目录所在分区 (${work_parent}) 可用空间不足：当前仅 $((work_avail_kb / 1024)) MB，至少需要 ${min_work_mb} MB。"
            log_info "请清理磁盘或执行 $SUDO apt-get autoremove --purge 后重试。"
            return 1
        fi
    fi
    return 0
}

assert_compatible_dkms() {
    local target_tag="${1:-}"
    local cfg_file="${2:-}"
    [[ -d "$DKMS_LIB_DIR" ]] || return 0

    local has_dkms=0 dkms_conf pkg_name pkg_ver
    for dkms_conf in "$DKMS_LIB_DIR"/*/*/source/dkms.conf; do
        [[ -r "$dkms_conf" ]] || continue
        has_dkms=1
        if [[ "$target_tag" =~ -(7|[89])\. ]]; then
            pkg_name="$(awk -F= '/^PACKAGE_NAME=/ {gsub(/["'\'']/, "", $2); print $2; exit}' "$dkms_conf" 2>/dev/null || true)"
            pkg_ver="$(awk -F= '/^PACKAGE_VERSION=/ {gsub(/["'\'']/, "", $2); print $2; exit}' "$dkms_conf" 2>/dev/null || true)"
            if grep -Eq 'BUILD_EXCLUSIVE_KERNEL="\^([0-5]|6)\.' "$dkms_conf" 2>/dev/null; then
                log_warn "检测到本地 DKMS 模块 ${pkg_name:-未知}/${pkg_ver:-未知} 限制了旧内核正则 ($dkms_conf)，在 7.x 内核下可能跳过编译。"
            fi
        fi
    done

    # 若检测到已登记 DKMS 模块且目标内核由更高主版本 GCC 编译，提前提示编译器/glibc 兼容风险
    if (( has_dkms )) && [[ -n "$cfg_file" && -r "$cfg_file" ]] && command -v gcc >/dev/null 2>&1; then
        local kern_gcc_ver kern_gcc_major host_gcc_major
        kern_gcc_ver="$(awk -F= '/^CONFIG_GCC_VERSION=/ {print $2; exit}' "$cfg_file" 2>/dev/null || true)"
        host_gcc_major="$(gcc -dumpversion 2>/dev/null | cut -d. -f1 || true)"
        if [[ "$kern_gcc_ver" =~ ^[0-9]+$ && "$host_gcc_major" =~ ^[0-9]+$ ]]; then
            kern_gcc_major=$(( kern_gcc_ver / 10000 ))
            if (( host_gcc_major < kern_gcc_major )); then
                log_warn "检测到本机已登记第三方 DKMS 模块，且本机 GCC ${host_gcc_major} 低于目标内核构建器 GCC ${kern_gcc_major}；第三方 DKMS 模块可能因编译器或 glibc 差异编译失败（树内模块如 WireGuard 不受影响）。"
            fi
        fi
    fi
    return 0
}

extract_headers_config() {
    local headers_deb="$1"
    local out_cfg="$2"
    local cfg_member
    cfg_member="$(set +o pipefail; dpkg-deb --fsys-tarfile "$headers_deb" 2>/dev/null | tar -tf - 2>/dev/null | grep -E '^\./usr/src/linux-headers-[^/]+/\.config$' | head -n 1 || true)"
    [[ -n "$cfg_member" ]] || return 1
    ( set +o pipefail; dpkg-deb --fsys-tarfile "$headers_deb" 2>/dev/null | tar -xOf - "$cfg_member" > "$out_cfg" 2>/dev/null ) || return 1
    [[ -s "$out_cfg" ]]
}

assert_cloud_kernel_config() {
    local cfg_file="$1"
    [[ -r "$cfg_file" ]] || return 0

    if is_hyperv_system; then
        local sym
        for sym in CONFIG_HYPERV CONFIG_HYPERV_NET CONFIG_HYPERV_STORAGE; do
            if ! grep -Eq "^${sym}=[ym]$" "$cfg_file" 2>/dev/null; then
                log_error "当前运行于 Hyper-V / Azure 环境，但目标内核配置缺失关键驱动 ${sym}，已拒绝安装以防失联。"
                return 1
            fi
        done
    fi
    return 0
}

validate_kernel_packages() {
    local workdir="$1"
    local -a image_debs=()
    local -a header_debs=()
    local deb

    for deb in "$workdir"/linux-*.deb; do
        [[ -f "$deb" ]] || continue
        if ! dpkg-deb -I "$deb" >/dev/null 2>&1; then
            log_error "安装包损坏或 dpkg 无法读取: $deb"
            return 1
        fi
        case "$(basename "$deb")" in
            linux-image-*) image_debs+=("$deb") ;;
            linux-headers-*) header_debs+=("$deb") ;;
        esac
    done

    if (( ${#image_debs[@]} != 1 )); then
        log_error "安装包校验失败：期望恰好 1 个 linux-image-*.deb，实际找到 ${#image_debs[@]} 个。"
        return 1
    fi
    if (( ${#header_debs[@]} != 1 )); then
        log_error "安装包校验失败：期望恰好 1 个 linux-headers-*.deb，实际找到 ${#header_debs[@]} 个。"
        return 1
    fi

    local img_ver hdr_ver
    img_ver="$(dpkg-deb -f "${image_debs[0]}" Version 2>/dev/null || true)"
    hdr_ver="$(dpkg-deb -f "${header_debs[0]}" Version 2>/dev/null || true)"
    if [[ -z "$img_ver" || "$img_ver" != "$hdr_ver" ]]; then
        log_error "linux-image (${img_ver:-未知}) 与 linux-headers (${hdr_ver:-未知}) 版本不一致，拒绝安装。"
        return 1
    fi

    local extracted_cfg="$workdir/extracted.config"
    if extract_headers_config "${header_debs[0]}" "$extracted_cfg"; then
        assert_cloud_kernel_config "$extracted_cfg" || return 1
        assert_compatible_dkms "${2:-}" "$extracted_cfg" || return 1
    else
        local ext_cfg
        for ext_cfg in "$workdir"/*.config; do
            if [[ -f "$ext_cfg" ]]; then
                assert_cloud_kernel_config "$ext_cfg" || return 1
                assert_compatible_dkms "${2:-}" "$ext_cfg" || return 1
            fi
        done
    fi
    return 0
}

list_fallback_kernels() {
    dpkg -l 2>/dev/null \
        | awk '/^[ih]i/ && $2 ~ /^linux-image-(unsigned-)?[0-9]/ && ($2 !~ /bbrv3/ && $2 !~ /joeyblog/) {print $2}' \
        | tr '\n' ' '
}

is_pkg_installed() {
    local pkg="${1:-}"
    [[ -n "$pkg" ]] || return 1
    local status
    status="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)"
    [[ "$status" == "install ok installed" ]]
}

boot_mounted() {
    [[ -d "$BOOT_DIR" ]] || return 1
    if [[ -r "$FSTAB_PATH" ]] && awk '$1!~/^#/ && $2=="/boot" {found=1} END{exit !found}' "$FSTAB_PATH"; then
        mountpoint -q "$BOOT_DIR" || { log_error "/boot 未挂载。"; return 1; }
    fi
}

boot_pair_ready() {
    local rel=$1 menu=${2:-$GRUB_CFG_PATH}
    [[ -s "$BOOT_DIR/vmlinuz-$rel" && -s "$BOOT_DIR/initrd.img-$rel" && -s "$menu" ]] || return 1
    awk -v rel="$rel" '
        $1=="menuentry" {linux_ok=0}
        $1=="linux" || $1=="linuxefi" {
            sub(/^.*\//,"",$2); linux_ok=($2=="vmlinuz-"rel)
        }
        linux_ok && ($1=="initrd" || $1=="initrdefi") {
            for(i=2;i<=NF;i++){sub(/^.*\//,"",$i); if($i=="initrd.img-"rel) found=1}
        }
        END {exit !found}' "$menu"
}

fallback_release() {
    local pkg rel
    boot_mounted || return 1
    for pkg in $(list_fallback_kernels); do
        rel=${pkg#linux-image-}; rel=${rel#unsigned-}; rel=${rel%%:*}
        [[ -z "${2:-}" || "$rel" == "$2" ]] || continue
        if boot_pair_ready "$rel" "${1:-$GRUB_CFG_PATH}"; then
            echo "$rel"; return 0
        fi
    done
    return 1
}

# 校验整个集合后才调用 apt，包含依赖解析产生的附带删除。
purge_checked() {
    local running pkg name rel state plan action extra allowed=" " fallback inventory
    running=$(uname -r) && [[ -n "$running" && $# -gt 0 ]] || return 1
    fallback=$(fallback_release) || { log_error "未找到包、镜像、initrd 与 GRUB 项均匹配的备用内核。"; return 1; }
    for pkg; do
        name=${pkg%%:*}
        [[ "$name" =~ ^linux-(image|headers)-(unsigned-)?([0-9][A-Za-z0-9.+_-]*)$ ]] || return 1
        rel=${BASH_REMATCH[3]}
        [[ "$rel" == *bbrv3* || "$rel" == *joeyblog* ]] || return 1
        if [[ "$running" == "$rel" ]]; then
            log_error "拒绝清除运行中的 $running，请先从发行版内核启动。"; return 1
        fi
        state=$(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg") || return 1
        [[ "$state" == i* ]] || { log_error "$pkg 已锁定或状态不明，停止清除。"; return 1; }
        allowed+="$name "
    done
    plan=$(LC_ALL=C apt-get -s purge "$@") || return 1
    while read -r action extra _; do
        case "$action" in
            Remv|Purg) [[ "$allowed" == *" ${extra%%:*} "* ]] || {
                log_error "APT 计划额外清除 $extra，已停止。"; return 1; } ;;
        esac
    done <<< "$plan"
    grep -Eq '^(Remv|Purg) ' <<< "$plan" || return 1
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 purge -y "$@" || return 2
    inventory=$(kernel_package_inventory) || return 2
    for pkg; do
        awk -v pkg="${pkg%%:*}" '$1==pkg && substr($3,2,1)!="n" {exit 1}' <<< "$inventory" || return 2
    done
    [[ -s "$BOOT_DIR/vmlinuz-$fallback" && -s "$BOOT_DIR/initrd.img-$fallback" ]] || return 2
}

# 查完整数据库以区分已清除和查询失败。没有 headers 包的云镜像也能正常备份。
kernel_package_inventory() (
    set -o pipefail
    dpkg-query -W -f='${Package} ${Version} ${db:Status-Abbrev}\n' |
        awk '/^linux-(image|headers)-/ {print; if ($1~/^linux-image-/ && substr($3,2,1)=="i") found=1}
             END {exit !found}'
)

backup_bootloader_state() {
    local dir=$BOOTLOADER_BACKUP_DIR stage src dst
    boot_mounted && safe_file_path "$GRUB_CFG_PATH" && safe_file_path "$GRUB_DEFAULT_PATH" || return 1
    [[ -s "$GRUB_CFG_PATH" && ! -L "$dir" ]] || { log_error "缺少可核验的 GRUB 配置或备份路径不安全。"; return 1; }
    mkdir -p "$(dirname "$dir")" || return 1
    stage=$(mktemp -d "$dir.new.XXXXXXXX") || return 1
    uname -r > "$stage/running" && [[ -s "$stage/running" ]] || return 1
    kernel_package_inventory > "$stage/packages" || return 1
    for src in "$GRUB_CFG_PATH" "$GRUB_DEFAULT_PATH"; do
        dst=grub.cfg
        [[ "$src" != "$GRUB_DEFAULT_PATH" ]] || dst=default_grub
        if [[ -f "$src" ]]; then
            cp -p "$src" "$stage/$dst" && cmp -s "$src" "$stage/$dst" || return 1
        else
            : > "$stage/$dst.absent" || return 1
        fi
    done
    if [[ -e "$dir" ]]; then mv -T "$dir" "$stage.previous" || return 1; fi
    if ! mv -T "$stage" "$dir"; then
        if [[ -d "$stage.previous" ]]; then mv -T "$stage.previous" "$dir" || log_error "上次备份保留在 $stage.previous"; fi
        return 1
    fi
    log_info "引导与软件包快照：$dir"
}

restore_bootloader_state() {
    local regenerate=${1:-0} dir=$BOOTLOADER_BACKUP_DIR
    [[ -s "$dir/grub.cfg" ]] && boot_mounted || return 1
    if [[ -f "$dir/default_grub" ]]; then
        atomic_write "$GRUB_DEFAULT_PATH" < "$dir/default_grub" && cmp -s "$dir/default_grub" "$GRUB_DEFAULT_PATH" || return 1
    elif [[ ! -f "$dir/default_grub.absent" ]]; then return 1
    fi
    if (( regenerate )); then
        if command -v update-grub >/dev/null && update-grub && fallback_release >/dev/null; then return 0; fi
        log_warn "生成菜单失败，检查备份是否仍与磁盘匹配。"
    fi
    fallback_release "$dir/grub.cfg" >/dev/null || return 1
    atomic_write "$GRUB_CFG_PATH" < "$dir/grub.cfg" &&
        cmp -s "$dir/grub.cfg" "$GRUB_CFG_PATH" && fallback_release >/dev/null
}

safe_rollback_kernel_install() {
    local target=$1 pkg rc=1
    local -a added=()
    shift
    log_warn "安装失败，运行内核 $(uname -r)，目标 $target。禁止重启，备份位于 $BOOTLOADER_BACKUP_DIR"
    [[ -s "$BOOTLOADER_BACKUP_DIR/packages" ]] || return 1
    for pkg; do
        [[ -n "$pkg" ]] || continue
        if ! awk -v p="$pkg" '$1==p {found=1} END{exit !found}' "$BOOTLOADER_BACKUP_DIR/packages" &&
            dpkg-query -W "$pkg" >/dev/null 2>&1; then added+=("$pkg"); fi
    done
    if (( ${#added[@]} )); then
        rc=0; purge_checked "${added[@]}" || rc=$?
    fi
    if (( rc == 2 )); then
        log_error "清除未完整完成，请从控制台核对 dpkg --audit 和 /boot，保留现场。"; return 1
    fi
    if ! restore_bootloader_state "$((rc == 0))"; then
        log_error "引导恢复失败，请在救援控制台检查 $GRUB_CFG_PATH 和备用内核。"; return 1
    fi
    log_info "备用引导项已核验，请在重启前核对软件包状态。"
}

assert_kernel_boot_ready() {
    local krel="$1"
    [[ -n "$krel" ]] || return 0

    if [[ ! -s "${BOOT_DIR}/vmlinuz-${krel}" ]]; then
        log_error "安装后自检失败：未找到或内核映像为空 ${BOOT_DIR}/vmlinuz-${krel}"
        return 1
    fi
    if [[ ! -s "${BOOT_DIR}/initrd.img-${krel}" ]]; then
        log_error "安装后自检失败：未找到或 initramfs 映像为空 ${BOOT_DIR}/initrd.img-${krel}"
        return 1
    fi
    if [[ -f "$GRUB_CFG_PATH" ]]; then
        if ! boot_pair_ready "$krel"; then
            log_error "安装后自检失败：${GRUB_CFG_PATH} 中未包含新内核 ${krel} 的引导项。"
            return 1
        fi
    else
        log_error "缺少 $GRUB_CFG_PATH，无法核对引导。"; return 1
    fi

    # Hyper-V / Azure 虚拟机额外检查：若 storvsc/netvsc 编译为模块 (=m)，必须已打入 initrd.img
    if is_hyperv_system && command -v lsinitramfs >/dev/null 2>&1 && [[ -r "${BOOT_DIR}/config-${krel}" ]]; then
        local initrd_files
        initrd_files="$(lsinitramfs "${BOOT_DIR}/initrd.img-${krel}" 2>/dev/null || true)"
        if grep -q '^CONFIG_HYPERV_STORAGE=m$' "${BOOT_DIR}/config-${krel}" 2>/dev/null; then
            if ! echo "$initrd_files" | grep -qE 'hv_storvsc\.ko'; then
                log_error "Hyper-V 启动自检失败：${BOOT_DIR}/initrd.img-${krel} 缺少 hv_storvsc 存储驱动模块！"
                return 1
            fi
        fi
        if grep -q '^CONFIG_HYPERV_NET=m$' "${BOOT_DIR}/config-${krel}" 2>/dev/null; then
            if ! echo "$initrd_files" | grep -qE 'hv_netvsc\.ko'; then
                log_error "Hyper-V 启动自检失败：${BOOT_DIR}/initrd.img-${krel} 缺少 hv_netvsc 网卡驱动模块！"
                return 1
            fi
        fi
    fi
    return 0
}

# ==============================================================================
#  下载内核产物（含 SHA256 完整性校验）
#  默认采用 fail-closed 策略：缺少 SHA256SUMS 或条目缺失时拒绝安装，
#  除非显式传入 --allow-unverified 或设置 BBR_ALLOW_UNVERIFIED=1。
# ==============================================================================
fetch_kernel_assets() {
    local asset_urls="$1"
    local workdir="$2"
    local url base name want got
    local -a debs=()

    for url in $asset_urls; do
        base="${url##*/}"

        # 明确排除 linux-libc-dev：它是用户态开发头文件，不属于内核本体。
        # 主线内核版本（如 7.2.8）的 libc-dev 会与发行版自带的 libc6-dev
        # 产生版本冲突，导致后续 apt-get upgrade 报依赖损坏并锁死。
        # 内核镜像/头文件的编译并不需要安装这个包。
        if [[ "$base" == linux-libc-dev* ]]; then
            log_info "跳过 $base（用户态开发头文件，会与发行版 libc6-dev 冲突，内核安装不需要）"
            continue
        fi

        log_info "正在下载: $base"
        if ! wget -q --show-progress "$url" -P "$workdir"; then
            log_error "下载失败: $url"
            return 1
        fi
        [[ "$base" == linux-*.deb ]] && debs+=("$base")
    done

    if (( ${#debs[@]} == 0 )); then
        log_error "下载完成，但未取得任何 linux-*.deb 文件。"
        return 1
    fi

    if [[ ! -f "$workdir/SHA256SUMS" ]]; then
        if [[ "${ALLOW_UNVERIFIED:-0}" == "1" ]]; then
            log_warn "该 Release 未提供 SHA256SUMS；已指定 --allow-unverified，跳过完整性校验继续安装。"
            return 0
        fi
        log_error "该 Release 未提供 SHA256SUMS，默认拒绝安装未校验内核包。"
        log_info "如确认信任该历史 Release，请显式传入 --allow-unverified 或设置 BBR_ALLOW_UNVERIFIED=1 后重试。"
        return 1
    fi

    for name in "${debs[@]}"; do
        want=$(awk -v f="$name" '$2 == f || $2 == "*"f {print $1; exit}' "$workdir/SHA256SUMS" 2>/dev/null || true)
        if [[ -z "$want" ]]; then
            if [[ "${ALLOW_UNVERIFIED:-0}" == "1" ]]; then
                log_warn "SHA256SUMS 中未找到 $name 的校验值；已指定 --allow-unverified，跳过该校验。"
                continue
            fi
            log_error "SHA256SUMS 中未找到 $name 的校验值，已中止安装。"
            log_info "如确认信任该包，请显式传入 --allow-unverified 或设置 BBR_ALLOW_UNVERIFIED=1。"
            return 1
        fi
        got=$(sha256sum "$workdir/$name" 2>/dev/null | awk '{print $1}')
        if [[ "$want" != "$got" ]]; then
            log_error "校验和不匹配，安装包可能已损坏或被篡改，已中止: $name"
            log_error "  期望: $want"
            log_error "  实际: $got"
            return 1
        fi
        log_success "SHA256 校验通过: $name"
    done
    return 0
}

select_release_tag_from_json() {
    local release_data="$1"
    local arch_filter="$2"
    local req_ver="${3:-}"

    if [[ -n "$req_ver" ]]; then
        local norm_ver="$req_ver"
        [[ "$norm_ver" =~ ^[0-9]+\.[0-9]+$ ]] && norm_ver="${norm_ver}.0"
        echo "$release_data" | jq -r --arg filter "$arch_filter" --arg v1 "$req_ver" --arg v2 "$norm_ver" '
          if type=="array" then
            map(
              select((.draft // false) == false and (.prerelease // false) == false)
              | select(
                  .tag_name == ($filter + "-" + $v1) or .tag_name == ($filter + "-" + $v2)
                )
            )
            | sort_by(.published_at // "")
            | .[-1].tag_name // ""
          else "" end
        ' 2>/dev/null || true
    else
        echo "$release_data" | jq -r --arg filter "$arch_filter" '
          if type=="array" then
            map(
              select((.draft // false) == false and (.prerelease // false) == false)
              | select(.tag_name | test("^" + $filter + "-[0-9]"; "i"))
              | select((.tag_name | test("-max$"; "i")) | not)
            )
            | sort_by(
                ((.tag_name | capture("^[A-Za-z0-9_]+-(?<maj>[0-9]+)\\.(?<min>[0-9]+)(?:\\.(?<pat>[0-9]+))?"))
                 | [(.maj | tonumber), (.min | tonumber), ((.pat // "0") | tonumber)]),
                (.published_at // "")
              )
            | .[-1].tag_name // ""
          else "" end
        ' 2>/dev/null || true
    fi
}

fetch_releases_json_for_repo() {
    local repo="$1"
    local arch_filter="$2"
    local req_ver="${3:-}"
    local resp=""

    # 指定版本号时优先直查 /releases/tags/<tag>，彻底避免分页截断
    if [[ -n "$req_ver" ]]; then
        local norm_ver="$req_ver"
        [[ "$norm_ver" =~ ^[0-9]+\.[0-9]+$ ]] && norm_ver="${norm_ver}.0"
        local cand tag_url
        for cand in "${arch_filter}-${req_ver}" "${arch_filter}-${norm_ver}"; do
            tag_url="https://api.github.com/repos/${repo}/releases/tags/${cand}"
            resp="$(gh_api_get "$tag_url" 2>/dev/null || true)"
            if [[ -n "$resp" ]] && echo "$resp" | jq -e 'type=="object" and (.tag_name // "") != "" and (.draft // false) == false and (.prerelease // false) == false' >/dev/null 2>&1; then
                printf '[%s]\n' "$resp"
                return 0
            fi
        done
    fi

    local list_url="https://api.github.com/repos/${repo}/releases?per_page=100"
    gh_api_get "$list_url" 2>/dev/null || true
}

install_bbrv3_kernel() {
    local requested_version="${1:-}"
    requested_version="${requested_version#v}"
    if [[ -n "$requested_version" ]] && ! [[ "$requested_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
        log_error "无效的内核版本号格式: $requested_version（示例: 7.3.1 或 7.3）"
        return 1
    fi

    assert_not_container_environment || return 1
    assert_supported_kernel_install_system || return 1
    assert_secure_boot_disabled || return 1
    command -v update-grub >/dev/null && boot_mounted || { log_error "无法确认 GRUB 和 /boot，停止安装。"; return 1; }
    assert_boot_disk_space "/tmp" || return 1

    local target_repo="${GITHUB_REPO}"
    if ! is_valid_github_repo "$target_repo"; then
        log_error "非法的仓库地址格式: $target_repo（期望 owner/repo）"
        return 1
    fi

    if [[ -n "$requested_version" ]]; then
        log_info "正在从 GitHub 获取 [$target_repo] 指定版本 ($requested_version) 的内核安装包..."
    else
        log_info "正在从 GitHub 获取 [$target_repo] 最新发布的内核版本..."
    fi

    local arch_filter="x86_64"
    [[ "$ARCH" == "aarch64" ]] && arch_filter="arm64"

    local release_data
    release_data="$(fetch_releases_json_for_repo "$target_repo" "$arch_filter" "$requested_version")"
    check_release_api_response "$release_data" "$target_repo" || true

    local latest_tag=""
    if [[ -n "$release_data" ]]; then
        latest_tag="$(select_release_tag_from_json "$release_data" "$arch_filter" "$requested_version")"
    fi

    # 私有源无可用内核包时的处理。
    if [[ -z "$latest_tag" || "$latest_tag" == "null" ]]; then
        if [[ "$target_repo" != "$UPSTREAM_REPO" ]]; then
            log_warn "私有仓库 [$target_repo] 未发布适用于 [$ARCH] 的匹配内核包。"
            if [[ "${BBR_ALLOW_UPSTREAM:-0}" != "1" ]]; then
                log_info "你的配置意图是仅使用自有内核，因此脚本不会自动改用第三方源。"
                log_info "如确实要安装上游中央源 [$UPSTREAM_REPO] 构建的内核，请显式执行其一："
                log_info "  1) BBR_ALLOW_UPSTREAM=1 bash $0 --install-kernel"
                log_info "  2) BBR_REPO=$UPSTREAM_REPO bash $0 --install-kernel"
                return 1
            fi
            log_warn "BBR_ALLOW_UPSTREAM=1 已设置，将回退到上游中央源（安装第三方构建的内核）。"
            target_repo="$UPSTREAM_REPO"
            release_data="$(fetch_releases_json_for_repo "$target_repo" "$arch_filter" "$requested_version")"
            check_release_api_response "$release_data" "$target_repo" || return 1
            if [[ -n "$release_data" ]]; then
                latest_tag="$(select_release_tag_from_json "$release_data" "$arch_filter" "$requested_version")"
            fi
        fi
    fi

    if [[ -z "$latest_tag" || "$latest_tag" == "null" ]]; then
        log_error "未在仓库 [$target_repo] 中找到适用于架构 [$ARCH] 的 BBRv3 内核安装包。"
        log_info "排错提示: 若刚新建仓库，请确认 GitHub Actions 是否已编译完成并发布 Release；亦可检查网络或设置 GITHUB_TOKEN 避免 API 限流。"
        return 1
    fi

    log_info "匹配到内核版本标签: ${GREEN}$latest_tag${PLAIN} (来源: $target_repo)"
    assert_compatible_dkms "$latest_tag" || return 1

    local asset_urls
    asset_urls=$(echo "$release_data" | jq -r --arg tag "$latest_tag" '
      if type=="array" then
        .[] | select(.tag_name == $tag) | .assets
        | (
            (map(select((.name | test("^linux-image-.*\\.deb$"; "i")) and ((.name | test("(-dbg_|-dbgsym_)"; "i")) | not))) | sort_by(.updated_at // .name) | if length > 0 then [last] else [] end)
            + (map(select(.name | test("^linux-headers-.*\\.deb$"; "i"))) | sort_by(.updated_at // .name) | if length > 0 then [last] else [] end)
            + map(select((.name | test("^linux-"; "i")) | not))
          )
        | .[].browser_download_url
      else empty end
    ' 2>/dev/null || true)

    if [[ -z "$asset_urls" ]]; then
        log_error "未能从 Release [$latest_tag] 解析出可下载的内核安装包。"
        log_info "常见原因：GitHub API 限流（可先 export GITHUB_TOKEN=你的令牌 再重试）、"
        log_info "或该 Release 未附带 linux-*.deb 资源。"
        return 1
    fi

    local workdir
    workdir="$(mktemp -d "${TMPDIR:-/tmp}/bbr_kernel_install.XXXXXX")" || return 1

    fetch_kernel_assets "$asset_urls" "$workdir" || { rm -rf "$workdir"; return 1; }

    # 严格验证 deb 包对完整性、版本一致性与云厂商 Hyper-V 驱动要求
    if ! validate_kernel_packages "$workdir" "$latest_tag"; then
        rm -rf "$workdir"
        return 1
    fi

    # 下载前置检查：若 deb 版本与已装内核完全相同，先征求确认
    local deb_ver cur_ver img_pkg_name="" hdr_pkg_name="" target_krel="" need_prompt=0
    for deb in "$workdir"/linux-image-*.deb; do
        [[ -f "$deb" ]] || continue
        img_pkg_name="$(dpkg-deb -f "$deb" Package 2>/dev/null || true)"
        target_krel="${img_pkg_name#linux-image-}"
        deb_ver="$(dpkg-deb -f "$deb" Version 2>/dev/null || true)"
        cur_ver="$(dpkg-query -W -f='${Version}' "$img_pkg_name" 2>/dev/null || true)"
        if [[ -n "$deb_ver" && "$deb_ver" == "$cur_ver" ]]; then
            log_info "当前内核版本 (${cur_ver}) 与要安装的版本相同，无需升级。"
            need_prompt=1
        fi
    done
    for deb in "$workdir"/linux-headers-*.deb; do
        [[ -f "$deb" ]] || continue
        hdr_pkg_name="$(dpkg-deb -f "$deb" Package 2>/dev/null || true)"
    done

    if (( need_prompt )); then
        local reinstall_same="n"
        if [[ "${ASSUME_YES:-0}" == "1" ]]; then
            reinstall_same="y"
        elif [[ -t 0 ]]; then
            read -r -p "是否仍要重新安装同版本内核？(y/N): " reinstall_same
        fi
        if [[ "$reinstall_same" != "y" && "$reinstall_same" != "Y" ]]; then
            log_info "已取消，未做任何改动。"
            rm -rf "$workdir"
            return 0
        fi
        log_warn "将重新安装同版本内核（不会升级到更新的版本）。"
    fi

    log_info "正在备份当前 GRUB 引导状态并安全安装新内核 (保留旧内核作为救援保底)..."
    if ! backup_bootloader_state; then
        log_error "无法完整备份引导状态，未开始安装。"
        rm -rf -- "$workdir"; return 1
    fi

    local before_sig after_sig
    kernel_sig() {
        ls -l --time-style=+%s "${BOOT_DIR}"/vmlinuz-* 2>/dev/null \
            | awk '{print $6, $7}' | sort || true
    }
    before_sig="$(kernel_sig)"

    local install_ok=0
    if $SUDO dpkg -i "$workdir"/linux-*.deb; then
        after_sig="$(kernel_sig)"
        install_ok=1
        log_success "内核包安装完成。"
    elif $SUDO apt-get -o DPkg::Lock::Timeout=60 --no-remove install -f -y; then
        # 复核目标包确实保持安装状态：apt-get -f 对不可满足的依赖可能直接卸载刚装的包并返回 0
        if is_pkg_installed "$img_pkg_name" && { [[ -z "$hdr_pkg_name" ]] || is_pkg_installed "$hdr_pkg_name"; }; then
            after_sig="$(kernel_sig)"
            install_ok=1
            log_warn "dpkg -i 返回非零，但 apt-get install -f 修复依赖且确认目标内核包已安装，继续。"
        else
            log_error "apt-get install -f 通过卸载目标内核包来修复依赖，安装实际失败！"
        fi
    fi

    if (( ! install_ok )); then
        log_error "内核安装失败！正在安全清理半安装状态并恢复原有引导配置..."
        safe_rollback_kernel_install "$target_krel" "$img_pkg_name" "$hdr_pkg_name"
        rm -rf "$workdir"
        return 1
    fi

    if [[ -n "$before_sig" && "$before_sig" == "$after_sig" ]]; then
        log_warn "内核映像未发生变化：本次安装的版本与已装版本相同（同版本重装）。"
        log_warn "若期望升级到更新的内核，请确认 Release 中的 deb 版本号已递增"
        log_warn "（构建侧需设置 KDEB_PKGVERSION），或等待下一个内核版本的 Release。"
    fi

    log_info "正在更新 GRUB 引导记录..."
    if command -v update-grub &>/dev/null; then
        if ! $SUDO update-grub; then
            log_error "update-grub 执行失败，正在自动回滚..."
            safe_rollback_kernel_install "$target_krel" "$img_pkg_name" "$hdr_pkg_name"
            rm -rf "$workdir"
            return 1
        fi
    else
        log_error "无法生成 GRUB 菜单。"
        safe_rollback_kernel_install "$target_krel" "$img_pkg_name" "$hdr_pkg_name"
        rm -rf -- "$workdir"; return 1
    fi

    if ! assert_kernel_boot_ready "$target_krel"; then
        log_error "新内核 ($target_krel) 启动完备性自检未通过，正在自动回滚卸载问题内核并恢复引导..."
        safe_rollback_kernel_install "$target_krel" "$img_pkg_name" "$hdr_pkg_name"
        rm -rf "$workdir"
        return 1
    fi

    log_success "内核安装与引导完备性自检全部通过。"
    rm -rf "$workdir"

    if [[ "${NO_REBOOT:-0}" == "1" ]]; then
        log_warn "已指定 --no-reboot，跳过重启；请稍后手动执行 reboot 生效。"
        return 0
    fi
    if [[ "${ASSUME_YES:-0}" == "1" || ! -t 0 ]]; then
        log_warn "无人值守/非交互模式默认不自动立刻重启；请稍后手动执行 reboot 生效。"
        return 0
    fi

    read -r -p "新内核需要重启系统才能生效，是否立即重启？(y/n): " do_reboot
    if [[ "$do_reboot" == "y" || "$do_reboot" == "Y" ]]; then
        log_info "系统正在重启..."
        $SUDO reboot
    else
        log_warn "请记得稍后手动执行 reboot 重启系统。"
    fi
}

# ==============================================================================
#  安全卸载自建 BBRv3 内核 (回滚至官方原厂内核)
# ==============================================================================
uninstall_bbrv3_kernel() {
    assert_not_container_environment || return 1
    log_info "正在检测系统中已安装的 BBRv3 内核包..."

    local -a pkgs_arr=()
    local pkg
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] && pkgs_arr+=("$pkg")
    done < <(dpkg -l 2>/dev/null | awk '/^[ih]i/ && $2 ~ /^linux-(image|headers)-/ && ($2 ~ /bbrv3/ || $2 ~ /joeyblog/) {print $2}')

    local packages_to_remove="${pkgs_arr[*]:-}"

    if (( ${#pkgs_arr[@]} == 0 )); then
        log_warn "未在当前系统中检测到已安装的自建 BBRv3 内核包。"
        return 0
    fi

    local running
    if ! running=$(uname -r) || [[ -z "$running" ]] || ! fallback_release "$GRUB_CFG_PATH" "$running" >/dev/null; then
        log_error "请先从发行版内核启动，并确认对应包、镜像、initrd 和 GRUB 项可用。"
        return 1
    fi

    echo -e "即将卸载以下 BBRv3 内核包: ${YELLOW}$packages_to_remove${PLAIN}"
    echo -e "已核验当前备用内核: ${GREEN}$running${PLAIN}"
    if [[ "${ASSUME_YES:-0}" != "1" ]]; then
        if [[ ! -t 0 ]]; then
            log_error "非交互模式下卸载内核需显式传入 --yes 确认。"
            return 1
        fi
        read -r -p "确认卸载并回滚引导吗？(y/n): " confirm_un
        if [[ "$confirm_un" != "y" && "$confirm_un" != "Y" ]]; then
            log_info "操作已取消。"
            return 0
        fi
    fi

    log_info "正在安全卸载 BBRv3 内核包..."
    if purge_checked "${pkgs_arr[@]}"; then
        log_info "正在更新 GRUB 引导记录..."
        if ! update-grub || ! fallback_release "$GRUB_CFG_PATH" "$running" >/dev/null; then
            log_error "卸载后 GRUB 更新或备用引导项验证失败，禁止重启。请检查 $GRUB_CFG_PATH。"
            return 1
        fi
        log_success "BBRv3 内核已成功卸载，GRUB 引导已恢复官方内核！"
        if [[ "${NO_REBOOT:-0}" == "1" || "${ASSUME_YES:-0}" == "1" || ! -t 0 ]]; then
            log_warn "请稍后手动执行 reboot 重启生效。"
            return 0
        fi
        read -r -p "需要重启系统以加载官方内核，是否立即重启？(y/n): " do_rb
        if [[ "$do_rb" == "y" || "$do_rb" == "Y" ]]; then
            log_info "系统正在重启..."
            $SUDO reboot
        else
            log_warn "请稍后手动执行 reboot 重启生效。"
        fi
    else
        log_error "卸载过程中出现错误，请检查 dpkg / apt 状态。"
        return 1
    fi
}

# ==============================================================================
#  卸载 bbr-v3-pro (保留自建内核、引导备份与 Hy2)
# ==============================================================================
uninstall_everything() {
    echo -e "\n${BOLD}================= 彻底卸载 bbr-v3-pro =================${PLAIN}"
    echo -e "该操作将："
    echo -e "  1. 恢复已备份的 IPv6 开关并撤销托管调优，部分运行值保留至重启"
    echo -e "  2. 移除系统快捷唤醒指令 ($QUICK_COMMAND_PATH)"
    echo -e "  3. 清理已验证的工具缓存与模块规则，保留自建内核和引导备份"
    echo "  保留独立 hy2 命令及转发规则。如需移除转发，请先运行 bbr hy2 --uninstall。"
    echo -e "--------------------------------------------------------"
    local f
    for f in "$SYSCTL_CONF" "$OLD_SYSCTL_CONF" "$MODULES_CONF" "$CONNTRACK_MODULES_CONF" \
        "$QUICK_COMMAND_PATH" "$SECURITY_MODPROBE_CONF" "$IPV6_SYSCTL_CONF" "$IPV6_BACKUP_STATE" "$HY2_CACHE_DIR/hy2_hop_tool.sh"; do
        safe_file_path "$f" || { log_error "不安全的卸载路径 $f"; return 1; }
        [[ ! -f "$f" ]] || log_info "检查并清理工具管理内容：$f"
    done
    if [[ "${ASSUME_YES:-0}" != "1" ]]; then
        if [[ ! -t 0 ]]; then
            log_error "非交互模式下彻底卸载需显式传入 --yes 确认。"
            return 1
        fi
        read -r -p "确认卸载本工具并撤销以上设置吗？(y/n): " confirm_all
        if [[ "$confirm_all" != "y" && "$confirm_all" != "Y" ]]; then
            log_info "操作已取消。"
            return 2
        fi
    fi
    if [[ -f "$IPV6_SYSCTL_CONF" || -f "$IPV6_BACKUP_STATE" ]]; then
        restore_ipv6 || { log_error "IPv6 恢复失败，保留重试入口。"; return 1; }
    fi
    clear_network_tuning || return 1
    if [[ -f "$SECURITY_MODPROBE_CONF" ]] && grep -Fxq '# Managed by bbr-v3-pro' "$SECURITY_MODPROBE_CONF"; then
        if grep -Evq '^(# Managed by bbr-v3-pro|blacklist (esp[46]|rxrpc|algif_aead)|install (esp[46]|rxrpc|algif_aead) /bin/false)$' "$SECURITY_MODPROBE_CONF"; then
            log_warn "检测到自定义模块规则，保留 $SECURITY_MODPROBE_CONF"
        else rm -f -- "$SECURITY_MODPROBE_CONF" || return 1; fi
    fi
    if [[ -f "$HY2_CACHE_DIR/hy2_hop_tool.sh" ]] && hy2_verified "$HY2_CACHE_DIR/hy2_hop_tool.sh"; then
        rm -f -- "$HY2_CACHE_DIR/hy2_hop_tool.sh" || return 1
        rmdir "$HY2_CACHE_DIR" 2>/dev/null || :
    fi
    if [[ -f "$QUICK_COMMAND_PATH" ]]; then
        if is_self_script_file "$QUICK_COMMAND_PATH" && grep -q '^BBR_SCRIPT_VERSION=' "$QUICK_COMMAND_PATH" &&
            grep -Fxq 'UPSTREAM_REPO="DongHua3/bbr-v3-pro"' "$QUICK_COMMAND_PATH"; then
            rm -f -- "$QUICK_COMMAND_PATH" || return 1
        else
            log_warn "未确认归属，已保留 $QUICK_COMMAND_PATH"
        fi
    fi
    log_success "已卸载 bbr-v3-pro 并清理本工具的调优配置，未删除 Hy2 转发规则。"
    return 0
}

# ==============================================================================
#  主菜单与交互调度
# ==============================================================================
menu_update() { self_update 0 && (( SELF_UPDATED )); }

show_menu() {
    while true; do
        clear
        get_network_metrics

        echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${PLAIN}"
        echo -e " 脚本版本: ${GREEN}${BBR_SCRIPT_VERSION}${PLAIN}"
        echo -e " 虚拟化类型: ${METRIC_VIRT_DISPLAY}"
        echo -e " 系统内核版本: ${GREEN}${METRIC_KERNEL}${PLAIN}"
        echo -e " TCP 拥塞控制: ${GREEN}${METRIC_ALGO_DISPLAY}${PLAIN}"
        echo -e " UDP 套接字缓冲: ${GREEN}${METRIC_UDP_BUFFER}${PLAIN}"
        echo -e " 队列调度算法: ${GREEN}${METRIC_QDISC}${PLAIN}"
        echo -e " 物理内存状态: ${GREEN}${METRIC_MEM_DISPLAY}${PLAIN}"
        echo -e " 连接追踪状态: ${METRIC_CONNTRACK_DISPLAY}"
        echo -e " 安全缓解状态: ${METRIC_SECURITY_DISPLAY}"
        echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${PLAIN}"
        echo -e "  ${BOLD}1.${PLAIN} 查看系统网络栈与内核状态 (含 BBRv3 检测)"
        echo -e "  ${BOLD}2.${PLAIN} 安装 / 更新 BBRv3 内核 (自建 / 个人 Release)"
        echo -e "  ${BOLD}3.${PLAIN} 启用 BBR + FQ"
        echo -e "  ${BOLD}4.${PLAIN} 启用 BBR + CAKE (抗晚高峰网络拥堵、防队头阻塞)"
        echo -e "  ${BOLD}5.${PLAIN} 应用 AI 网关与跨洋全栈优化 (TCP+UDP复合 / 一键懒人预设)"
        echo -e "  ${BOLD}6.${PLAIN} BBR v3 智能带宽动态调优 (按实际带宽与延迟计算 BDP)"
        echo -e "  ${BOLD}7.${PLAIN} 应用亚太短链路低延迟调优 (精准小缓冲区)"
        echo -e "  ${BOLD}8.${PLAIN} 检查系统 TCP / UDP 端口占用 (80 / 443 / 8443 / 自定义)"
        echo -e "  ${BOLD}9.${PLAIN} 撤销本工具的持久化调优 (运行值可能保留至重启)"
        echo -e "  ${BOLD}10.${PLAIN} 卸载自建 BBRv3 内核 (请先从发行版内核启动)"
        echo -e "  ${BOLD}11.${PLAIN} 卸载 bbr-v3-pro (保留自建内核、引导备份与 Hy2)"
        echo -e "  ${BOLD}12.${PLAIN} 更新 bbr-v3-pro 到最新版"
        echo -e "  ${BOLD}13.${PLAIN} 安全禁用 IPv6 (含 SSH 防失联检测与可逆备份)"
        echo -e "  ${BOLD}14.${PLAIN} 按原始快照恢复 IPv6"
        echo -e "  ${BOLD}15.${PLAIN} 应用 CVE 安全缓解 (写入 esp4/esp6/rxrpc 黑名单)"
        echo -e "  ${BOLD}16.${PLAIN} 3x-ui Hysteria2 端口跳跃 (体检 / 双栈转发 / 双向验证)"
        echo -e "  ${BOLD}0.${PLAIN} 退出管理系统"
        echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${PLAIN}"
        echo -e "快捷唤醒指令: ${GREEN}bbr${PLAIN}"
        echo -e "----------------------------------------------------------------"
        read -r -p "请输入功能编号 [0-16]: " opt || return 0
        opt="${opt//[[:space:]]/}"

        case "$opt" in
            1) check_bbr_status ;;
            2) with_write_lock install_bbrv3_kernel ;;
            3) with_write_lock apply_bbr_and_qdisc "bbr" "fq" ;;
            4) with_write_lock apply_bbr_and_qdisc "bbr" "cake" ;;
            5) with_write_lock apply_ai_gateway_tuning ;;
            6) with_write_lock apply_smart_bandwidth_tuning ;;
            7) with_write_lock apply_apac_tuning ;;
            8) check_port_conflicts ;;
            9) with_write_lock clear_network_tuning ;;
            10) with_write_lock uninstall_bbrv3_kernel ;;
            11) with_write_lock uninstall_everything && exit 0 ;;
            12)
                if with_write_lock menu_update && [[ -x "$QUICK_COMMAND_PATH" ]]; then
                    log_info "更新完成，正在重新加载新版控制台..."
                    exec "$QUICK_COMMAND_PATH"
                fi
                ;;
            13) with_write_lock disable_ipv6 ;;
            14) with_write_lock restore_ipv6 ;;
            15) with_write_lock apply_security_mitigations 1 ;;
            16) run_hy2 && continue ;;
            0) exit 0 ;;
            *) log_error "输入无效，请输入 [0-16]！" ;;
        esac

        echo ""
        read -n 1 -s -r -p "按任意键返回主菜单..."
    done
}

if (( BBR_SOURCED )); then
    return 0
fi

# ==============================================================================
#  主入口: CLI 自动化参数预校验、依赖就绪与调度
#
#  顺序很重要：
#   - 先解析并验证 CLI 参数合法性，未知参数直接报错退出，不触发无谓的 apt-get update
#   - 再运行 check_and_install_deps 确保运行环境工具齐备
#   - ensure_quick_command 只在【交互模式】执行；菜单启动不再静默写入 CVE 黑名单
# ==============================================================================
PRIMARY_ACTION=""
TARGET_KERNEL_VER=""

for arg in "$@"; do
    case "$arg" in
        --yes|-y)
            ASSUME_YES=1
            ;;
        --no-reboot)
            NO_REBOOT=1
            ;;
        --allow-unverified)
            ALLOW_UNVERIFIED=1
            ;;
        --allow-secure-boot)
            ALLOW_SECURE_BOOT=1
            ;;
        --bw=*)
            CLI_BW="${arg#--bw=}"
            ;;
        --rtt=*)
            CLI_RTT="${arg#--rtt=}"
            ;;
        --status|--install-kernel|--apply-bbr|--tune=ai-gateway|--apply-ai|--tune=smart|--tune=apac|--clean|--mitigate-cve|--check-ports|--uninstall-kernel|--uninstall-all|--disable-ipv6|--restore-ipv6|--help|-h)
            if [[ -n "$PRIMARY_ACTION" && "$PRIMARY_ACTION" != "$arg" ]]; then
                log_error "检测到冲突的多个主操作参数: $PRIMARY_ACTION 与 $arg"
                exit 1
            fi
            PRIMARY_ACTION="$arg"
            ;;
        --install-kernel=*)
            if [[ -n "$PRIMARY_ACTION" ]]; then
                log_error "检测到冲突的多个主操作参数: $PRIMARY_ACTION 与 $arg"
                exit 1
            fi
            TARGET_KERNEL_VER="${arg#--install-kernel=}"
            TARGET_KERNEL_VER="${TARGET_KERNEL_VER#v}"
            if [[ -z "$TARGET_KERNEL_VER" ]] || ! [[ "$TARGET_KERNEL_VER" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
                log_error "未知或无效的内核版本参数: $arg"
                log_info "完整参数列表: $0 --help"
                exit 1
            fi
            PRIMARY_ACTION="--install-kernel"
            ;;
        *)
            PRIMARY_ACTION="$arg"
            break
            ;;
    esac
done

if [[ -n "$PRIMARY_ACTION" ]]; then
    case "$PRIMARY_ACTION" in
        --status|--install-kernel|--apply-bbr|--tune=ai-gateway|--apply-ai|--tune=smart|--tune=apac|--clean|--mitigate-cve|--check-ports|--uninstall-kernel|--uninstall-all|--disable-ipv6|--restore-ipv6|--help|-h)
            ;;
        *)
            log_error "未知参数: $PRIMARY_ACTION"
            # 常见拼写错误纠错：单横杠、缺横杠、大小写等
            _arg_suggest=""
            case "$PRIMARY_ACTION" in
                -update|-Update|-UPDATE)            _arg_suggest="--update" ;;
                update|Update)                      _arg_suggest="--update" ;;
                -version|-v|-V)                     _arg_suggest="--version" ;;
                version)                            _arg_suggest="--version" ;;
                --updata|--updte|--updat)          _arg_suggest="--update" ;;
                -help|-h)                           _arg_suggest="--help" ;;
                help)                               _arg_suggest="--help" ;;
                -status)                            _arg_suggest="--status" ;;
                status)                             _arg_suggest="--status" ;;
                -install-kernel|install-kernel)     _arg_suggest="--install-kernel" ;;
                -apply-bbr|apply-bbr)               _arg_suggest="--apply-bbr" ;;
                -clean|clean)                       _arg_suggest="--clean" ;;
                -mitigate-cve|mitigate-cve|--mitigate) _arg_suggest="--mitigate-cve" ;;
                -check-ports|check-ports)           _arg_suggest="--check-ports" ;;
                -uninstall-kernel|uninstall-kernel) _arg_suggest="--uninstall-kernel" ;;
                -uninstall-all|uninstall-all)       _arg_suggest="--uninstall-all" ;;
                -tune=*|tune=*)                     _arg_suggest="--${PRIMARY_ACTION#-}" ;;
            esac
            if [[ -n "$_arg_suggest" ]]; then
                log_info "是否想输入: ${GREEN}${_arg_suggest}${PLAIN} ？"
            fi
            log_info "完整参数列表: $0 --help"
            exit 1
            ;;
    esac
fi

# 菜单仅在初始化与执行写操作时加锁，状态查询不自动安装依赖。
prepare_menu() {
    check_and_install_deps && ensure_quick_command
}

dispatch_action() {
    case "$PRIMARY_ACTION" in
        --status|--check-ports) ;;
        *) check_and_install_deps || return 1 ;;
    esac
    case "$PRIMARY_ACTION" in
        --status)
            check_bbr_status
            exit $?
            ;;
        --install-kernel)
            install_bbrv3_kernel "$TARGET_KERNEL_VER"
            exit $?
            ;;
        --apply-bbr)
            apply_bbr_and_qdisc "bbr" "fq"
            exit $?
            ;;
        --tune=ai-gateway|--apply-ai)
            apply_ai_gateway_tuning
            exit $?
            ;;
        --tune=smart)
            apply_smart_bandwidth_tuning
            exit $?
            ;;
        --tune=apac)
            apply_apac_tuning
            exit $?
            ;;
        --disable-ipv6)
            disable_ipv6
            exit $?
            ;;
        --restore-ipv6)
            restore_ipv6
            exit $?
            ;;
        --clean)
            clear_network_tuning
            exit $?
            ;;
        --mitigate-cve)
            apply_security_mitigations 1
            exit $?
            ;;
        --check-ports)
            check_port_conflicts
            exit $?
            ;;
        --uninstall-kernel)
            uninstall_bbrv3_kernel
            exit $?
            ;;
        --uninstall-all)
            uninstall_everything
            exit $?
            ;;
        --help|-h)
            show_help
            exit 0
            ;;
    esac
}

if [[ -n "$PRIMARY_ACTION" ]]; then
    case "$PRIMARY_ACTION" in
        --status|--check-ports) dispatch_action ;;
        *) with_write_lock dispatch_action ;;
    esac
    exit $?
fi
with_write_lock prepare_menu || exit 1
show_menu
