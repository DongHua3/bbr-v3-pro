import sys
import pytest
from pathlib import Path

# Add project root to sys.path so tests.* can be imported cleanly
root_dir = Path(__file__).resolve().parent.parent
if str(root_dir) not in sys.path:
    sys.path.insert(0, str(root_dir))

@pytest.fixture(autouse=True)
def isolate_host(monkeypatch, tmp_path, request):
    """Redirect installer state before sourcing it, even in nested bash invocations."""
    for key in ("GITHUB_TOKEN", "GH_TOKEN", "GITHUB_API_TOKEN", "BASH_ENV"):
        monkeypatch.delenv(key, raising=False)
    if request.path.name not in {"test_r4_install_script.py", "test_adversarial_stress.py"}:
        yield
        return
    from tests.e2e.test_helpers import to_posix_path

    root = tmp_path / "host"
    root.mkdir()
    for key, rel in {
        "SYSCTL_D_DIR": "sysctl.d", "SYSCTL_CONF": "sysctl.d/tuning.conf",
        "OLD_SYSCTL_CONF": "old.conf", "LEGACY_SYSCTL_CONF": "sysctl.conf",
        "IPV6_SYSCTL_CONF": "ipv6.conf", "IPV6_BACKUP_STATE": "state/ipv6",
        "IPV6_CONF_DIR": "net", "MODULES_CONF": "modules", "CONNTRACK_MODULES_CONF": "ct",
        "CONNTRACK_PROC_DIR": "proc", "HY2_CACHE_DIR": "cache", "BBR_LOCK_FILE": "lock",
        "BOOT_DIR": "boot", "GRUB_CFG_PATH": "boot/grub.cfg", "GRUB_DEFAULT_PATH": "grub",
        "BOOTLOADER_BACKUP_DIR": "state/bootloader", "FSTAB_PATH": "fstab",
        "SSHD_CONFIG_PATH": "sshd_config", "SSHD_CONFIG_D_DIR": "ssh.d",
        "QUICK_COMMAND_PATH": "bin/bbr", "SECURITY_MODPROBE_CONF": "security",
        "APT_SOURCES_DIR": "sources", "BBR_TEST_ROOT": ".", "TMPDIR": "tmp",
    }.items():
        monkeypatch.setenv(key, to_posix_path(root / rel))
    for name in ("tmp", "boot", "state", "sysctl.d", "sources", "bin", "cache", "net"):
        (root / name).mkdir()
    guard = root / "guard.sh"
    guard.write_text(r"""
for bin in reboot shutdown update-grub apt-get dpkg dpkg-query modprobe tc sysctl sudo wget curl; do
    if ! declare -F "$bin" >/dev/null; then
        eval "$bin() { echo blocked:$bin >> \"\$BBR_TEST_ROOT/blocked\"; return 97; }"
    fi
done
systemctl() { return 1; }
rm() {
    local arg root
    root=$(realpath "$(dirname "$BBR_TEST_ROOT")")
    for arg; do
        [[ "$arg" == -* ]] && continue
        case "$(realpath -m -- "$arg")" in
          "$root"/*) ;;
          *) echo "outside cleanup: $arg" >> "$BBR_TEST_ROOT/blocked"; return 97;;
        esac
    done
    command rm "$@"
}
""", encoding="utf-8")
    monkeypatch.setenv("BASH_ENV", guard.as_posix())
    yield
    assert not (root / "blocked").exists(), (root / "blocked").read_text()
