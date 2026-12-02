#!/usr/bin/env python3
"""Adapt an AEE execution-evidence contract envelope to a result.

The AEE engine (Spec 009 R6) publishes per-requirement execution
evidence — whether the tests a requirement rests on actually ran, on
this code, from a credited producer — as a versioned contract
envelope (contract ``aee.execution-evidence``, version ``1.0``).
This adapter is the evaluator side of that contract: it validates
one envelope and emits ONE standard evaluator result (the shipped
evaluator-result schema) at a caller-named existing phase, so the
execution evidence composes with every other evaluator's result
through the unchanged composers.

OD-009-2 (settled in this change, recorded in
specs/002-execution-evidence-contract/spec.md): the representation
is a *compatible existing-phase envelope*, not a new phase. The
phase vocabulary is the host's hook surface — every phase is an
``after_*`` hook and no preflight hook exists to fire a new phase —
and the result schema already carries everything the contract needs.
No phase, hook, or schema field is invented here.

Contract discipline (Spec 009 R6.2):

* The adapter composes the engine's outcomes; it never rescales
  them and never invents an outcome the envelope does not carry.
  The mapping is fixed: ``verified_passing`` -> ``pass``;
  ``failed`` / ``collection_error`` / ``untrusted`` -> ``block``;
  ``incomplete`` / ``stale`` / ``unknown`` / ``missing`` ->
  ``gather_evidence``. The result outcome is the strict composition
  of the per-requirement mapped outcomes. An envelope naming no
  requirements is a ``block`` — absence of evidence is not a pass.
* An unknown contract version is an explicit error outcome: a
  blocking ``schema_violation`` result naming the version, never a
  pass and never a guess. A malformed envelope fails closed the
  same way. Validation mirrors the engine's strict loader
  (``aee.execution_contract.load_contract_envelope``) check for
  check and in the same order; the problem strings are the
  adapters' own canonical set — identical across the Python, Bash,
  and PowerShell adapters, so the three refuse identically — not
  the engine loader's strings (the loader's carry its own
  reader-context suffixes).
* The envelope's per-requirement data is carried verbatim in
  ``metadata.execution_evidence`` — references and hashes included —
  never merged, averaged, or rescored (the lane-pairing discipline).

Exit codes (the gate contract): 0 pass, 1 gather_evidence,
2 block or hard error (bad arguments, unknown phase).

Usage:
    execution_evidence_adapter.py --envelope <path> --phase <phase>
                                  [--output <path>]
"""

from __future__ import annotations

import argparse
import json
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

CONTRACT_NAME = "aee.execution-evidence"
SUPPORTED_CONTRACT_VERSIONS = ("1.0",)
ADAPTER_ID = "aee-execution-evidence"
ADAPTER_VERSION = "1.0.0"

PHASES = (
    "after_specify",
    "after_plan",
    "after_tasks",
    "after_implement",
    "after_analyze",
    "after_checklist",
    "after_clarify",
    "after_constitution",
    "after_converge",
    "after_taskstoissues",
)

# The R4 outcome vocabulary and the R5 producer classes, exactly as
# the engine publishes them.
ENGINE_OUTCOMES = (
    "verified_passing",
    "failed",
    "collection_error",
    "incomplete",
    "stale",
    "untrusted",
    "unknown",
    "missing",
)
PRODUCER_CLASSES = ("trusted_ci", "locally_observed", "agent_asserted")
APPLICABILITY_STATUSES = ("applies", "stale", "unknown")
FRESHNESS_CLASSES = ("fresh", "recent", "stale", "unknown")

# The fixed mapping (R6.2): engine outcome -> (evaluator outcome,
# severity, finding kind, uncertainty, recommended action).
# verified_passing maps to pass and raises no finding.
_MAPPING: dict[str, tuple[str, str, str, str, str]] = {
    "failed": ("block", "critical", "contradiction", "none", "block"),
    "collection_error": ("block", "critical", "coverage_gap", "none", "block"),
    "untrusted": ("block", "critical", "provenance_gap", "none", "block"),
    "incomplete": (
        "gather_evidence",
        "high",
        "coverage_gap",
        "none",
        "gather_evidence",
    ),
    "missing": (
        "gather_evidence",
        "high",
        "missing_evidence",
        "insufficient_evidence",
        "gather_evidence",
    ),
    "stale": (
        "gather_evidence",
        "medium",
        "missing_evidence",
        "none",
        "gather_evidence",
    ),
    "unknown": (
        "gather_evidence",
        "medium",
        "missing_evidence",
        "insufficient_evidence",
        "gather_evidence",
    ),
}

# Strict composition precedence, shared with the composers.
_PRECEDENCE = ("block", "gather_evidence", "iterate", "clarify", "warn", "pass")
_SEVERITY_ORDER = {"critical": 0, "high": 1, "medium": 2, "low": 3, "info": 4}
_GATE_EXIT_CODES = {"pass": 0, "gather_evidence": 1, "block": 2}

_RATIONALE = (
    "Composed from the AEE execution-evidence contract envelope "
    "(Spec 009 R6): the engine's R4 outcome is carried into the "
    "evaluator's outcome vocabulary, never rescaled or reinterpreted."
)

_TOP_FIELDS = frozenset({"contract", "contract_version", "requirements"})
_REQUIREMENT_FIELDS = frozenset({"requirement_id", "outcome", "records"})
_RECORD_FIELDS = frozenset(
    {
        "record_id",
        "content_hash",
        "outcome",
        "claimed_producer_class",
        "effective_producer_class",
        "applicability",
        "date_freshness",
        "counted",
        "superseded_by",
    }
)
_APPLICABILITY_FIELDS = frozenset(
    {"status", "relevant_changes", "missing_test_ids", "understated_scope_paths"}
)


# ---------------------------------------------------------------------------
# Envelope validation — mirrors the engine's strict loader's checks,
# in the same order; problem strings are the adapters' canonical set
# (identical across the three adapters, not the loader's strings).
# ---------------------------------------------------------------------------


def _type_name(value: Any) -> str:
    """Name a parsed JSON value's type as all three adapters do:
    an integral number is 'int' whether or not the JSON text
    carried a decimal point (jq and PowerShell do not distinguish
    1 from 1.0; Python's float must not leak into the string)."""
    if isinstance(value, float) and value.is_integer():
        return "int"
    return type(value).__name__


def _rep(value: Any) -> str:
    """Render a scalar for a problem string, identically in all
    three adapters: strings single-quoted, other scalars in JSON
    form. (The engine's loader uses repr() throughout; for the
    string values the contract actually carries the two agree.)"""
    if isinstance(value, str):
        return repr(value)
    return json.dumps(value)


def _field_problem(
    document: dict[str, Any], expected: frozenset[str], where: str
) -> str | None:
    keys = set(document)
    unknown = keys - expected
    if unknown:
        return f"{where} carries unknown field(s): {', '.join(sorted(unknown))}"
    missing = expected - keys
    if missing:
        return f"{where} is missing field(s): {', '.join(sorted(missing))}"
    return None


def _string_list_problem(value: Any, where: str) -> str | None:
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        return f"{where} must be a list of strings"
    return None


def validate_envelope(document: Any) -> tuple[str | None, bool]:
    """Validate one envelope document.

    Returns (problem, is_version_problem): problem is None when the
    envelope is valid; is_version_problem marks the one refusal that
    is reported as an unsupported-version error outcome rather than
    a malformed-envelope one.
    """
    if not isinstance(document, dict):
        return f"the envelope must be a JSON object, got {_type_name(document)}", False
    problem = _field_problem(document, _TOP_FIELDS, "the envelope")
    if problem:
        return problem, False
    if document["contract"] != CONTRACT_NAME:
        return f"unknown contract {_rep(document['contract'])}", False
    version = document["contract_version"]
    if version not in SUPPORTED_CONTRACT_VERSIONS:
        return f"unsupported contract version {_rep(version)}", True
    requirements = document["requirements"]
    if not isinstance(requirements, list):
        return "'requirements' must be a list", False
    for index, requirement in enumerate(requirements):
        where = f"requirements[{index}]"
        if not isinstance(requirement, dict):
            return f"{where} must be a JSON object", False
        problem = _field_problem(requirement, _REQUIREMENT_FIELDS, where)
        if problem:
            return problem, False
        if not isinstance(requirement["requirement_id"], str) or not requirement[
            "requirement_id"
        ]:
            return f"{where}.requirement_id must be a non-empty string", False
        if requirement["outcome"] not in ENGINE_OUTCOMES:
            return f"{where}.outcome {_rep(requirement['outcome'])} is not an R4 outcome", False
        records = requirement["records"]
        if not isinstance(records, list):
            return f"{where}.records must be a list", False
        for record_index, record in enumerate(records):
            record_where = f"{where}.records[{record_index}]"
            if not isinstance(record, dict):
                return f"{record_where} must be a JSON object", False
            problem = _field_problem(record, _RECORD_FIELDS, record_where)
            if problem:
                return problem, False
            if record["record_id"] is not None and not isinstance(record["record_id"], str):
                return f"{record_where}.record_id must be a string or null", False
            if record["content_hash"] is not None and not isinstance(
                record["content_hash"], str
            ):
                return f"{record_where}.content_hash must be a string or null", False
            if record["outcome"] not in ENGINE_OUTCOMES:
                return (
                    f"{record_where}.outcome {_rep(record['outcome'])} is not an R4 outcome",
                    False,
                )
            for class_field in ("claimed_producer_class", "effective_producer_class"):
                if (
                    record[class_field] is not None
                    and record[class_field] not in PRODUCER_CLASSES
                ):
                    return (
                        f"{record_where}.{class_field} {_rep(record[class_field])} "
                        "is not an R5 producer class",
                        False,
                    )
            applicability = record["applicability"]
            if applicability is not None:
                if not isinstance(applicability, dict):
                    return f"{record_where}.applicability must be an object or null", False
                problem = _field_problem(
                    applicability, _APPLICABILITY_FIELDS, f"{record_where}.applicability"
                )
                if problem:
                    return problem, False
                if applicability["status"] not in APPLICABILITY_STATUSES:
                    return (
                        f"{record_where}.applicability.status "
                        f"{_rep(applicability['status'])} is not an R3 applicability status",
                        False,
                    )
                for list_field in (
                    "relevant_changes",
                    "missing_test_ids",
                    "understated_scope_paths",
                ):
                    problem = _string_list_problem(
                        applicability[list_field],
                        f"{record_where}.applicability.{list_field}",
                    )
                    if problem:
                        return problem, False
            if (
                record["date_freshness"] is not None
                and record["date_freshness"] not in FRESHNESS_CLASSES
            ):
                return (
                    f"{record_where}.date_freshness {_rep(record['date_freshness'])} "
                    "is not an FR-8.6 freshness class",
                    False,
                )
            if not isinstance(record["counted"], bool):
                return f"{record_where}.counted must be a boolean", False
            if record["superseded_by"] is not None and not isinstance(
                record["superseded_by"], str
            ):
                return f"{record_where}.superseded_by must be a string or null", False
    return None, False


# ---------------------------------------------------------------------------
# Adaptation
# ---------------------------------------------------------------------------

def _resolve(outcomes: list[str]) -> str:
    for candidate in _PRECEDENCE:
        if candidate in outcomes:
            return candidate
    return "pass"


def _finding_sort_key(finding: dict[str, Any]) -> tuple[int, str]:
    return (_SEVERITY_ORDER.get(finding.get("severity", "info"), 99), finding.get("id", ""))


def _requirement_finding(requirement: dict[str, Any]) -> dict[str, Any]:
    outcome = requirement["outcome"]
    _, severity, kind, uncertainty, action = _MAPPING[outcome]
    records = requirement["records"]
    statuses = sorted(
        {
            record["applicability"]["status"]
            if isinstance(record.get("applicability"), dict)
            else "none"
            for record in records
        }
    )
    classes = sorted(
        {record["effective_producer_class"] or "none" for record in records}
    )
    description = (
        f"Execution evidence for requirement '{requirement['requirement_id']}' "
        f"is '{outcome}': {len(records)} record(s) behind the outcome; "
        f"applicability: {', '.join(statuses) if statuses else 'none'}; "
        f"effective producer class(es): {', '.join(classes) if classes else 'none'}."
    )
    evidence_refs = [
        {
            "ref": record["record_id"] or "unparseable-record",
            "kind": "observed",
            "description": (
                f"record {record['record_id'] or 'unparseable'}: "
                f"outcome {record['outcome']}, "
                f"content hash {record['content_hash'] or 'none'}, "
                f"applicability "
                f"{record['applicability']['status'] if isinstance(record.get('applicability'), dict) else 'none'}"
            )[:500],
        }
        for record in records
    ]
    return {
        "id": f"EE-{requirement['requirement_id']}",
        "severity": severity,
        "kind": kind,
        "subject": requirement["requirement_id"],
        "description": description[:500],
        "evidence_refs": evidence_refs,
        "provenance_refs": [
            record["record_id"] for record in records if record["record_id"] is not None
        ],
        "uncertainty": uncertainty,
        "recommended_action": action,
        "rationale": _RATIONALE,
    }


def _error_result(
    phase: str,
    basename: str,
    finding_id: str,
    description: str,
    problem: str,
    error_kind: str,
    document: Any,
) -> dict[str, Any]:
    finding = {
        "id": finding_id,
        "severity": "critical",
        "kind": "schema_violation",
        "subject": basename,
        "description": description[:500],
        "evidence_refs": [
            {"ref": basename, "kind": "observed", "description": problem[:500]}
        ],
        "provenance_refs": [basename],
        "uncertainty": "none",
        "recommended_action": "block",
        "rationale": _RATIONALE,
    }
    contract = document.get("contract") if isinstance(document, dict) else None
    version = document.get("contract_version") if isinstance(document, dict) else None
    return _shell(
        phase,
        "block",
        description,
        [finding],
        basename,
        {
            "contract": contract if isinstance(contract, str) else None,
            "contract_version": version if isinstance(version, str) else None,
            "error": error_kind,
            "problem": problem,
        },
    )


def _shell(
    phase: str,
    outcome: str,
    summary: str,
    findings: list[dict[str, Any]],
    basename: str,
    execution_evidence: dict[str, Any],
) -> dict[str, Any]:
    return {
        "schema_version": "1.0",
        "evaluator": {
            "id": ADAPTER_ID,
            "version": ADAPTER_VERSION,
            "name": "AEE Execution Evidence Adapter",
        },
        "phase": phase,
        "outcome": outcome,
        "summary": summary[:500],
        "findings": findings,
        "next_action": {
            "kind": outcome,
            "target_phase": None,
            "message": f"Execution evidence outcome: {outcome}.",
        },
        "metadata": {
            "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "duration_ms": 0,
            "artifacts_evaluated": [basename],
            "deterministic": True,
            "execution_evidence": execution_evidence,
        },
        "state": {},
    }


def adapt(envelope_path: Path, phase: str) -> dict[str, Any]:
    """Adapt one envelope file to one evaluator result."""
    basename = envelope_path.name
    try:
        raw = envelope_path.read_text(encoding="utf-8")
    except UnicodeError:
        # Bytes that are not UTF-8 are not JSON either: the Bash and
        # PowerShell adapters report this as malformed JSON (their
        # parsers reject the bytes), so this adapter does the same.
        problem = "malformed JSON: the envelope is not valid JSON"
        return _error_result(
            phase,
            basename,
            "EE-CONTRACT-INVALID",
            f"Invalid execution-evidence contract envelope '{basename}': "
            f"{problem}. The envelope was not composed; a malformed "
            "contract fails closed, never toward pass.",
            problem,
            "invalid_envelope",
            None,
        )
    except OSError:
        problem = "the envelope file could not be read"
        return _error_result(
            phase,
            basename,
            "EE-CONTRACT-INVALID",
            f"Invalid execution-evidence contract envelope '{basename}': "
            f"{problem}. The envelope was not composed; a malformed "
            "contract fails closed, never toward pass.",
            problem,
            "invalid_envelope",
            None,
        )
    try:
        document = json.loads(raw)
    except json.JSONDecodeError:
        problem = "malformed JSON: the envelope is not valid JSON"
        return _error_result(
            phase,
            basename,
            "EE-CONTRACT-INVALID",
            f"Invalid execution-evidence contract envelope '{basename}': "
            f"{problem}. The envelope was not composed; a malformed "
            "contract fails closed, never toward pass.",
            problem,
            "invalid_envelope",
            None,
        )

    problem, is_version_problem = validate_envelope(document)
    if problem is not None and is_version_problem:
        version = document["contract_version"]
        return _error_result(
            phase,
            basename,
            "EE-CONTRACT-VERSION",
            f"Unsupported execution-evidence contract version {_rep(version)}: "
            "this adapter reads version 1.0. The envelope was not "
            "composed; an unknown contract version is an explicit "
            "error outcome, never a pass (Spec 009 R6.2).",
            problem,
            "unsupported_contract_version",
            document,
        )
    if problem is not None:
        return _error_result(
            phase,
            basename,
            "EE-CONTRACT-INVALID",
            f"Invalid execution-evidence contract envelope '{basename}': "
            f"{problem}. The envelope was not composed; a malformed "
            "contract fails closed, never toward pass.",
            problem,
            "invalid_envelope",
            document,
        )

    requirements = document["requirements"]
    if not requirements:
        finding = {
            "id": "EE-NO-REQUIREMENTS",
            "severity": "critical",
            "kind": "missing_evidence",
            "subject": CONTRACT_NAME,
            "description": (
                "The execution-evidence contract envelope names no "
                "requirements: no execution evidence was presented "
                "for any requirement. Absence of evidence is not a pass."
            ),
            "evidence_refs": [],
            "provenance_refs": [basename],
            "uncertainty": "insufficient_evidence",
            "recommended_action": "block",
            "rationale": _RATIONALE,
        }
        return _shell(
            phase,
            "block",
            "Execution evidence (AEE execution-evidence contract v1.0): "
            "the envelope names no requirements. Composed outcome: block.",
            [finding],
            basename,
            {
                "contract": document["contract"],
                "contract_version": document["contract_version"],
                "requirements": [],
            },
        )

    findings = [
        _requirement_finding(requirement)
        for requirement in requirements
        if requirement["outcome"] != "verified_passing"
    ]
    findings.sort(key=_finding_sort_key)
    mapped = [
        "pass" if requirement["outcome"] == "verified_passing" else _MAPPING[requirement["outcome"]][0]
        for requirement in requirements
    ]
    outcome = _resolve(mapped)
    counts = {name: 0 for name in ENGINE_OUTCOMES}
    for requirement in requirements:
        counts[requirement["outcome"]] += 1
    count_text = ", ".join(f"{name}={counts[name]}" for name in ENGINE_OUTCOMES)
    summary = (
        f"Execution evidence (AEE execution-evidence contract v1.0): "
        f"{len(requirements)} requirement(s) — {count_text}. "
        f"Composed outcome: {outcome}."
    )
    return _shell(
        phase,
        outcome,
        summary,
        findings,
        basename,
        {
            "contract": document["contract"],
            "contract_version": document["contract_version"],
            "requirements": requirements,
        },
    )


def main(argv: list[str] | None = None) -> int:
    # The result is JSON consumed byte-for-byte across shells: stdout
    # and stderr are UTF-8 regardless of the host locale encoding.
    for stream in (sys.stdout, sys.stderr):
        reconfigure = getattr(stream, "reconfigure", None)
        if reconfigure is not None:
            reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(
        description="Adapt an AEE execution-evidence contract envelope "
        "to a standard evaluator result."
    )
    parser.add_argument("--envelope", required=True, type=Path,
                        help="Path to the contract envelope JSON file.")
    parser.add_argument("--phase", required=True, choices=PHASES,
                        help="Existing lifecycle phase the result is issued at.")
    parser.add_argument("--output", type=Path, default=None,
                        help="Write the result to this file instead of stdout.")
    args = parser.parse_args(argv)

    result = adapt(args.envelope, args.phase)
    output_json = json.dumps(result, indent=2, ensure_ascii=False)
    if args.output:
        # The PowerShell adapter creates a missing output parent
        # directory; the Python and Bash adapters do the same.
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(output_json + "\n", encoding="utf-8")
        print(f"Execution evidence result written to {args.output}")
    else:
        print(output_json)
    return _GATE_EXIT_CODES[result["outcome"]]


if __name__ == "__main__":
    sys.exit(main())
