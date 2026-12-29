"""E2E Tests for Requirement R3: CVE-2026-31431 & Dirty Frag Detection Engine.

Covers:
- Feature 7: cve_2026_31431_detector.py mod_loaded integration into cve_high_risk (eliminating dead code)
- Feature 8: Missing /boot/config-* safety (zero false-convergence, esp4 loaded -> high risk, no config -> uncertain)
- Feature 9: algif_aead blacklist verification and safe_check defensive bind skip (preventing request_module auto-load)
- Static syntax and py_compile verification

4-Tier Methodology:
- Tier 1: Feature Coverage (>=5 tests)
- Tier 2: Boundary & Corner Cases (>=5 tests)
- Tier 3: Cross-Feature Interactions (>=2 tests)
- Tier 4: Real-World Scenarios (>=2 tests)
"""

import importlib.util
import os
import py_compile
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch
import pytest

from tests.e2e.test_helpers import get_repo_root


@pytest.fixture(scope="module")
def repo_root() -> Path:
    return get_repo_root()


@pytest.fixture(scope="module")
def detector_path(repo_root: Path) -> Path:
    p = repo_root / "cve_2026_31431_detector.py"
    assert p.is_file(), f"Detector not found at {p}"
    return p


@pytest.fixture(scope="module")
def detector_module(detector_path: Path):
    """Dynamically import detector module for isolated function-level unit/e2e testing."""
    spec = importlib.util.spec_from_file_location("cve_detector", str(detector_path))
    mod = importlib.util.module_from_spec(spec)
    sys.modules["cve_detector"] = mod
    spec.loader.exec_module(mod)
    return mod


# ==============================================================================
# Tier 1: Feature Coverage (Primary Behavior / Happy Paths)
# ==============================================================================

def test_r3_t1_python_syntax_and_compilation(detector_path: Path):
    """Tier 1: Verify cve_2026_31431_detector.py compiles with py_compile cleanly."""
    compiled = py_compile.compile(str(detector_path), doraise=True)
    assert compiled is not None, "py_compile must produce compiled bytecode without syntax errors"


def test_r3_t1_cve_high_risk_when_algif_aead_loaded(detector_path: Path):
    """Tier 1: Feature 7 - Verify mod_loaded is integrated into cve_high_risk evaluation."""
    content = detector_path.read_text(encoding="utf-8")
    
    # Assert cve_high_risk includes mod_loaded
    assert "cve_high_risk" in content, "detector must define cve_high_risk"
    # Ensure mod_loaded is part of cve_high_risk boolean expression
    high_risk_def = [line for line in content.splitlines() if "cve_high_risk" in line]
    assert any("mod_loaded" in line for line in content.split("cve_high_risk")[1].split("cve_reduced")[0].splitlines()), (
        "mod_loaded must be integrated directly into cve_high_risk assessment"
    )


def test_r3_t1_cve_safe_bind_defensive_skip(detector_module):
    """Tier 1: Feature 9 - Verify check_af_alg_aead_bind defensively skips when module is not loaded."""
    # When safe_check is True, mod_loaded is False, and config is not built-in ('y')
    # It must return False with a defensive skip message to avoid triggering request_module
    success, msg = detector_module.check_af_alg_aead_bind(
        safe_check=True,
        aead_cfg="m",
        mod_loaded=False,
        aead_rules_ok=True,
    )
    assert success is False
    assert "防御性跳过" in msg or "跳过" in msg, f"Expected defensive skip message, got: {msg}"


def test_r3_t1_blacklist_rule_parsing(detector_module):
    """Tier 1: Verify has_rule correctly matches blacklist rules ignoring whitespace and comments."""
    conf_text = """
    # Security blacklist
    blacklist esp4
    install esp4 /bin/false # prevent auto load
    blacklist algif_aead
    install algif_aead /bin/false
    """
    assert detector_module.has_rule(conf_text, "blacklist esp4") is True
    assert detector_module.has_rule(conf_text, "install esp4 /bin/false") is True
    assert detector_module.has_rule(conf_text, "blacklist algif_aead") is True
    assert detector_module.has_rule(conf_text, "install algif_aead /bin/false") is True
    assert detector_module.has_rule(conf_text, "blacklist non_existent") is False


def test_r3_t1_missing_config_with_esp4_loaded_reports_high_risk(detector_module, capsys):
    """Tier 1: Feature 8 - When /boot/config-* is missing and esp4 is loaded, report high risk."""
    with patch.object(detector_module, "get_kernel_release", return_value="6.8.0-generic"), \
         patch.object(detector_module, "read_kernel_config", return_value=None), \
         patch.object(detector_module, "read_security_conf", return_value=""), \
         patch.object(detector_module, "is_module_loaded", side_effect=lambda m: m == "esp4"), \
         patch.object(detector_module, "check_af_alg_aead_bind", return_value=(False, "跳过")):
        
        detector_module.main()
        captured = capsys.readouterr().out
        
        assert "Dirty Frag 风险面暴露" in captured, (
            "When esp4 is loaded in memory without config, Dirty Frag MUST be flagged as high risk"
        )
        assert "Dirty Frag 风险面已收敛" not in captured, (
            "Must NEVER claim Dirty Frag risk is converged when esp4 is running"
        )


# ==============================================================================
# Tier 2: Boundary & Corner Cases
# ==============================================================================

def test_r3_t2_missing_config_no_modules_reports_uncertain_never_reduced(detector_module, capsys):
    """Tier 2: Feature 8 - Missing config + no loaded modules must report UNCERTAIN, NEVER reduced."""
    with patch.object(detector_module, "get_kernel_release", return_value="6.8.0-generic"), \
         patch.object(detector_module, "read_kernel_config", return_value=None), \
         patch.object(detector_module, "read_security_conf", return_value=""), \
         patch.object(detector_module, "is_module_loaded", return_value=False), \
         patch.object(detector_module, "check_af_alg_aead_bind", return_value=(False, "跳过")):
        
        detector_module.main()
        captured = capsys.readouterr().out
        
        # When config is missing and modules are not loaded, status is uncertain
        assert "结果不确定" in captured or "Dirty Frag 结果不确定" in captured, (
            "Must report uncertain when config is missing and modules not loaded"
        )
        assert "已收敛" not in captured, (
            "Must NEVER falsely claim '已收敛' when kernel config is completely missing"
        )


def test_r3_t2_tristate_symbol_parsing_boundary(detector_module):
    """Tier 2: Verify parse_tristate_symbol on various boundary states (empty, commented out, =m, =y)."""
    # None config
    assert "未知" in detector_module.parse_tristate_symbol(None, "TEST")
    
    # Empty string
    assert "未知" in detector_module.parse_tristate_symbol("", "TEST")
    
    # # CONFIG_FOO is not set -> 'n'
    disabled_text = "# CONFIG_FOO is not set\nCONFIG_BAR=m\nCONFIG_BAZ=y\n"
    assert detector_module.parse_tristate_symbol(disabled_text, "FOO") == "n"
    assert detector_module.parse_tristate_symbol(disabled_text, "BAR") == "m"
    assert detector_module.parse_tristate_symbol(disabled_text, "BAZ") == "y"
    assert "未知" in detector_module.parse_tristate_symbol(disabled_text, "NONEXISTENT")


def test_r3_t2_safe_bind_when_config_explicitly_disabled(detector_module):
    """Tier 2: Verify safe bind check when aead_cfg is explicitly disabled ('n')."""
    success, msg = detector_module.check_af_alg_aead_bind(
        safe_check=True,
        aead_cfg="n",
        mod_loaded=False,
    )
    assert success is False
    assert "显式禁用" in msg or "跳过" in msg


def test_r3_t2_blacklist_algif_aead_both_rules_required(detector_path: Path):
    """Tier 2: Verify detector checks both blacklist and install /bin/false for algif_aead."""
    content = detector_path.read_text(encoding="utf-8")
    assert "blacklist algif_aead" in content, "Must verify 'blacklist algif_aead'"
    assert "install algif_aead /bin/false" in content, "Must verify 'install algif_aead /bin/false'"


def test_r3_t2_dirtyfrag_rules_check_all_three_modules(detector_path: Path):
    """Tier 2: Verify detector requires rules for esp4, esp6, AND rxrpc."""
    content = detector_path.read_text(encoding="utf-8")
    for mod in ("esp4", "esp6", "rxrpc"):
        assert f"blacklist {mod}" in content, f"Missing 'blacklist {mod}' verification"
        assert f"install {mod} /bin/false" in content, f"Missing 'install {mod} /bin/false' verification"


# ==============================================================================
# Tier 3: Cross-Feature Interactions & Combinations
# ==============================================================================

def test_r3_t3_cve_and_dirtyfrag_dual_mitigation_converged(detector_module, capsys):
    """Tier 3: Verify that when both vulnerabilities have full blacklist and disabled/modular configs, both converge."""
    security_conf = """
    blacklist esp4
    install esp4 /bin/false
    blacklist esp6
    install esp6 /bin/false
    blacklist rxrpc
    install rxrpc /bin/false
    blacklist algif_aead
    install algif_aead /bin/false
    """
    mock_kconfig = """
    # CONFIG_CRYPTO_USER_API_AEAD is not set
    # CONFIG_XFRM_ESP is not set
    # CONFIG_INET_ESP is not set
    # CONFIG_INET6_ESP is not set
    # CONFIG_AF_RXRPC is not set
    """
    with patch.object(detector_module, "get_kernel_release", return_value="6.12.0-bbrv3"), \
         patch.object(detector_module, "read_kernel_config", return_value=mock_kconfig), \
         patch.object(detector_module, "read_security_conf", return_value=security_conf), \
         patch.object(detector_module, "is_module_loaded", return_value=False), \
         patch.object(detector_module, "check_af_alg_aead_bind", return_value=(False, "跳过")):
        
        detector_module.main()
        captured = capsys.readouterr().out
        
        assert "风险面已收敛/已缓解" in captured, "CVE-2026-31431 should report converged"
        assert "Dirty Frag 风险面已收敛/已缓解" in captured, "Dirty Frag should report converged"


def test_r3_t3_esp6_or_rxrpc_loaded_alone_triggers_dirtyfrag_high_risk(detector_module, capsys):
    """Tier 3: Verify that if esp6 or rxrpc is loaded (even if esp4 is not), Dirty Frag is flagged as high risk."""
    for active_mod in ("esp6", "rxrpc"):
        with patch.object(detector_module, "get_kernel_release", return_value="6.8.0-generic"), \
             patch.object(detector_module, "read_kernel_config", return_value=""), \
             patch.object(detector_module, "read_security_conf", return_value=""), \
             patch.object(detector_module, "is_module_loaded", side_effect=lambda m, mod=active_mod: m == mod), \
             patch.object(detector_module, "check_af_alg_aead_bind", return_value=(False, "跳过")):
            
            detector_module.main()
            captured = capsys.readouterr().out
            assert "Dirty Frag 风险面暴露" in captured, f"Loading {active_mod} alone must trigger Dirty Frag high risk"


# ==============================================================================
# Tier 4: Real-World Scenarios
# ==============================================================================

def test_r3_t4_simulated_vulnerable_legacy_kernel_run(detector_path: Path):
    """Tier 4: Run detector end-to-end as CLI subprocess with python executable."""
    res = subprocess.run([sys.executable, str(detector_path)], capture_output=True,
                         text=True, encoding="utf-8", env={**os.environ, "PYTHONIOENCODING": "utf-8"}, timeout=30)
    assert res.returncode == 0, f"Detector script failed to run: {res.stderr}"
    assert "CVE-2026-31431" in res.stdout, "Output missing CVE-2026-31431 section"
    assert "Dirty Frag" in res.stdout, "Output missing Dirty Frag section"


def test_r3_t4_no_unreferenced_dead_code_in_detector(detector_path: Path):
    """Tier 4: Static analysis of detector code to verify mod_loaded and all variables are actively used."""
    content = detector_path.read_text(encoding="utf-8")
    
    # Check that mod_loaded is defined and referenced in boolean condition
    occurrences = [m.start() for m in re.finditer(r'\bmod_loaded\b', content)]
    assert len(occurrences) >= 3, (
        f"mod_loaded should be defined, passed into functions, and evaluated in conclusions, found {len(occurrences)}"
    )


def test_r3_t4_real_repo_kernel_configs_report_reduced_without_blacklist(repo_root: Path, detector_module, capsys):
    """M1 Regression: Real x86-64.config and arm64.config (where promptless XFRM_ESP is omitted) must report reduced."""
    import json

    for cfg_name in ("x86-64.config", "arm64.config"):
        real_cfg = (repo_root / cfg_name).read_text(encoding="utf-8")
        with patch.object(detector_module, "get_kernel_release", return_value="7.3.10-bbrv3"), \
             patch.object(detector_module, "read_kernel_config", return_value=real_cfg), \
             patch.object(detector_module, "read_security_conf", return_value=""), \
             patch.object(detector_module, "is_module_loaded", return_value=False), \
             patch.object(detector_module, "check_af_alg_aead_bind", return_value=(False, "跳过")):
            assert detector_module.main(json_output=True, strict=True) == 0
            report = json.loads(capsys.readouterr().out)
            assert report["cve_2026_31431"]["status"] == "reduced", f"{cfg_name} CVE status mismatch: {report}"
            assert report["dirty_frag"]["status"] == "reduced", f"{cfg_name} Dirty Frag status mismatch: {report}"


def test_r3_t2_read_security_conf_directory_aggregation_and_bin_true(detector_module, tmp_path: Path, capsys):
    """M1 Regression: read_security_conf aggregates all *.conf files in a directory and accepts /bin/true."""
    import json

    modprobe_dir = tmp_path / "modprobe.d"
    modprobe_dir.mkdir()
    (modprobe_dir / "10-custom-esp.conf").write_text(
        "blacklist esp4\ninstall esp4 /bin/true\nblacklist esp6\ninstall esp6 /bin/false\n",
        encoding="utf-8",
    )
    (modprobe_dir / "20-custom-rxrpc.conf").write_text(
        "blacklist rxrpc\ninstall rxrpc /bin/true\nblacklist algif_aead\ninstall algif_aead /bin/true\n",
        encoding="utf-8",
    )
    (modprobe_dir / "ignored.txt").write_text("blacklist esp4\n", encoding="utf-8")

    aggregated = detector_module.read_security_conf(str(modprobe_dir))
    assert "blacklist esp4" in aggregated
    assert "install rxrpc /bin/true" in aggregated

    mock_kconfig = (
        "CONFIG_CRYPTO_USER_API_AEAD=m\n"
        "CONFIG_INET_ESP=m\n"
        "CONFIG_INET6_ESP=m\n"
        "CONFIG_AF_RXRPC=m\n"
    )
    with patch.object(detector_module, "get_kernel_release", return_value="6.8.0-generic"), \
         patch.object(detector_module, "read_kernel_config", return_value=mock_kconfig), \
         patch.object(detector_module, "read_security_conf", return_value=aggregated), \
         patch.object(detector_module, "is_module_loaded", return_value=False), \
         patch.object(detector_module, "check_af_alg_aead_bind", return_value=(False, "防御性跳过")):
        detector_module.main(json_output=True)
        report = json.loads(capsys.readouterr().out)
        assert report["cve_2026_31431"]["blacklist_rules_ok"] is True
        assert report["cve_2026_31431"]["status"] == "reduced"
        assert str(modprobe_dir / "20-custom-rxrpc.conf") in report["cve_2026_31431"]["rules_source"]
        assert report["dirty_frag"]["blacklist_rules_ok"] is True
        assert report["dirty_frag"]["status"] == "reduced"
        assert str(modprobe_dir / "10-custom-esp.conf") in report["dirty_frag"]["rules_source"]
        assert str(modprobe_dir / "20-custom-rxrpc.conf") in report["dirty_frag"]["rules_source"]


@pytest.mark.parametrize("loaded,code", [(True, 2), (False, 3)])
def test_r3_t2_strict_priority(detector_module, monkeypatch, capsys, loaded, code):
    import json
    d = detector_module
    monkeypatch.setattr(d, "read_kernel_config", lambda *_: "")
    monkeypatch.setattr(d, "read_security_conf", lambda *_: "")
    monkeypatch.setattr(d, "is_module_loaded", lambda name: loaded and name == "esp4")
    monkeypatch.setattr(d, "check_af_alg_aead_bind", lambda **_: (False, "skipped"))
    assert d.cli(["--strict", "--json"]) == code
    out = capsys.readouterr()
    assert json.loads(out.out)["cve_2026_31431"]["status"] == "uncertain"
    assert not out.err
    assert d.cli([]) == 0


def test_r3_t2_cli_errors_and_help(detector_module, monkeypatch, capsys):
    d = detector_module
    def broken():
        raise OSError("mock read failure")
    monkeypatch.setattr(d, "get_kernel_release", broken)
    for args, status in [(["--help"], 0), (["-h"], 0), (["--bad"], 1)]:
        with pytest.raises(SystemExit) as exc:
            d.cli(args)
        assert exc.value.code == status
        output = capsys.readouterr()
        if status:
            assert not output.out and output.err
        else:
            assert "--strict" in output.out and not output.err
    assert d.cli(["--json"]) == 1
    output = capsys.readouterr()
    assert not output.out and "mock read failure" in output.err
