#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Master E2E Test Suite Runner for bbr-v3-pro.

Executes all opaque-box requirements-driven tests across:
- R1: CI/CD Pipeline & Build Scripts (test_r1_cicd_build.py)
- R2: Kernel Configurations & Hyper-V Support (test_r2_hyperv_config.py)
- R3: CVE-2026-31431 & Dirty Frag Detection Engine (test_r3_cve_detector.py)
- Hy2: Hysteria2 integration (test_hy2_integration.py)
- R4: install.sh Management Script & Network Tuning (test_r4_install_script.py)

Organizes execution and reports along the 4-Tier Methodology:
- Tier 1: Feature Coverage (Primary Behavior / Happy Paths)
- Tier 2: Boundary & Corner Cases
- Tier 3: Cross-Feature Interactions & Combinations
- Tier 4: Real-World Scenarios & Workflows
"""

import argparse
import re
import sys
import time
from pathlib import Path
from typing import Dict, List
import pytest


repo_root = Path(__file__).resolve().parent.parent.parent
if str(repo_root) not in sys.path:
    sys.path.insert(0, str(repo_root))


def get_test_dir() -> Path:
    return Path(__file__).resolve().parent


SUITES = {
    "r1": ("test_r1_cicd_build.py", "R1 (CI/CD & Build)"),
    "r2": ("test_r2_hyperv_config.py", "R2 (Hyper-V Config)"),
    "r3": ("test_r3_cve_detector.py", "R3 (CVE Detector)"),
    "r4": ("test_r4_install_script.py", "R4 (Install Script)"),
    "hy2": ("test_hy2_integration.py", "Hy2 (Integration)"),
}
HY2_TIERS = {
    "test_standalone_passthrough_and_exit_status": "1",
    "test_unverified_copies_never_run": "2",
    "test_ambiguous_actions_rejected_before_download": "2",
    "test_pinned_api_fallback_and_json": "3",
    "test_cache_and_menu_return": "4",
}


def classify(nodeid):
    file, *_, name = nodeid.split("::")
    file = Path(file).name
    req = next((label for path, label in SUITES.values() if file == path), "Other")
    match = re.search(r"_t([1-4])_", name)
    tier = match[1] if match else HY2_TIERS.get(name.split("[")[0])
    return req, tier, file, name


class E2ECollectorPlugin:
    def __init__(self, tier=None):
        self.tier = tier
        self.cases = {}

    def pytest_collection_modifyitems(self, config, items):
        if self.tier:
            excluded = [item for item in items if classify(item.nodeid)[1] != self.tier]
            items[:] = [item for item in items if classify(item.nodeid)[1] == self.tier]
            config.hook.pytest_deselected(items=excluded)

    def pytest_collection_finish(self, session):
        for item in session.items:
            req, tier, file, name = classify(item.nodeid)
            self.cases[item.nodeid] = dict(requirement=req, tier="Tier " + (tier or "?"),
                                            file=file, name=name, status="NOT RUN", failure="")

    def pytest_runtest_logreport(self, report):
        case = self.cases[report.nodeid]
        if report.failed:
            case.update(status="FAILED", failure=str(report.longrepr))
        elif case["status"] != "FAILED":
            if report.skipped:
                case["status"] = "SKIPPED"
            elif report.when == "call":
                case["status"] = "PASSED"

    @property
    def results(self):
        return list(self.cases.values())


def print_matrix(results: List[Dict]):
    requirements = [label for _, label in SUITES.values()]
    tiers = [f"Tier {n}" for n in range(1, 5)]
    if any(r["tier"] == "Tier ?" for r in results):
        tiers.append("Tier ?")
    if any(r["requirement"] == "Other" for r in results):
        requirements.append("Other")

    header = f"{'Requirement':<24} | " + " | ".join(f"{t.split()[0]+' '+t.split()[1]:<14}" for t in tiers) + " | Total"
    divider = "-" * len(header)
    print("\n" + "=" * len(header))
    print("                     E2E TEST SUITE EXECUTION MATRIX")
    print("=" * len(header))
    print(header)
    print(divider)

    total_passed = 0
    total_tests = 0

    for req in requirements:
        row_str = f"{req:<24} | "
        req_passed = 0
        req_total = 0
        for tier in tiers:
            matches = [r for r in results if r["requirement"] == req and r["tier"] == tier]
            p = sum(1 for r in matches if r["status"] == "PASSED")
            t = len(matches)
            req_passed += p
            req_total += t
            if t == 0:
                cell = "N/A"
            else:
                cell = f"{p}/{t} passed"
            row_str += f"{cell:<14} | "
        row_str += f"{req_passed}/{req_total}"
        print(row_str)
        total_passed += req_passed
        total_tests += req_total

    counts = {s: sum(r["status"] == s for r in results) for s in ("FAILED", "SKIPPED", "NOT RUN")}
    print(f"Selected {total_tests}, passed {total_passed}, failed {counts['FAILED']}, "
          f"skipped {counts['SKIPPED']}, not run {counts['NOT RUN']}")
    print(divider)
    print(f"{'OVERALL TOTALS':<24} | {'':<14} | {'':<14} | {'':<14} | {'':<14} | {total_passed}/{total_tests} passed")
    print("=" * len(header) + "\n")


def print_failure_details(results: List[Dict]):
    """Print detailed escalation messages for failing tests."""
    failures = [r for r in results if r["status"] == "FAILED"]
    if not failures:
        if results and all(r["status"] == "PASSED" for r in results):
            print("[+] All selected cases passed.")
        return

    print("\n" + "!" * 80)
    print(f"[-] DEFECT ESCALATION REPORT: {len(failures)} test(s) failed.")
    print("!" * 80)

    for i, f in enumerate(failures, 1):
        print(f"\n[{i}] {f['requirement']} - {f['tier']}")
        print(f"    Test: {f['name']}")
        print(f"    File: {f['file']}")
        first_line = f['failure'].strip().splitlines()[-1] if f['failure'] else "Unknown failure"
        print(f"    Reason: {first_line}")
        print("    " + "-" * 70)


def main():
    parser = argparse.ArgumentParser(description="Run all bbr-v3-pro E2E tests.")
    parser.add_argument("--tier", choices=["1", "2", "3", "4"], help="Filter by tier number")
    parser.add_argument("--req", choices=list(SUITES), help="Filter by requirement or hy2")
    parser.add_argument("-v", "--verbose", action="store_true", help="Verbose test execution output")
    parser.add_argument("-k", help="Pytest keyword expression")
    args = parser.parse_args()

    test_dir = get_test_dir()
    
    files = [test_dir / file for key, (file, _) in SUITES.items() if not args.req or key == args.req]
    pytest_args = [str(f) for f in files]
    if args.verbose:
        pytest_args.append("-v")
    else:
        pytest_args.append("-q")

    if args.k:
        pytest_args.extend(["-k", args.k])

    plugin = E2ECollectorPlugin(args.tier)
    start_time = time.time()
    exit_code = pytest.main(pytest_args, plugins=[plugin])
    elapsed = time.time() - start_time

    print_matrix(plugin.results)
    print_failure_details(plugin.results)
    print(f"Total time elapsed: {elapsed:.2f} seconds\n")

    sys.exit(exit_code)


if __name__ == "__main__":
    main()
