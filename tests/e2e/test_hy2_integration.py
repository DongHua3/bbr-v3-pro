"""Exercise the bbr/Hy2 boundary without firewall access, root or network."""

import hashlib
import json
import re
from pathlib import Path

import pytest

from tests.e2e.test_helpers import get_repo_root, run_bash_cmd


TOOL = b"""#!/usr/bin/env bash
if [[ $# == 0 ]]; then echo HY2_MENU; exit 0; fi
if [[ $1 == --check && $2 == --json ]]; then echo '{"hy2_inbounds":[]}'; exit 0; fi
printf '%s\\n' "$@"
if [[ $1 == --monitor ]]; then exit 23; fi
"""


@pytest.fixture
def sandbox(tmp_path: Path):
    source = (get_repo_root() / "install.sh").read_text(encoding="utf-8")
    assert re.search(r'^HY2_REV="[0-9a-f]{40}"$', source, re.M)
    assert re.search(r'^HY2_SHA256="[0-9a-f]{64}"$', source, re.M)
    # Change only the pins and fixed system paths in a temporary test copy.
    for key, value in {
        "HY2_SHA256": hashlib.sha256(TOOL).hexdigest(),
        "HY2_STANDALONE": "./standalone",
        "HY2_CACHE_DIR": "./private cache",
    }.items():
        source, count = re.subn(rf'^{key}="[^"]+"$', f'{key}="{value}"', source, flags=re.M)
        assert count == 1
    (tmp_path / "bbr").write_bytes(source.encode())
    (tmp_path / "fixture").write_bytes(TOOL)
    work = tmp_path / "work"
    work.mkdir()

    def run(cmd, download="offline"):
        env = {"DOWNLOAD": download}
        prelude = r'''
        export TMPDIR="$PWD/work"
        python3() { return 0; }
        apt-get() { touch apt-ran; return 99; }
        curl() {
            local out url
            while (( $# )); do
                case "$1" in
                    -o) out="$2"; shift ;;
                    https://*) url="$1" ;;
                esac
                shift
            done
            echo "$url" >> requests
            case "$DOWNLOAD" in
                fallback)
                    [[ "$url" == https://api.github.com/* ]] || return 22
                    cp fixture "$out" ;;
                bad) echo 'touch unverified-ran' > "$out" ;;
                *) return 22 ;;
            esac
        }
        export -f python3 apt-get curl
        '''
        result = run_bash_cmd(prelude + "\n" + cmd, cwd=tmp_path, env=env)
        assert not (tmp_path / "apt-ran").exists()
        assert not (tmp_path / "unverified-ran").exists()
        assert not list(work.iterdir())
        return result

    return run


def test_standalone_passthrough_and_exit_status(tmp_path, sandbox):
    (tmp_path / "standalone").write_bytes(TOOL)
    result = sandbox("bash bbr hy2 --help")
    assert result.returncode == 0 and result.stdout.strip() == "--help"
    result = sandbox("bash bbr --hy2 --monitor --main-port 8443")
    assert result.returncode == 23
    assert result.stdout.splitlines() == ["--monitor", "--main-port", "8443"]
    result = sandbox("bash bbr hy2 --apply --hop-ports '40000-40100, 41000' --dry-run")
    assert result.returncode == 0
    assert result.stdout.splitlines() == ["--apply", "--hop-ports", "40000-40100, 41000", "--dry-run"]
    assert not (tmp_path / "requests").exists()


def test_pinned_api_fallback_and_json(tmp_path, sandbox):
    result = sandbox("bash bbr hy2 --check --json", "fallback")
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == {"hy2_inbounds": []}
    raw, api = (tmp_path / "requests").read_text().splitlines()
    rev = re.search(r"/([0-9a-f]{40})/hy2_hop_tool.sh$", raw)[1]
    assert api.endswith(f"/contents/hy2_hop_tool.sh?ref={rev}")
    assert not (tmp_path / "private cache").exists()


def test_unverified_copies_never_run(tmp_path, sandbox):
    invalid = b"touch unverified-ran\n"
    standalone = tmp_path / "standalone"
    standalone.write_bytes(invalid)
    cache = tmp_path / "private cache"
    cache.mkdir()
    (cache / "hy2_hop_tool.sh").write_bytes(invalid)
    result = sandbox("bash bbr hy2 --check", "bad")
    assert result.returncode != 0 and "SHA-256" in result.stderr
    assert standalone.read_bytes() == invalid
    assert (cache / "hy2_hop_tool.sh").read_bytes() == invalid


def test_cache_and_menu_return(tmp_path, sandbox):
    result = sandbox(r'''
        BBR_SOURCE_ONLY=1 source ./bbr
        cache_hy2 fixture || exit 1
        clear() { :; }
        get_network_metrics() { :; }
        set +u
        printf '16\n0\n' | show_menu
    ''')
    assert result.returncode == 0, result.stderr
    assert result.stdout.count("HY2_MENU") == 1
    assert result.stdout.count("3x-ui Hysteria2") == 2
    assert not (tmp_path / "requests").exists()
    assert (tmp_path / "private cache" / "hy2_hop_tool.sh").read_bytes() == TOOL


@pytest.mark.parametrize("args", [
    "--check --uninstall", "--json --apply", "--apply --monitor",
    "--un", "--update", "--check --uninstall-all",
])
def test_ambiguous_actions_rejected_before_download(tmp_path, sandbox, args):
    result = sandbox(f"bash bbr hy2 {args}")
    assert result.returncode != 0
    assert not (tmp_path / "requests").exists()
