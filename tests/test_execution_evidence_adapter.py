"""Execution-evidence contract adapter parity (Spec 009 R6, evaluator half).

Runs the shared contract-envelope fixtures
(tests/fixtures/execution-evidence/<case>/envelope.json — genuine
engine output; see PROVENANCE.md in that directory) through the
Python, Bash, and PowerShell adapters and asserts they agree on the
full adapted result (deep-equal after removing the run timestamp),
on the outcome, and on the exit code, and that each result validates
against the shipped evaluator-result schema.

The case set is the R6 acceptance set: complete, conflicting (a pass
beside a failure — composition never upgrades), stale (stale +
unknown + missing), blocking (collection_error + untrusted),
incomplete, empty (no requirements — fail closed), unknown-version
(an explicit error outcome, never a pass), and malformed.

A second group proves the adapter's output is a first-class result:
an adapted result composed beside another evaluator's result through
the three *composers* under strict composition lands identically.

PowerShell / Bash legs skip cleanly where their tools are absent
(the parity harness pattern); CI requires all three toolchains.

Run:  python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
PY_ADAPTER = REPO_ROOT / "scripts" / "python" / "execution_evidence_adapter.py"
SH_ADAPTER = REPO_ROOT / "scripts" / "bash" / "execution-evidence-adapter.sh"
PS_ADAPTER = REPO_ROOT / "scripts" / "powershell" / "execution-evidence-adapter.ps1"
PY_COMPOSE = REPO_ROOT / "scripts" / "python" / "compose_results.py"
SH_COMPOSE = REPO_ROOT / "scripts" / "bash" / "compose-results.sh"
PS_COMPOSE = REPO_ROOT / "scripts" / "powershell" / "compose-results.ps1"
SCHEMA = REPO_ROOT / "schemas" / "evaluator-result.schema.json"
FIXTURES = REPO_ROOT / "tests" / "fixtures" / "execution-evidence"
PHASE = "after_implement"

# (case, expected outcome, expected exit code)
CASES = [
    ("complete", "pass", 0),
    ("conflicting", "block", 2),
    ("stale", "gather_evidence", 1),
    ("blocking", "block", 2),
    ("incomplete", "gather_evidence", 1),
    ("empty", "block", 2),
    ("unknown-version", "block", 2),
    ("malformed", "block", 2),
]


def _parse_stdout_json(stdout: str) -> dict:
    try:
        return json.loads(stdout)
    except json.JSONDecodeError:
        start = stdout.find("{")
        end = stdout.rfind("}")
        if start >= 0 and end > start:
            return json.loads(stdout[start:end + 1])
        raise


def _run_python_adapter(envelope: Path) -> tuple[dict, int]:
    proc = subprocess.run(
        [sys.executable, str(PY_ADAPTER), "--envelope", str(envelope),
         "--phase", PHASE],
        capture_output=True, encoding="utf-8", timeout=60)
    return _parse_stdout_json(proc.stdout), proc.returncode


def _run_bash_adapter(envelope: Path) -> tuple[dict, int]:
    proc = subprocess.run(
        ["bash", str(SH_ADAPTER), "--envelope", str(envelope),
         "--phase", PHASE],
        capture_output=True, encoding="utf-8", timeout=60)
    return _parse_stdout_json(proc.stdout), proc.returncode


def _run_powershell_adapter(envelope: Path) -> tuple[dict, int]:
    proc = subprocess.run(
        ["pwsh", "-NoProfile", "-File", str(PS_ADAPTER),
         "-Envelope", str(envelope), "-Phase", PHASE],
        capture_output=True, encoding="utf-8", timeout=120)
    return _parse_stdout_json(proc.stdout), proc.returncode


def _normalized(result: dict) -> dict:
    """The adapted result minus the one run-varying field."""
    result = json.loads(json.dumps(result))
    result.get("metadata", {}).pop("timestamp", None)
    return result


class TestAdapterParity(unittest.TestCase):
    def test_python_adapter_cases(self) -> None:
        for case, expected_outcome, expected_exit in CASES:
            with self.subTest(case=case):
                result, exit_code = _run_python_adapter(
                    FIXTURES / case / "envelope.json")
                self.assertEqual(result["outcome"], expected_outcome)
                self.assertEqual(exit_code, expected_exit)

    def _assert_leg_matches_python(self, runner) -> None:
        for case, expected_outcome, expected_exit in CASES:
            with self.subTest(case=case):
                envelope = FIXTURES / case / "envelope.json"
                reference, _ = _run_python_adapter(envelope)
                result, exit_code = runner(envelope)
                self.assertEqual(result["outcome"], expected_outcome)
                self.assertEqual(exit_code, expected_exit)
                self.assertEqual(_normalized(result), _normalized(reference))

    @unittest.skipUnless(
        os.name != "nt" and shutil.which("bash") and shutil.which("jq"),
        "POSIX bash + jq required for the bash adapter leg")
    def test_bash_adapter_matches_python(self) -> None:
        self._assert_leg_matches_python(_run_bash_adapter)

    @unittest.skipUnless(
        shutil.which("pwsh"),
        "pwsh not available: PowerShell adapter parity leg skipped "
        "(exercised in CI, where runners ship pwsh)")
    def test_powershell_adapter_matches_python(self) -> None:
        self._assert_leg_matches_python(_run_powershell_adapter)

    def test_results_validate_against_the_shipped_schema(self) -> None:
        import jsonschema

        schema = json.loads(SCHEMA.read_text(encoding="utf-8"))
        validator = jsonschema.Draft202012Validator(schema)
        for case, _, _ in CASES:
            with self.subTest(case=case):
                result, _ = _run_python_adapter(FIXTURES / case / "envelope.json")
                errors = sorted(
                    validator.iter_errors(result),
                    key=lambda e: [str(p) for p in e.absolute_path],
                )
                self.assertEqual(errors, [])

    def test_unknown_version_is_an_explicit_error_outcome(self) -> None:
        result, exit_code = _run_python_adapter(
            FIXTURES / "unknown-version" / "envelope.json"
        )
        self.assertEqual(exit_code, 2)
        self.assertEqual(result["outcome"], "block")
        evidence = result["metadata"]["execution_evidence"]
        self.assertEqual(evidence["error"], "unsupported_contract_version")
        self.assertEqual(evidence["contract_version"], "2.0")
        (finding,) = result["findings"]
        self.assertEqual(finding["kind"], "schema_violation")
        self.assertIn("'2.0'", finding["description"])

    def test_malformed_envelope_problem_is_named(self) -> None:
        result, _ = _run_python_adapter(FIXTURES / "malformed" / "envelope.json")
        evidence = result["metadata"]["execution_evidence"]
        self.assertEqual(evidence["error"], "invalid_envelope")
        self.assertEqual(
            evidence["problem"],
            "requirements[1].outcome 'passed' is not an R4 outcome",
        )

    def test_contract_data_carried_verbatim(self) -> None:
        envelope = json.loads(
            (FIXTURES / "conflicting" / "envelope.json").read_text(encoding="utf-8")
        )
        result, _ = _run_python_adapter(FIXTURES / "conflicting" / "envelope.json")
        carried = result["metadata"]["execution_evidence"]
        self.assertEqual(carried["contract"], "aee.execution-evidence")
        self.assertEqual(carried["contract_version"], "1.0")
        # Verbatim: the per-requirement outcomes and record hashes the
        # engine published are the ones the result carries — composed,
        # never rescaled or re-derived.
        self.assertEqual(carried["requirements"], envelope["requirements"])


_OTHER_RESULT = {
    "schema_version": "1.0",
    "evaluator": {"id": "other", "version": "0.1.0", "name": "Other Evaluator"},
    "phase": PHASE,
    "outcome": "warn",
    "summary": "One warning.",
    "findings": [
        {
            "id": "OTH-001",
            "severity": "low",
            "kind": "other",
            "subject": "plan.md",
            "description": "A minor warning.",
            "evidence_refs": [],
            "provenance_refs": ["plan.md"],
            "uncertainty": "low",
            "recommended_action": "none",
            "rationale": "Advisory only.",
        }
    ],
    "next_action": {"kind": "warn", "target_phase": None, "message": "1 finding."},
    "metadata": {
        "timestamp": "2026-11-29T12:01:00Z",
        "duration_ms": 10,
        "artifacts_evaluated": ["plan.md"],
        "deterministic": True,
    },
    "state": {},
}


def _run_composers(results_dir: Path) -> dict[str, tuple[str, int]]:
    outcomes: dict[str, tuple[str, int]] = {}
    proc = subprocess.run(
        [sys.executable, str(PY_COMPOSE), "--results-dir", str(results_dir),
         "--phase", PHASE, "--strategy", "strict", "--json"],
        capture_output=True, text=True, timeout=60)
    outcomes["python"] = (_parse_stdout_json(proc.stdout)["outcome"], proc.returncode)
    if os.name != "nt" and shutil.which("bash") and shutil.which("jq"):
        proc = subprocess.run(
            ["bash", str(SH_COMPOSE), "--results-dir", str(results_dir),
             "--phase", PHASE, "--strategy", "strict"],
            capture_output=True, text=True, timeout=60)
        outcomes["bash"] = (_parse_stdout_json(proc.stdout)["outcome"], proc.returncode)
    if shutil.which("pwsh"):
        proc = subprocess.run(
            ["pwsh", "-NoProfile", "-File", str(PS_COMPOSE),
             "-ResultsDir", str(results_dir), "-Phase", PHASE,
             "-Strategy", "strict"],
            capture_output=True, text=True, timeout=120)
        outcomes["powershell"] = (
            _parse_stdout_json(proc.stdout)["outcome"],
            proc.returncode,
        )
    return outcomes


class TestAdapterOutputComposes(unittest.TestCase):
    """The adapted result is a first-class result: composed beside
    another evaluator's result through the unchanged composers, it
    gates exactly as its outcome says, identically in all three."""

    def _compose_with_other(self, case: str) -> dict[str, tuple[str, int]]:
        adapted, _ = _run_python_adapter(FIXTURES / case / "envelope.json")
        with tempfile.TemporaryDirectory() as tmp:
            results_dir = Path(tmp)
            (results_dir / f"aee-execution-evidence-{PHASE}-20261129T120000Z.json").write_text(
                json.dumps(adapted, indent=2) + "\n", encoding="utf-8"
            )
            (results_dir / f"other-{PHASE}-20261129T120100Z.json").write_text(
                json.dumps(_OTHER_RESULT, indent=2) + "\n", encoding="utf-8"
            )
            return _run_composers(results_dir)

    # The two outcome tests assert the Python composer leg (always
    # present). The shell composer legs are separate skipUnless
    # methods below, so an absent toolchain records a skip with a
    # reason instead of silently narrowing the comparison.
    def test_passing_evidence_composes_to_the_other_evaluators_warn(self) -> None:
        outcomes = self._compose_with_other("complete")
        self.assertEqual(outcomes["python"], ("warn", 0))

    def test_conflicting_evidence_blocks_the_composition(self) -> None:
        outcomes = self._compose_with_other("conflicting")
        self.assertEqual(outcomes["python"], ("block", 2))

    def _assert_shell_leg_composes(self, leg: str) -> None:
        for case, expected in (("complete", ("warn", 0)),
                               ("conflicting", ("block", 2))):
            with self.subTest(case=case):
                outcomes = self._compose_with_other(case)
                self.assertEqual(outcomes[leg], expected)
                self.assertEqual(outcomes[leg], outcomes["python"])

    @unittest.skipUnless(
        os.name != "nt" and shutil.which("bash") and shutil.which("jq"),
        "POSIX bash + jq required for the bash composer leg")
    def test_bash_composition_matches_python(self) -> None:
        self._assert_shell_leg_composes("bash")

    @unittest.skipUnless(
        shutil.which("pwsh"),
        "pwsh not available: PowerShell composer leg skipped "
        "(exercised in CI, where runners ship pwsh)")
    def test_powershell_composition_matches_python(self) -> None:
        self._assert_shell_leg_composes("powershell")


if __name__ == "__main__":
    unittest.main()
