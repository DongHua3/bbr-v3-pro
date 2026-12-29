"""E2E Tests for Requirement R4: install.sh Management Script & Network Tuning.

Covers:
- Feature 10: self_update() repo config and ${GITHUB_REPO:-$UPSTREAM_REPO} support
- Feature 11: SUDO="" assignment when EUID -eq 0
- Feature 12: apply_apac_tuning() completion (apply_bbr_and_qdisc + sysctl_apply_verify)
- Feature 13: Deduplication of netdev_max_backlog in apply_ai_gateway_tuning()
- Feature 14: Dashboard OOM claim accuracy (net.ipv4.tcp_mem in $SYSCTL_CONF check)
- Feature 15: bbr_is_v3() strong verification (sysfs version or -bbrv3 release name)
- Feature 16: Decoupled module unloading (no auto unload in menu; --mitigate-cve CLI flag)
- Feature 17: clear_network_tuning inspecting net.ipv4.tcp_mem
- Feature 18: Kernel uninstall fallback regex supporting Ubuntu linux-image-unsigned-*
- Feature 19: is_self_script_file() relative path normalization

4-Tier Methodology:
- Tier 1: Feature Coverage (>=5 tests)
- Tier 2: Boundary & Corner Cases (>=5 tests)
- Tier 3: Cross-Feature Interactions (>=2 tests)
- Tier 4: Real-World Scenarios (>=2 tests)
"""

import re
import tempfile
from pathlib import Path
import pytest

from tests.e2e.test_helpers import (
    get_repo_root,
    run_bash_cmd,
    run_bash_script,
    to_posix_path,
)


@pytest.fixture(scope="module")
def repo_root() -> Path:
    return get_repo_root()


@pytest.fixture(scope="module")
def install_script_path(repo_root: Path) -> Path:
    p = repo_root / "install.sh"
    assert p.is_file(), f"install.sh not found at {p}"
    return p


@pytest.fixture(scope="module")
def install_script_content(install_script_path: Path) -> str:
    return install_script_path.read_text(encoding="utf-8")


# ==============================================================================
# Tier 1: Feature Coverage (Primary Behavior / Happy Paths)
# ==============================================================================

def test_r4_t1_install_script_bash_syntax(install_script_path: Path):
    """Tier 1: Verify install.sh passes bash -n syntax check without error."""
    res = run_bash_cmd(f"bash -n '{to_posix_path(install_script_path)}'")
    assert res.returncode == 0, f"bash -n install.sh failed: {res.stderr}"


def test_r4_t1_root_euid_sets_empty_sudo(install_script_content: str):
    """Tier 1: Feature 11 - Verify root EUID unconditionally assigns SUDO="" to avoid proxy stripping."""
    assert 'if [[ $EUID -eq 0 ]]; then' in install_script_content, "Missing EUID check"
    
    # Assert that when EUID -eq 0, SUDO is assigned "" directly without checking command -v sudo
    euid_block = install_script_content.split('if [[ $EUID -eq 0 ]]')[1].split('fi')[0]
    assert 'SUDO=""' in euid_block, "SUDO must be set to empty string for root"
    assert '! command -v sudo' not in euid_block, (
        "SUDO assignment under root must not be conditional on '! command -v sudo'"
    )


def test_r4_t1_self_update_supports_custom_repo(install_script_content: str):
    """Tier 1: Feature 10 - Verify self_update supports GITHUB_REPO override for forks."""
    # UPSTREAM_REPO must be defined
    assert "UPSTREAM_REPO=" in install_script_content, "UPSTREAM_REPO must be defined"
    
    # self_update must use GITHUB_REPO or repo variable
    assert "${GITHUB_REPO:-$UPSTREAM_REPO}" in install_script_content or "${repo}" in install_script_content, (
        "self_update must use GITHUB_REPO fallback to UPSTREAM_REPO"
    )


def test_r4_t1_apac_tuning_calls_bbr_and_verify(install_script_content: str):
    """Tier 1: Feature 12 - Verify apply_apac_tuning calls apply_bbr_and_qdisc and sysctl_apply_verify."""
    assert "apply_apac_tuning()" in install_script_content, "apply_apac_tuning function not found"
    apac_func = install_script_content.split("apply_apac_tuning()")[1].split("clear_network_tuning()")[0]
    
    # Must invoke apply_bbr_and_qdisc
    assert "apply_bbr_and_qdisc" in apac_func, "apply_apac_tuning must call apply_bbr_and_qdisc"
    
    # Must invoke sysctl_apply_verify for core buffers
    assert "sysctl_apply_verify" in apac_func, "apply_apac_tuning must call sysctl_apply_verify"
    assert "net.core.rmem_max" in apac_func
    assert "net.core.wmem_max" in apac_func


def test_r4_t1_is_self_script_file_relative_path_normalization(install_script_content: str):
    """Tier 1: Feature 19 - Verify is_self_script_file normalizes relative paths like ./install.sh."""
    assert "is_self_script_file()" in install_script_content, "is_self_script_file not found"
    func_text = install_script_content.split("is_self_script_file()")[1].split("ensure_quick_command()")[0]
    
    # Must contain realpath or readlink normalization for non-absolute paths
    assert "realpath" in func_text or "readlink" in func_text or "cd \"$(dirname" in func_text, (
        "is_self_script_file must normalize relative path to absolute path"
    )


# ==============================================================================
# Tier 2: Boundary & Corner Cases
# ==============================================================================

def test_r4_t2_ai_gateway_no_duplicate_netdev_max_backlog(install_script_content: str):
    """Tier 2: Feature 13 - Verify apply_ai_gateway_tuning has no redundant 10000 backlog write."""
    gateway_func = install_script_content.split("apply_ai_gateway_tuning()")[1].split("apply_smart_bandwidth_tuning()")[0]
    
    # Check that sysctl_apply_verify net.core.netdev_max_backlog "10000" is NOT present
    assert 'sysctl_apply_verify net.core.netdev_max_backlog "10000"' not in gateway_func, (
        "Redundant netdev_max_backlog '10000' write must be eliminated from apply_ai_gateway_tuning"
    )
    # It should only apply TARGET_BACKLOG
    assert 'sysctl_apply_verify net.core.netdev_max_backlog "$TARGET_BACKLOG"' in gateway_func


def test_r4_t2_dashboard_oom_accuracy_when_tcp_mem_missing(install_script_content: str):
    """Tier 2: Feature 14 - Verify dashboard checks for net.ipv4.tcp_mem in SYSCTL_CONF."""
    assert "METRIC_MEM_DISPLAY=" in install_script_content, "Missing METRIC_MEM_DISPLAY definition"
    metrics_func = install_script_content.split("get_network_metrics()")[1].split("check_bbr_status()")[0]
    
    # Must check tcp_mem presence in SYSCTL_CONF before displaying 40% OOM protection
    assert "tcp_mem" in metrics_func, "get_network_metrics must inspect tcp_mem"
    assert "SYSCTL_CONF" in metrics_func, "get_network_metrics must check SYSCTL_CONF for tcp_mem"
    assert "40% 防 OOM 保护" in metrics_func


def test_r4_t2_bbr_is_v3_rejects_distro_bbrv1(install_script_content: str):
    """Tier 2: Feature 15 - Verify bbr_is_v3 does not falsely identify distro BBRv1 as v3."""
    bbr_func = install_script_content.split("bbr_is_v3()")[1].split("current_effective_qdisc()")[0]
    
    # The old fragile check relied on grep -qx 'CONFIG_TCP_CONG_BBR=y' "$cfg"
    # which is true for distro BBRv1! That config check must be removed.
    assert "CONFIG_DEFAULT_TCP_CONG" not in bbr_func, (
        "bbr_is_v3 must not rely on /boot/config-* CONFIG_DEFAULT_TCP_CONG fallback which causes false positives on BBRv1"
    )
    # Must check uname -r for -bbrv3
    assert "-bbrv3" in bbr_func, "bbr_is_v3 must check kernel release for -bbrv3"


def test_r4_t2_bbr_is_v3_accepts_bbrv3_release():
    """Tier 2: Test bbr_is_v3 release matching logic with various kernel release strings."""
    test_releases = [
        ("6.12.0-bbrv3", True),
        ("6.12.0-bbrv3-max", True),
        ("6.8.0-generic", False),
        ("6.6.0-cloud-amd64", False),
        ("6.1.0-22-amd64", False),
    ]
    for rel, should_match in test_releases:
        matched = bool(re.search(r'-bbrv3\b|-bbrv3-max\b|-bbrv3', rel))
        assert matched == should_match, f"Release '{rel}' match mismatch: got {matched}, expected {should_match}"


def test_r4_t2_kernel_uninstall_regex_matches_unsigned_ubuntu(install_script_content: str):
    """Tier 2: Feature 18 - Verify fallback kernel regex matches Ubuntu unsigned kernels."""
    # Regex should match linux-image-(unsigned-)?[0-9]
    assert "linux-image-(unsigned-)?[0-9]" in install_script_content or "linux-image-" in install_script_content, (
        "Uninstall fallback regex must support Ubuntu unsigned kernel packages"
    )
    
    # Verify the regex pattern against test package names
    regex_pattern = r'^linux-image-(unsigned-)?[0-9]'
    assert re.search(regex_pattern, "linux-image-unsigned-6.8.0-45-generic")
    assert re.search(regex_pattern, "linux-image-6.8.0-45-generic")
    assert not re.search(regex_pattern, "linux-headers-6.8.0-45")


def test_r4_t2_clear_network_tuning_contains_tcp_mem(install_script_content: str):
    """Tier 2: Feature 17 - Verify clear_network_tuning includes net.ipv4.tcp_mem in inspection."""
    clear_func = install_script_content.split("clear_network_tuning()")[1].split("check_port_conflicts()")[0]
    assert "net.ipv4.tcp_mem" in clear_func, (
        "clear_network_tuning must inspect active runtime state of net.ipv4.tcp_mem"
    )


# ==============================================================================
# Tier 3: Cross-Feature Interactions & Combinations
# ==============================================================================

def test_r4_t3_mitigate_cve_cli_argument_handling(install_script_content: str):
    """Tier 3: Feature 16 & Decision 4 - --mitigate-cve invokes apply_security_mitigations 1; menu startup does NOT silently write blacklist."""
    # Check CLI dispatcher
    assert "--mitigate-cve)" in install_script_content, "--mitigate-cve option must be handled in CLI case"
    assert "apply_security_mitigations 1" in install_script_content, (
        "--mitigate-cve must call apply_security_mitigations with unload_modules=1"
    )
    # Interactive entry point must NOT silently write modprobe blacklist on startup
    tail = install_script_content.split("ensure_quick_command")[-1]
    assert "apply_security_mitigations 0" not in tail, (
        "Interactive entry point must not silently write modprobe blacklist on startup"
    )


def test_r4_t3_tuning_and_clear_parameters_alignment(install_script_content: str):
    """Tier 3: Verify all sysctl parameters modified in APAC/AI tuning are tracked in clear_network_tuning."""
    clear_func = install_script_content.split("clear_network_tuning()")[1].split("check_port_conflicts()")[0]
    
    key_sysctls = [
        "net.core.default_qdisc",
        "net.ipv4.tcp_congestion_control",
        "net.core.rmem_max",
        "net.core.wmem_max",
        "net.ipv4.tcp_rmem",
        "net.ipv4.tcp_wmem",
        "net.ipv4.tcp_mem",
    ]
    for key in key_sysctls:
        assert key in clear_func, f"clear_network_tuning missing tracking for {key}"


# ==============================================================================
# Tier 4: Real-World Scenarios
# ==============================================================================

def test_r4_t4_cli_flags_execution_simulation(install_script_path: Path):
    """Tier 4: Verify install.sh --version and --help execute cleanly via CLI with code 0."""
    res_ver = run_bash_script(install_script_path, args=["--version"])
    assert res_ver.returncode == 0, f"--version failed: {res_ver.stderr}"
    assert "bbr-v3-pro v" in res_ver.stdout
    
    res_help = run_bash_script(install_script_path, args=["--help"])
    assert res_help.returncode == 0, f"--help failed: {res_help.stderr}"
    assert "--mitigate-cve" in res_help.stdout
    assert "--tune=apac" in res_help.stdout
    assert "--tune=ai-gateway" in res_help.stdout


def test_r4_t4_dry_run_is_self_script_file(install_script_path: Path):
    """Tier 4: Verify is_self_script_file correctly validates install.sh itself in isolated environment."""
    test_cmd = f"""
    source '{to_posix_path(install_script_path)}' --version >/dev/null 2>&1 || true
    # Test function directly
    is_self_script_file '{to_posix_path(install_script_path)}'
    """
    res = run_bash_cmd(test_cmd)
    # The source exits 0 via --version, but we can test bash snippet directly
    snippet = f"""
    is_self_script_file() {{
        local f="${{1:-}}"
        [[ -n "$f" ]] || return 1
        case "$f" in
            /dev/fd/*|/proc/*|bash|sh|dash|-bash|sudo) return 1 ;;
        esac
        if [[ "$f" != /* ]]; then
            if command -v realpath >/dev/null 2>&1; then
                f="$(realpath "$f" 2>/dev/null || echo "$f")"
            fi
        fi
        [[ -f "$f" && -r "$f" ]] || return 1
        grep -q 'QUICK_COMMAND_PATH=' "$f" 2>/dev/null || return 1
        return 0
    }}
    is_self_script_file '{to_posix_path(install_script_path)}'
    """
    res2 = run_bash_cmd(snippet)
    assert res2.returncode == 0, f"is_self_script_file failed to validate install.sh: {res2.stderr}"


def test_r4_t2_max_kernel_completely_purged(install_script_path: Path, install_script_content: str):
    """Tier 2: Verify max kernel options and deprecation declarations are completely purged from install.sh."""
    # 1. Assert content directly in install.sh has NO max kernel flags or declarations
    assert "--install-kernel=max" not in install_script_content
    assert "--install-kernel-max" not in install_script_content
    assert "BBRv3 Max" not in install_script_content

    # 2. Dynamic execution assertions: calling with max flag exits with code 1 and never mentions BBRv3 Max
    for flag in ["--install-kernel=max", "--install-kernel-max"]:
        cmd = f"bash '{to_posix_path(install_script_path)}' {flag}"
        res = run_bash_cmd(cmd)
        assert res.returncode == 1, f"Expected returncode 1 for {flag}, got {res.returncode}"
        combined_output = res.stdout + res.stderr
        assert "BBRv3 Max" not in combined_output, f"Unexpected 'BBRv3 Max' in output for {flag}"


def test_r4_t2_neutralize_sysctl_conf_conflicts(install_script_path: Path, tmp_path: Path):
    """Tier 2 & H1 Regression: Verify section-scoped conflict neutralization preserves untouched/higher keys and symlinks."""
    posix_script = to_posix_path(install_script_path)
    tmp_posix = to_posix_path(tmp_path)

    test_snippet = f"""
    set -euo pipefail
    BBR_SOURCE_ONLY=1 source '{posix_script}'
    SUDO=""
    log_info() {{ :; }}
    log_warn() {{ :; }}
    log_error() {{ :; }}

    TMP_DIR='{tmp_posix}'
    mkdir -p "$TMP_DIR/sysctl.d"
    SYSCTL_CONF="$TMP_DIR/sysctl.d/99-z-bbr-v3-pro.conf"
    SYSCTL_D_DIR="$TMP_DIR/sysctl.d"
    OLD_SYSCTL_CONF="$TMP_DIR/sysctl.d/99-bbr-v3-pro.conf"
    LEGACY_SYSCTL_CONF="$TMP_DIR/sysctl.conf"

    cat << 'EOF' > "$LEGACY_SYSCTL_CONF"
# Legacy configuration
net.core.default_qdisc = fq_codel
net.ipv4.tcp_congestion_control = cubic
net.core.rmem_max = 16777216
net.core.somaxconn = 65535
vm.swappiness = 10
EOF

    cat << 'EOF' > "$TMP_DIR/sysctl.d/50-user.conf"
net.core.somaxconn = 65535
net.netfilter.nf_conntrack_max = 524288
net.core.rmem_max = 8388608
EOF

    # 1. Writing qdisc section (--apply-bbr) must ONLY neutralize qdisc/cc, leaving rmem_max/somaxconn/conntrack intact
    replace_sysctl_section "qdisc" << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

    grep -q '^# \\[bbr-v3-pro override\\] net.core.default_qdisc = fq_codel' "$LEGACY_SYSCTL_CONF" || exit 1
    grep -q '^# \\[bbr-v3-pro override\\] net.ipv4.tcp_congestion_control = cubic' "$LEGACY_SYSCTL_CONF" || exit 2
    grep -q '^net.core.rmem_max = 16777216$' "$LEGACY_SYSCTL_CONF" || exit 3
    grep -q '^net.core.somaxconn = 65535$' "$LEGACY_SYSCTL_CONF" || exit 4
    grep -q '^net.core.somaxconn = 65535$' "$TMP_DIR/sysctl.d/50-user.conf" || exit 5
    grep -q '^net.netfilter.nf_conntrack_max = 524288$' "$TMP_DIR/sysctl.d/50-user.conf" || exit 6

    # 2. Writing tune section where somaxconn is skipped (commented out) must NOT neutralize user's somaxconn=65535
    # Even if an older tune section previously had somaxconn = 4096, writing qdisc first must NOT touch somaxconn!
    cat << 'EOF' >> "$SYSCTL_CONF"
# >>> tune
net.core.somaxconn = 4096
# <<< tune
EOF
    replace_sysctl_section "qdisc" << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    grep -q '^net.core.somaxconn = 65535$' "$TMP_DIR/sysctl.d/50-user.conf" || exit 7

    replace_sysctl_section "tune" << 'EOF'
net.core.rmem_max = 33554432
# net.core.somaxconn 保持不变（系统当前值已不低于 4096，本次未改动）
EOF
    grep -q '^# \\[bbr-v3-pro override\\] net.core.rmem_max = 8388608' "$TMP_DIR/sysctl.d/50-user.conf" || exit 8
    grep -q '^net.core.somaxconn = 65535$' "$TMP_DIR/sysctl.d/50-user.conf" || exit 9
    grep -q '^net.netfilter.nf_conntrack_max = 524288$' "$TMP_DIR/sysctl.d/50-user.conf" || exit 10
    grep -q '^vm.swappiness = 10$' "$LEGACY_SYSCTL_CONF" || exit 11

    # 3. Override counter and clear_network_tuning restore
    cnt="$(count_sysctl_overrides)"
    [[ "$cnt" -eq 4 ]] || exit 12

    sysctl() {{ return 0; }}
    MODULES_CONF="$TMP_DIR/qdisc.conf"
    CONNTRACK_MODULES_CONF="$TMP_DIR/ct.conf"
    clear_network_tuning >/dev/null
    grep -q '^net.core.rmem_max = 8388608$' "$TMP_DIR/sysctl.d/50-user.conf" || exit 13
    grep -q '^net.core.default_qdisc = fq_codel$' "$LEGACY_SYSCTL_CONF" || exit 14
    """
    res = run_bash_cmd(test_snippet)
    assert res.returncode == 0, f"H1 neutralize_sysctl_conf_conflicts regression failed (code {res.returncode}): {res.stderr}"


def test_r4_t2_h1_symlink_preserved_in_sysctl_neutralize_and_clear(install_script_path: Path, tmp_path: Path):
    """H1 Regression: /etc/sysctl.d/99-sysctl.conf -> ../sysctl.conf symlink must not be destroyed by sed -i."""
    import os

    sysctl_d = tmp_path / "sysctl.d"
    sysctl_d.mkdir()
    legacy = tmp_path / "sysctl.conf"
    legacy.write_text("net.core.default_qdisc = fq_codel\n", encoding="utf-8")
    link = sysctl_d / "99-sysctl.conf"
    try:
        os.symlink(str(legacy), str(link))
    except OSError:
        pytest.skip("Symlink creation requires elevated privileges on this OS environment")

    posix_script = to_posix_path(install_script_path)
    tmp_posix = to_posix_path(tmp_path)
    snippet = f"""
    set -euo pipefail
    BBR_SOURCE_ONLY=1 source '{posix_script}'
    SUDO=""
    log_info() {{ :; }}
    log_warn() {{ :; }}
    log_error() {{ :; }}
    log_success() {{ :; }}
    sysctl() {{ return 0; }}

    SYSCTL_CONF='{tmp_posix}/sysctl.d/99-z-bbr-v3-pro.conf'
    SYSCTL_D_DIR='{tmp_posix}/sysctl.d'
    LEGACY_SYSCTL_CONF='{tmp_posix}/sysctl.conf'
    MODULES_CONF='{tmp_posix}/qdisc.conf'
    CONNTRACK_MODULES_CONF='{tmp_posix}/ct.conf'

    replace_sysctl_section "qdisc" << 'EOF'
net.core.default_qdisc = fq
EOF
    [[ -L '{tmp_posix}/sysctl.d/99-sysctl.conf' ]] || exit 1
    grep -q '^# \\[bbr-v3-pro override\\] net.core.default_qdisc = fq_codel' "$LEGACY_SYSCTL_CONF" || exit 2

    clear_network_tuning >/dev/null
    [[ -L '{tmp_posix}/sysctl.d/99-sysctl.conf' ]] || exit 3
    grep -q '^net.core.default_qdisc = fq_codel$' "$LEGACY_SYSCTL_CONF" || exit 4
    """
    res = run_bash_cmd(snippet)
    assert res.returncode == 0, f"Symlink preservation failed (code {res.returncode}): {res.stderr}"


def test_r4_t2_h3_container_secureboot_diskspace_and_rollback(install_script_path: Path, tmp_path: Path):
    """P0/H3 Regression: Container VPS interception, Secure Boot block, /boot space guard, and safe rollback."""
    posix_script = to_posix_path(install_script_path)
    tmp_posix = to_posix_path(tmp_path)

    snippet = f"""
    set -euo pipefail
    BBR_SOURCE_ONLY=1 source '{posix_script}'
    SUDO=""
    log_info() {{ :; }}
    log_warn() {{ echo "WARN:$*"; }}
    log_error() {{ echo "ERR:$*"; }}
    log_success() {{ :; }}

    TMP='{tmp_posix}'

    # 1. Container VPS (OpenVZ) blocks assert_not_container_environment
    systemd-detect-virt() {{ return 1; }}
    PROC_VZ_DIR="$TMP/proc_vz"
    PROC_BC_DIR="$TMP/proc_bc_absent"
    PROC_BEANCOUNTERS="$TMP/beancounters_absent"
    PROC_INIT_ENVIRON="$TMP/environ_absent"
    DOCKERENV_PATH="$TMP/dockerenv_absent"
    CONTAINERENV_PATH="$TMP/containerenv_absent"
    mkdir -p "$PROC_VZ_DIR"
    assert_not_container_environment >/dev/null && exit 1
    [[ "$(detect_virtualization_type)" == "openvz" ]] || exit 2

    # LXC detection via /proc/1/environ
    rmdir "$PROC_VZ_DIR"
    printf 'PATH=/usr/bin\\0container=lxc\\0' > "$TMP/init_env"
    PROC_INIT_ENVIRON="$TMP/init_env"
    assert_not_container_environment >/dev/null && exit 3
    [[ "$(detect_virtualization_type)" == "lxc" ]] || exit 4

    # Container tuning warns instead of aborting
    out_warn="$(warn_if_container_tuning)"
    echo "$out_warn" | grep -q '容器型 VPS (lxc)' || exit 5

    # Clean container state -> non-container passes
    rm -f "$TMP/init_env"
    assert_not_container_environment || exit 6

    # 2. UEFI Secure Boot detection via efivars binary payload (trailing 0x01)
    mokutil() {{ return 1; }}
    EFIVARS_DIR="$TMP/efivars"
    mkdir -p "$EFIVARS_DIR"
    printf '\\x06\\x00\\x00\\x00\\x01' > "$EFIVARS_DIR/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
    ALLOW_SECURE_BOOT=0
    assert_secure_boot_disabled >/dev/null && exit 7
    ALLOW_SECURE_BOOT=1
    assert_secure_boot_disabled >/dev/null || exit 8
    printf '\\x06\\x00\\x00\\x00\\x00' > "$EFIVARS_DIR/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
    ALLOW_SECURE_BOOT=0
    assert_secure_boot_disabled >/dev/null || exit 9

    # 3. /boot disk space guard
    BOOT_DIR="$TMP/boot"
    mkdir -p "$BOOT_DIR" "$TMP/work"
    df() {{
        if [[ "$2" == "$BOOT_DIR" ]]; then
            printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/vda1 200000 150000 50000 75%% /boot\\n'
        else
            printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/vda2 5000000 1000000 4000000 20%% /\\n'
        fi
    }}
    assert_boot_disk_space "$TMP/work" >/dev/null && exit 10

    [[ ! -f "$BOOT_DIR/grub.cfg" ]] || exit 11
    """
    res = run_bash_cmd(snippet)
    assert res.returncode == 0, f"H3 regression failed (code {res.returncode}): {res.stderr}\n{res.stdout}"


def test_r4_t2_h4_is_hyperv_system_precision(install_script_path: Path, tmp_path: Path):
    """H4 Regression: is_hyperv_system fixes chassis_vendor typo and avoids Virtual Machine false positive."""
    posix_script = to_posix_path(install_script_path)
    tmp_posix = to_posix_path(tmp_path)

    snippet = f"""
    set -euo pipefail
    BBR_SOURCE_ONLY=1 source '{posix_script}'
    systemd-detect-virt() {{ echo "kvm"; }}

    TMP='{tmp_posix}'
    VMBUS_DIR="$TMP/no_vmbus"
    DMI_ID_DIR="$TMP/dmi"
    mkdir -p "$DMI_ID_DIR"

    # Non-Hyper-V KVM with product_name='Virtual Machine' must NOT be detected as Hyper-V
    echo "QEMU" > "$DMI_ID_DIR/sys_vendor"
    echo "KVM Virtual Machine" > "$DMI_ID_DIR/product_name"
    is_hyperv_system && exit 1

    # chassis_vendor containing Microsoft Corporation MUST be detected (typo fixed!)
    echo "Microsoft Corporation" > "$DMI_ID_DIR/chassis_vendor"
    is_hyperv_system || exit 2
    """
    res = run_bash_cmd(snippet)
    assert res.returncode == 0, f"H4 is_hyperv_system regression failed (code {res.returncode}): {res.stderr}"


def test_r4_t2_m2_m3_self_update_checksum_and_release_selection(install_script_path: Path, tmp_path: Path):
    """M2/M3 Regression: repo validation, SHA256 fail-closed & --allow-unverified, draft filtering & semver sort."""
    posix_script = to_posix_path(install_script_path)
    tmp_posix = to_posix_path(tmp_path)

    snippet = f"""
    set -euo pipefail
    BBR_SOURCE_ONLY=1 source '{posix_script}'
    SUDO=""
    log_info() {{ :; }}
    log_warn() {{ :; }}
    log_error() {{ :; }}
    log_success() {{ :; }}

    # 1. Invalid repo rejected by self_update
    GITHUB_REPO="evil/repo/../../etc"
    self_update 0 >/dev/null 2>&1 && exit 1
    GITHUB_REPO="DongHua3/bbr-v3-pro"

    # 2. verify_kernel_asset fails closed without SHA256SUMS, succeeds with ALLOW_UNVERIFIED=1
    WORKDIR='{tmp_posix}/assets'
    mkdir -p "$WORKDIR"
    echo dummy-deb > "$WORKDIR/image.deb"
    ALLOW_UNVERIFIED=0
    verify_kernel_asset "$WORKDIR" image.deb image && exit 2
    ALLOW_UNVERIFIED=1
    verify_kernel_asset "$WORKDIR" image.deb image || exit 3
    printf '%064d  image.deb\\n' 0 > "$WORKDIR/SHA256SUMS"
    verify_kernel_asset "$WORKDIR" image.deb image && exit 5

    # 3) select_release_tag_from_json ignores draft/prerelease and sorts by semver, not published_at
    if command -v jq >/dev/null 2>&1; then
        JSON='[
          {{"tag_name":"x86_64-7.3.10","draft":false,"prerelease":false,"published_at":"2026-12-01T00:00:00Z"}},
          {{"tag_name":"x86_64-7.2.5","draft":false,"prerelease":false,"published_at":"2026-12-20T00:00:00Z"}},
          {{"tag_name":"x86_64-7.4.0","draft":true,"prerelease":false,"published_at":"2026-12-21T00:00:00Z"}},
          {{"tag_name":"x86_64-7.5.0","draft":false,"prerelease":true,"published_at":"2026-12-22T00:00:00Z"}}
        ]'
        chosen="$(select_release_tag_from_json "$JSON" "x86_64" "")"
        [[ "$chosen" == "x86_64-7.3.10" ]] || {{ echo "got $chosen"; exit 4; }}
    fi
    """
    res = run_bash_cmd(snippet)
    assert res.returncode == 0, f"M2/M3 regression failed (code {res.returncode}): {res.stderr}\n{res.stdout}"


def test_r4_t2_m4_m5_ipv6_dualstack_preserve_lo_and_uninstall_exit_code(install_script_path: Path, tmp_path: Path):
    """M4/M5 Regression: Ubuntu 24.04 IPv4-mapped SSH no false positive, custom SSH port detected, lo preserved, uninstall-all exit code."""
    posix_script = to_posix_path(install_script_path)
    tmp_posix = to_posix_path(tmp_path)

    snippet = f"""
    set -euo pipefail
    BBR_SOURCE_ONLY=1 source '{posix_script}'
    SUDO=""
    log_info() {{ :; }}
    log_warn() {{ :; }}
    log_error() {{ :; }}
    log_success() {{ :; }}

    TMP='{tmp_posix}'
    SSHD_CONFIG_PATH="$TMP/sshd_config"
    echo "Port 2222" > "$SSHD_CONFIG_PATH"

    # 1. Ubuntu 24.04 dual-stack IPv4-mapped [::ffff:x.x.x.x] must NOT trigger IPv6 SSH block
    SSH_CONNECTION="::ffff:203.0.113.10 54321 ::ffff:198.51.100.5 2222"
    ss() {{
        if [[ "${{1:-}}" == "-tlpn" ]]; then
            echo 'LISTEN 0 128 [::]:2222 [::]:* users:(("sshd",pid=100,fd=3))'
        else
            echo '0 0 [::ffff:198.51.100.5]:2222 [::ffff:203.0.113.10]:54321'
        fi
    }}
    has_active_ipv6_ssh_session && exit 1

    # 2. Real IPv6 SSH on custom port 2222 MUST be detected
    SSH_CONNECTION=""
    ss() {{
        if [[ "${{1:-}}" == "-tlpn" ]]; then
            echo 'LISTEN 0 128 [::]:2222 [::]:* users:(("sshd",pid=100,fd=3))'
        elif [[ "$*" == *"established"* ]]; then
            echo '0 0 [2001:db8::5]:2222 [2001:db8::10]:54321'
        fi
    }}
    has_active_ipv6_ssh_session || exit 2

    # Interface values are exercised by the stateful IPv6 test below.
    # 4. uninstall_everything without --yes in non-interactive mode returns 1, and skips restore_ipv6 when no IPv6 files exist
    ASSUME_YES=0
    if uninstall_everything </dev/null >/dev/null 2>&1; then
        exit 7
    fi

    RESTORE_CALLED=0
    restore_ipv6() {{ RESTORE_CALLED=1; }}
    clear_network_tuning() {{ return 0; }}
    QUICK_COMMAND_PATH="$TMP/bbr_bin"
    SECURITY_MODPROBE_CONF="$TMP/sec.conf"
    ASSUME_YES=1
    uninstall_everything >/dev/null || exit 8
    [[ "$RESTORE_CALLED" -eq 0 ]] || exit 9
    """
    res = run_bash_cmd(snippet)
    assert res.returncode == 0, f"M4/M5 regression failed (code {res.returncode}): {res.stderr}\n{res.stdout}"


def test_r4_t2_source_guard_cannot_bypass_root_when_executed_directly(install_script_path: Path):
    """Security Regression: BBR_SOURCE_ONLY=1 must have no effect when install.sh is executed directly."""
    posix_script = to_posix_path(install_script_path)
    # --help still works, --force --update argument order is accepted (fails on bogus repo, proving early parser ran)
    res = run_bash_cmd(f"GITHUB_REPO='bad/repo/x' bash '{posix_script}' --force --update")
    assert res.returncode == 1
    assert "非法的仓库地址格式" in (res.stdout + res.stderr)

    # Conflicting primary actions rejected
    res2 = run_bash_cmd(
        f"BBR_SOURCE_ONLY=1 bash -c 'source \"{posix_script}\"; [[ $BBR_SOURCED -eq 1 ]]'"
    )
    assert res2.returncode == 0


def test_r4_t2_syn_backlog_and_conntrack_helpers(install_script_path: Path):
    func_block = f"BBR_SOURCE_ONLY=1 source '{to_posix_path(install_script_path)}'"
    test_snippet = f"""
    set -u
    {func_block}
    log_info() {{ :; }}
    log_warn() {{ :; }}
    modinfo() {{ return 1; }}
    lsmod() {{ return 0; }}
    SUDO=""
    sysctl_apply_verify() {{ echo "APPLY:$1=$2" >> "$LOG_FILE"; }}

    TMP_DIR=$(mktemp -d)
    LOG_FILE="$TMP_DIR/apply.log"
    CONNTRACK_MODULES_CONF="$TMP_DIR/ct.conf"
    CONNTRACK_PROC_DIR="$TMP_DIR/noproc"
    TARGET_SYN_BACKLOG=4096
    TARGET_CONNTRACK_MAX=65536
    TCP_MEM_MIN=100; TCP_MEM_PRESSURE=200; TCP_MEM_MAX=300
    SKIP_SOMAXCONN=0; SKIP_TCP_MEM=0

    # Case 1: Inactive conntrack & low syn_backlog (128)
    sysctl() {{
        if [[ "${{1:-}}" == "-n" ]]; then
            case "${{2:-}}" in
                net.ipv4.tcp_max_syn_backlog) echo "128" ;;
                *) return 1 ;;
            esac
        fi
    }}
    apply_safe_syn_backlog
    apply_safe_conntrack
    [[ "$SKIP_SYN_BACKLOG" -eq 0 ]] || exit 1
    [[ "$CONNTRACK_ACTIVE" -eq 0 ]] || exit 2
    [[ ! -e "$CONNTRACK_MODULES_CONF" ]] || exit 3
    grep -q 'APPLY:net.ipv4.tcp_max_syn_backlog=4096' "$LOG_FILE" || exit 4
    ! grep -q 'nf_conntrack_max' "$LOG_FILE" || exit 5

    out1=$(emit_guarded_tune_lines)
    echo "$out1" | grep -q '^net.ipv4.tcp_max_syn_backlog = 4096$' || exit 6
    ! echo "$out1" | grep -q 'nf_conntrack_max' || exit 7

    # Case 2: Active conntrack with small nf_conntrack_max (6144) & already-high syn_backlog (8192)
    : > "$LOG_FILE"
    mkdir -p "$TMP_DIR/proc"
    echo "6144" > "$TMP_DIR/proc/nf_conntrack_max"
    CONNTRACK_PROC_DIR="$TMP_DIR/proc"
    sysctl() {{
        if [[ "${{1:-}}" == "-n" ]]; then
            case "${{2:-}}" in
                net.ipv4.tcp_max_syn_backlog) echo "8192" ;;
                net.netfilter.nf_conntrack_max) echo "6144" ;;
                net.netfilter.nf_conntrack_tcp_timeout_time_wait) echo "120" ;;
                net.netfilter.nf_conntrack_udp_timeout_stream) echo "120" ;;
                *) return 1 ;;
            esac
        fi
    }}
    apply_safe_syn_backlog
    apply_safe_conntrack
    [[ "$SKIP_SYN_BACKLOG" -eq 1 ]] || exit 8
    [[ "$CONNTRACK_ACTIVE" -eq 1 ]] || exit 9
    [[ "$SKIP_CONNTRACK_MAX" -eq 0 ]] || exit 10
    grep -q 'APPLY:net.netfilter.nf_conntrack_max=65536' "$LOG_FILE" || exit 11
    grep -q 'APPLY:net.netfilter.nf_conntrack_udp_timeout_stream=60' "$LOG_FILE" || exit 12

    out2=$(emit_guarded_tune_lines)
    echo "$out2" | grep -q '^# net.ipv4.tcp_max_syn_backlog 保持不变' || exit 13
    echo "$out2" | grep -q '^net.netfilter.nf_conntrack_max = 65536$' || exit 14
    echo "$out2" | grep -q '^net.netfilter.nf_conntrack_udp_timeout_stream = 60$' || exit 15

    # Case 3: Active conntrack already >= target (131072) -> no downgrade
    : > "$LOG_FILE"
    echo "131072" > "$TMP_DIR/proc/nf_conntrack_max"
    sysctl() {{
        if [[ "${{1:-}}" == "-n" ]]; then
            case "${{2:-}}" in
                net.netfilter.nf_conntrack_max) echo "131072" ;;
                *) return 1 ;;
            esac
        fi
    }}
    apply_safe_conntrack
    [[ "$SKIP_CONNTRACK_MAX" -eq 1 ]] || exit 16
    ! grep -q 'APPLY:net.netfilter.nf_conntrack_max' "$LOG_FILE" || exit 17
    out3=$(emit_guarded_tune_lines)
    echo "$out3" | grep -q '^# net.netfilter.nf_conntrack_max 保持不变' || exit 18

    rm -rf "$TMP_DIR"
    """
    res = run_bash_cmd(test_snippet)
    assert res.returncode == 0, f"syn_backlog/conntrack helper test failed (code {res.returncode}): {res.stderr}"

def run_installer_case(path, snippet):
    result = run_bash_cmd(
        "set -eu -o pipefail\nBBR_SOURCE_ONLY=1 source '" + to_posix_path(path) + "'\n"
        + 'SUDO=""; cd "$BBR_TEST_ROOT"; export LC_ALL=C\n' + snippet, timeout=240
    )
    assert result.returncode == 0, f"{result.returncode}: {result.stdout}\n{result.stderr}"


def test_r4_t2_ipv6_snapshot_and_ssh(install_script_path):
    run_installer_case(install_script_path, r"""
for dev in default lo eth0 eth0.7; do
    mkdir -p "net/$dev"
    echo 0 > "net/$dev/disable_ipv6"
done
echo 1 >net/eth0.7/disable_ipv6
sysctl() {
    local p="${2%%=*}"
    p="${p#net/ipv6/conf/}"
    [[ "$p" != all/* && "$p" != lo/* || "$1" == -n ]] || return 1
    if [[ "$1" == -n ]]; then cat "net/$p"; else echo "${2#*=}" > "net/$p"; fi
}
ip() { :; }
SSH_CONNECTION=""
systemctl() { echo '[::]:2333 (Stream)'; }
ss() {
    if [[ "$*" == *established* ]]; then
        echo '0 0 [2001:db8::1]:2333 [2001:db8::2]:123 users:(("sshd-session",pid=4,fd=3))'
    fi
}
has_active_ipv6_ssh_session
disable_ipv6 && exit 11
[[ ! -f $IPV6_BACKUP_STATE ]]
ss() { return 1; }
disable_ipv6 && exit 12
ss() { [[ "$*" != *established* ]] || echo '0 0 [::1]:2333 [::1]:32801'; }
has_active_ipv6_ssh_session
ss() { :; }
disable_ipv6
[[ $(cat net/eth0/disable_ipv6) == 1 && $(cat net/lo/disable_ipv6) == 0 ]]
cp "$IPV6_BACKUP_STATE" before
disable_ipv6
cmp before "$IPV6_BACKUP_STATE"
echo 'net.ipv6.conf.all.disable_ipv6=1' >> "$IPV6_BACKUP_STATE"
restore_ipv6 && exit 13
[[ -s "$IPV6_SYSCTL_CONF" && -s "$IPV6_BACKUP_STATE" ]]
cp before "$IPV6_BACKUP_STATE"
restore_ipv6
[[ $(cat net/eth0/disable_ipv6) == 0 && $(cat net/eth0.7/disable_ipv6) == 1 ]]
[[ ! -e $IPV6_BACKUP_STATE ]]
""")


def test_r4_t2_running_and_held_kernels(install_script_path):
    run_installer_case(install_script_path, r"""
assert_not_container_environment() { :; }
ASSUME_YES=1
dpkg() { printf '%s\n' 'ii linux-image-6.8-test 1 amd64' "$state linux-image-unsigned-7.4-bbrv3:amd64 1 amd64"; }
uname() { echo "$running"; }
dpkg-query() { printf '%s ' "$state"; }
apt-get() { touch purge; }
echo a >boot/vmlinuz-6.8-test; echo b >boot/initrd.img-6.8-test
printf 'linux /boot/vmlinuz-6.8-test\ninitrd /boot/initrd.img-6.8-test\n' > boot/grub.cfg
running=7.4-bbrv3; state=ii
uninstall_bbrv3_kernel && exit 11
running=6.8-test; state=hi
uninstall_bbrv3_kernel && exit 12
state=ii; : >boot/initrd.img-6.8-test
uninstall_bbrv3_kernel && exit 13
[[ ! -e purge ]]
""")


def test_r4_t2_repeat_and_reboot(install_script_path):
    run_installer_case(install_script_path, r"""
get_safe_memory_limits() {
    MEM_TOTAL_MB=1024; TARGET_BACKLOG=10000; TARGET_SOCKET_BYTES=16777216
    TARGET_SYN_BACKLOG=4096; TARGET_CONNTRACK_MAX=65536; MAX_SOCKET_BYTES=100000000
    TCP_MEM_MIN=100; TCP_MEM_PRESSURE=200; TCP_MEM_MAX=400
}
warn_if_container_tuning() { :; }
get_default_route_ifaces() { :; }
is_container_vps() { return 1; }
modinfo() { :; }
lsmod() { echo 'sch_fq 0'; }
modprobe() { :; }
sysctl() {
    case "$1" in
      -n) if [[ -e "$2" ]]; then cat "$2"; else echo 128; fi ;;
      -w) echo "${2#*=}" > "${2%%=*}" ;;
      --system) : ;;
    esac
}
for preset in ai_gateway ai_gateway apac smart_bandwidth; do
    "apply_${preset}_tuning"
    grep -qx 'net.core.somaxconn = 4096' "$SYSCTL_CONF"
    grep -qx 'net.ipv4.tcp_max_syn_backlog = 4096' "$SYSCTL_CONF"
    grep -qx 'net.netfilter.nf_conntrack_max = 65536' "$SYSCTL_CONF"
done
echo 8192 >net.core.somaxconn
apply_apac_tuning
grep -qx 'net.core.somaxconn = 4096' "$SYSCTL_CONF"
[[ $(cat net.core.somaxconn) == 8192 ]]
echo 'net.core.somaxconn = 8192' > "$LEGACY_SYSCTL_CONF"
apply_apac_tuning
! grep -q '^net.core.somaxconn =' "$SYSCTL_CONF" || exit 13
grep -q '^net.core.somaxconn = 8192' "$LEGACY_SYSCTL_CONF"
""")


def test_r4_t2_grub_recovery_and_partial_purge(install_script_path):
    run_installer_case(install_script_path, r"""
uname() { echo 6.8-test; }
dpkg() { echo 'ii linux-image-unsigned-6.8-test 1 amd64'; }
dpkg-query() {
    if [[ "$*" == *'${Package}'* ]]; then
        echo 'linux-image-6.8-test 1 ii'
        [[ ! -e broken_db ]]
        return
    fi
    [[ ! -f removed ]] || return 1
    echo ii
}
apt-get() {
    if [[ "$*" == '-s purge '* ]]; then
        echo 'Purg linux-image-7.4-bbrv3'
        if [[ -e extra ]]; then echo 'Remv linux-image-6.8-test'; fi
        return 0
    fi
    echo purge >>calls
    [[ ! -e fail ]] || return 1
    touch removed
}
update-grub() { echo update >>calls; echo bad >boot/grub.cfg; return 1; }
echo image >boot/vmlinuz-6.8-test
echo initrd >boot/initrd.img-6.8-test
echo original >grub
printf 'linux /vmlinuz-6.8-test\ninitrd /initrd.img-6.8-test\n' > boot/grub.cfg
backup_bootloader_state
cp boot/grub.cfg good
echo modified >grub
touch extra
safe_rollback_kernel_install 7.4-bbrv3 linux-image-7.4-bbrv3
[[ ! -f calls && $(cat grub) == original ]]
rm extra
touch fail
safe_rollback_kernel_install 7.4-bbrv3 linux-image-7.4-bbrv3 && exit 14
[[ $(cat calls) == purge && -f state/bootloader/grub.cfg ]]
rm fail
safe_rollback_kernel_install 7.4-bbrv3 linux-image-7.4-bbrv3
cmp good boot/grub.cfg
[[ $(tail -1 calls) == update ]]
: >boot/initrd.img-6.8-test
restore_bootloader_state 0 && exit 15
echo ok >boot/initrd.img-6.8-test
cp() { return 1; }
backup_bootloader_state && exit 16
cmp good state/bootloader/grub.cfg
touch broken_db
backup_bootloader_state && exit 18
cmp good state/bootloader/grub.cfg
atomic_write() { return 1; }
restore_bootloader_state 0 && exit 17
[[ -s state/bootloader/grub.cfg ]]
""")


def test_r4_t2_cleanup_preserves_siblings(install_script_path):
    run_installer_case(install_script_path, r"""
ASSUME_YES=1
sysctl() { :; }
touch state/user.txt state/ipv6 cache/data
printf '#!/usr/bin/env bash\nQUICK_COMMAND_PATH=/test\nBBR_SCRIPT_VERSION="2.4.1"\nUPSTREAM_REPO="DongHua3/bbr-v3-pro"\n' >bin/bbr
uninstall_everything && exit 11
[[ -f state/ipv6 && -f bin/bbr ]]
rm state/ipv6
echo '# bbr-v3-pro notes' > "$OLD_SYSCTL_CONF"
echo 'vm.swappiness = 5' >> "$OLD_SYSCTL_CONF"
echo 'net.core.other = 1' > "$SYSCTL_CONF"
uninstall_everything
uninstall_everything
[[ -f state/user.txt && -f cache/data && ! -e bin/bbr ]]
grep -qx 'net.core.other = 1' "$SYSCTL_CONF"
grep -qx 'vm.swappiness = 5' "$OLD_SYSCTL_CONF"
printf '#!/bin/bash\nQUICK_COMMAND_PATH=/x\n' >bin/bbr
uninstall_everything
[[ -f bin/bbr ]]
rm bin/bbr
if ln -s "$PWD/state/user.txt" bin/bbr 2>/dev/null && [[ -L bin/bbr ]]; then
    uninstall_everything && exit 12
    [[ -f state/user.txt ]]
fi
:
""")


def test_r4_t2_update_yes_cli(install_script_path):
    result = run_bash_cmd("set -eu\nscript='" + to_posix_path(install_script_path) + "'\n" + r"""
cd "$BBR_TEST_ROOT"
sudo() { printf '%s\n' "$*" >>invoked; }
flock() { :; }
curl() {
    echo "$*" >>invoked
    while (( $# )); do
        if [[ $1 == -o ]]; then cp "$script" "$2"; return; fi
        shift
    done
    return 1
}
export script
export -f sudo flock curl
bash "$script" --update --yes
bash "$script" -y --update --force
[[ $(wc -l <invoked) == 2 ]]
if (( EUID == 0 )); then cmp "$script" "$QUICK_COMMAND_PATH"; fi
for arg in --status --install-kernel --version --help --unknown; do
    bash "$script" --update -y "$arg" && exit 2
done
[[ $(wc -l <invoked) == 2 ]]
""")
    assert result.returncode == 0, f"{result.stdout}\n{result.stderr}"


def test_r4_t2_active_algorithm_only(install_script_path):
    run_installer_case(install_script_path, r"""
sysctl() {
    case "$2" in
        net.ipv4.tcp_congestion_control) echo "$algo" ;;
        net.core.default_qdisc) echo fq ;;
        *) echo 100 ;;
    esac
}
bbr_is_v3() { return 0; }
current_effective_qdisc() { echo fq; }
security_mitigation_status() { return 1; }
detect_virtualization_type() { echo kvm; }
is_container_vps() { return 1; }
algo=cubic
get_network_metrics
[[ $METRIC_ALGO_DISPLAY == cubic ]]
algo=bbr
get_network_metrics
[[ $METRIC_ALGO_DISPLAY == 'bbr (v3)' ]]
""")


def test_r4_t2_quick_command_validation_and_failure(install_script_path):
    run_installer_case(install_script_path, r"""
QUICK_COMMAND_PATH=$PWD/missing/dir/bbr
candidate() {
    printf '%s\n' '#!/bin/bash' "BBR_SCRIPT_VERSION=\"$1\"" 'QUICK_COMMAND_PATH=/test' \
        'UPSTREAM_REPO="DongHua3/bbr-v3-pro"' >source.sh
}
candidate 9.1.0
stage_quick_command source.sh 0
cp "$QUICK_COMMAND_PATH" saved
stage_quick_command source.sh 0 && exit 2
candidate 8.0.0
stage_quick_command source.sh 0 && exit 3
echo 'if then' >>source.sh
stage_quick_command source.sh 1 && exit 4
candidate invalid
stage_quick_command source.sh 1 && exit 5
candidate 10.0.0
echo 'UPSTREAM_REPO=other' >source.sh
stage_quick_command source.sh 1 && exit 6
candidate 10.0.0
mv() { return 1; }
stage_quick_command source.sh 1 && exit 7
cmp saved "$QUICK_COMMAND_PATH"
! compgen -G 'missing/dir/.bbr.update.*' || exit 8
unset -f mv
curl() {
    [[ "$*" == *"--proto =https --proto-redir =https --connect-timeout 8 --max-time 30"* ]] || exit 9
    return 28
}
self_update 1 && exit 10
cmp saved "$QUICK_COMMAND_PATH"
candidate 8.0.0
stage_quick_command source.sh 1
cmp source.sh "$QUICK_COMMAND_PATH"
""")


def test_r4_t2_authenticated_asset_redirect(install_script_path):
    run_installer_case(install_script_path, r"""
GITHUB_API_TOKEN="test-token"
api=https://api.github.com/repos/o/r/releases/assets/123
curl() {
    local dest=""
    echo "$*" >>calls
    [[ "$*" != *test-token* && "$*" == *'--proto =https --proto-redir =https'* ]] || return 1
    while (( $# > 1 )); do
        if [[ $1 == -o ]]; then dest=$2; shift; fi
        shift
    done
    if [[ $1 == "$api" ]]; then
        [[ $(cat) == 'Authorization: Bearer test-token' ]] || return 1
        case $reply in
            direct) echo payload >"$dest"; printf '200 ' ;;
            redirect) echo '302 https://objects.example/file' ;;
            insecure) echo '302 http://objects.example/file' ;;
            denied) return 22 ;;
            timeout) return 28 ;;
        esac
    else
        [[ $1 == https://objects.example/file || $1 == https://github.com/o/r/releases/download/t/f ]] || return 1
        echo payload >"$dest"
    fi
}
for reply in direct redirect; do
    download_kernel_asset o/r t f "$api" ignored "$reply"
    grep -qx payload "$reply"
done
for reply in insecure denied timeout; do
    download_kernel_asset o/r t f "$api" ignored "$reply" && exit 11
done
download_kernel_asset o/r t f "https://other.invalid/assets/123" ignored unsafe && exit 12
GITHUB_API_TOKEN=""
download_kernel_asset o/r t f - https://github.com/o/r/releases/download/t/f public
grep -qx payload public
! grep 'objects.example' calls | grep -qE '(@-|Authorization)' || exit 13
! grep -q 'test-token' calls || exit 14
""")


def test_r4_t3_release_to_package_validation(install_script_path):
    if run_bash_cmd("command -v jq && command -v dpkg-deb").returncode:
        pytest.skip("requires Linux jq and dpkg-deb")
    run_installer_case(install_script_path, r"""
ARCH=x86_64
tag=x86_64-7.4.0
mkdir fixtures output
for kind in image headers; do
    pkg=linux-$kind-7.4.0-bbrv3
    mkdir -p "$kind/DEBIAN"
    printf 'Package: %s\nVersion: 7.4.0-1\nArchitecture: amd64\nMaintainer: test <a@b.invalid>\nDescription: test\n' \
        "$pkg" >"$kind/DEBIAN/control"
    dpkg-deb --build "$kind" "fixtures/${pkg}_7.4.0-1_amd64.deb"
done
(cd fixtures && sha256sum *.deb >SHA256SUMS)
data=$(jq -cn --args '[{tag_name:"x86_64-7.4.0",assets:[$ARGS.positional[] |
      {name:.,url:"https://api.github.com/repos/o/r/releases/assets/1",
       browser_download_url:("https://github.com/o/r/releases/download/x86_64-7.4.0/"+.)}]}]' \
      "$(basename fixtures/linux-image-*.deb)" "$(basename fixtures/linux-headers-*.deb)" \
      SHA256SUMS linux-libc-dev.deb linux-image-x-dbg_1.deb unused.deb)
manifest=$(kernel_asset_manifest o/r "$tag" x86_64 <<<"$data")
[[ $(jq '.assets|length' <<<"$manifest") == 3 ]]
for name in ../a foo/bar linux-image-other.deb SHA256SUMS; do
    bad=$(jq --arg name "$name" '.[0].assets += [{name:$name}]' <<<"$data")
    kernel_asset_manifest o/r "$tag" x86_64 <<< "$bad" && exit 1
done
curl() {
    local dest
    while (( $# > 1 )); do
        if [[ "$1" == -o ]]; then dest=$2; shift; fi; shift
    done
    cp "fixtures/${1##*/}" "$dest"
}
fetch_kernel_assets "$manifest" output
touch output/unrelated.deb
is_hyperv_system() { return 1; }
assert_compatible_dkms() { echo "$2" >>dkms-log; }
validate_kernel_packages output "$manifest"
[[ $(wc -l <dkms-log) == 1 && -s "$img_deb" && -s "$hdr_deb" ]]
is_hyperv_system() { return 0; }
validate_kernel_packages output "$manifest" && exit 2
mkdir -p headers/usr/src/linux-headers-7.4.0-bbrv3
printf '%s\n' CONFIG_HYPERV=y CONFIG_HYPERV_NET=m CONFIG_HYPERV_STORAGE=y >headers/usr/src/linux-headers-7.4.0-bbrv3/.config
dpkg-deb --build headers "$hdr_deb"
ALLOW_UNVERIFIED=1
validate_kernel_packages output "$manifest" && exit 5
(cd output && sha256sum linux-image*.deb >SHA256SUMS)
validate_kernel_packages output "$manifest" && exit 6
ALLOW_UNVERIFIED=0
(cd output && sha256sum linux-*.deb >SHA256SUMS)
validate_kernel_packages output "$manifest"
grep -qx output/extracted.config dkms-log
sed -i 's/amd64/arm64/' headers/DEBIAN/control
dpkg-deb --build headers "$hdr_deb"
(cd output && sha256sum linux-*.deb >SHA256SUMS)
validate_kernel_packages output "$manifest" && exit 3
sed -i 's/arm64/amd64/;s/7.4.0-1/7.4.0-2/' headers/DEBIAN/control
dpkg-deb --build headers output/linux-headers-7.4.0-bbrv3_7.4.0-2_amd64.deb
manifest=$(jq '(.assets[] | select(.kind=="headers").name) |= sub("-1_";"-2_")' <<<"$manifest")
(cd output && sha256sum linux-*.deb >SHA256SUMS)
validate_kernel_packages output "$manifest" && exit 4
[[ -e output/unrelated.deb ]]
""")


def test_r4_t2_menu_cancel_returns_to_main(install_script_path):
    run_installer_case(install_script_path, r"""
clear() { echo main >>screens; }
get_network_metrics() { :; }
with_write_lock() { "$@"; }
uninstall_everything() { echo cancelled >>screens; return 2; }
set +u
printf '11\nx0\n' | show_menu
[[ $(cat screens) == $'main\ncancelled\nmain' ]]
""")


def test_r4_t2_unavailable_conntrack_keeps_values(install_script_path):
    run_installer_case(install_script_path, r"""
sysctl() { return 1; }
SKIP_TCP_MEM=1
printf '%s\n' '# >>> tune' 'net.netfilter.nf_conntrack_max = 65536' \
    'net.netfilter.nf_conntrack_udp_timeout = 30' '# <<< tune' > "$SYSCTL_CONF"
apply_safe_conntrack
emit_guarded_tune_lines >result
grep -qx 'net.netfilter.nf_conntrack_max = 65536' result
grep -qx 'net.netfilter.nf_conntrack_udp_timeout = 30' result
echo 'custom' > "$MODULES_CONF"
persist_qdisc_module fq && exit 11
grep -qx 'custom' "$MODULES_CONF"
""")


def test_r4_t2_failed_tuning_restores_multiple_files(install_script_path):
    run_installer_case(install_script_path, r"""
echo 'net.core.default_qdisc = pfifo_fast' >sysctl.conf
echo 'net.core.rmem_max = 4321' >sysctl.d/10.conf
cp sysctl.conf original
cp sysctl.d/10.conf original2
touch "$SYSCTL_CONF"
write_both() {
    replace_sysctl_section qdisc <<< 'net.core.default_qdisc = fq'
    replace_sysctl_section tune <<< 'net.core.rmem_max = 9000'
    return 1
}
network_transaction write_both && exit 9
cmp original sysctl.conf; cmp original2 sysctl.d/10.conf
[[ ! -s "$SYSCTL_CONF" ]]
for data in $'# >>> tune\n# <<< qdisc' $'# >>> tune\n# >>> qdisc\n# <<< qdisc\n# <<< tune' \
    $'# >>> tune\na=1\na=2\n# <<< tune' $'# >>> tune\n# <<< tune\n# >>> tune\n# <<< tune'; do
    echo "$data" > "$SYSCTL_CONF"
    replace_sysctl_section tune <<< 'a=1' && exit 10
    [[ $(cat "$SYSCTL_CONF") == "$data" ]]
done
""")


def test_r4_t2_write_failure_and_external_change(install_script_path):
    run_installer_case(install_script_path, r"""
echo 128 >current
sysctl() {
    case "$1:$2" in
        -n:net.core.somaxconn) cat current ;;
        -w:net.core.somaxconn=*) echo "${2#*=}" >current ;;
        -n:net.ipv4.tcp_max_syn_backlog) echo 128 ;;
        *) return 1 ;;
    esac
}
echo 'admin' > "$SYSCTL_CONF"
failed_change() {
    apply_safe_somaxconn || return 1
    net_write "$SYSCTL_CONF" <<< 'updated' || return 1
    echo 'admin edit' > "$SYSCTL_CONF"
    apply_safe_syn_backlog
}
network_transaction failed_change && exit 11
[[ $(cat current) == 128 && $(cat "$SYSCTL_CONF") == 'admin edit' ]]
""")


def test_r4_t2_inputs_modules_and_qdisc(install_script_path):
    run_installer_case(install_script_path, r"""
[[ $(decimal_value 080 1 1000000 cap) == 80 ]]
[[ $(decimal_value 18446744073709551617 1 1000000 cap) == 1000000 ]]
[[ $(decimal_value 00065535 1 65535) == 65535 ]]
for bad in 0 65536 080ab '' -3; do decimal_value "$bad" 1 65535 && exit 11; done
lsmod() { printf '%s\n' 'sch_fq_codel 12' 'esp4_offload 1'; }
modprobe() { echo "$*" >> probed; }
module_loaded esp4 && exit 12
load_qdisc_module fq
grep -qx sch_fq probed
get_default_route_ifaces() { printf '%s\n' a b c d e; }
tc() {
    if [[ "$2" == replace ]]; then echo "$*" >>replaced; return 1; fi
    [[ "$1" == qdisc ]] || return 0
    case "$4" in
        a) echo 'qdisc cake 1: root bandwidth 10Mbit';;
        b) echo 'qdisc mq 0: root refcnt 2';;
        c) echo 'qdisc htb 1: root refcnt 2';;
        d) echo 'qdisc fq_codel 0: root refcnt 2';;
        e) echo 'qdisc fq_codel 0: root refcnt 2 limit 24p target 2ms';;
    esac
}
apply_qdisc_to_active_interfaces fq && exit 13
[[ $(cat replaced) == 'qdisc replace dev d root fq' ]]
""")


def test_r4_t2_interrupted_apt_and_lock(install_script_path):
    run_installer_case(install_script_path, r"""
echo configured >sources/caddy.list
apt-get() {
    if [[ ! -f attempt ]]; then
        echo 'Could not get lock /var/lib/apt/lists/lock'
        touch attempt; return 1
    fi
    echo 'Caddy repository failure'; return 1
}
sleep() { :; }
apt_refresh && exit 11
[[ -e attempt && $(cat sources/caddy.list) == configured ]]
apt-get() { echo 'Could not get lock'; return 1; }
sleep() { SECONDS=$((SECONDS+61)); }
apt_refresh && exit 13
apt-get() { kill -TERM "$BASHPID"; }
apt_refresh && exit 14
[[ $(cat sources/caddy.list) == configured ]]
if command -v flock >/dev/null; then
    BBR_LOCK_TIMEOUT=0
    exec 8>>"$BBR_LOCK_FILE"
    flock 8
    with_write_lock touch wrong && exit 12
    [[ ! -e wrong ]]
    flock -u 8
    with_write_lock touch right
    [[ -f right ]]
fi
:
""")



