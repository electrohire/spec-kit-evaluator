#!/usr/bin/env bash
# Adapt an AEE execution-evidence contract envelope to a result.
#
# Usage:
#   execution-evidence-adapter.sh --envelope <path> --phase <phase> [--output <path>]
#
# The evaluator side of the AEE execution-evidence contract (engine
# Spec 009 R6), at parity with the Python and PowerShell adapters on
# outcomes, findings, and exit codes. OD-009-2 (settled in this
# change, specs/002-execution-evidence-contract/spec.md): the
# representation is a compatible existing-phase envelope, not a new
# phase — the adapter validates one contract envelope (contract
# "aee.execution-evidence", version "1.0") and emits ONE standard
# evaluator result at a caller-named existing phase, which then
# composes through the unchanged composers.
#
# Contract discipline (Spec 009 R6.2):
#   * Fixed mapping, never rescaled, never invented:
#     verified_passing -> pass; failed / collection_error /
#     untrusted -> block; incomplete / stale / unknown / missing ->
#     gather_evidence. The result outcome is the strict composition
#     of the per-requirement mapped outcomes. An envelope naming no
#     requirements is a block — absence of evidence is not a pass.
#   * An unknown contract version is an explicit error outcome (a
#     blocking schema_violation result naming the version), never a
#     pass. A malformed envelope fails closed the same way.
#     Validation mirrors the engine's strict loader check for check,
#     in the same order, with the same problem strings, in all three
#     adapters.
#   * The envelope's per-requirement data is carried verbatim in
#     metadata.execution_evidence — never merged or rescored.
#
# Exit codes: 0 pass, 1 gather_evidence, 2 block or hard error.
#
# Requires `jq` for JSON processing.

set -euo pipefail

ENVELOPE=""
PHASE=""
OUTPUT=""

usage() {
    cat <<EOF
Usage: $0 --envelope <path> --phase <phase> [--output <path>]

Adapt an AEE execution-evidence contract envelope to a standard
evaluator result at an existing lifecycle phase.

Options:
  --envelope <path>   Contract envelope JSON file.
  --phase <phase>     Existing lifecycle phase (e.g. after_implement).
  --output <path>     Write the result to this file instead of stdout.

Exit codes: 0 = pass, 1 = gather_evidence, 2 = block/error.
EOF
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --envelope) ENVELOPE="$2"; shift 2 ;;
        --phase) PHASE="$2"; shift 2 ;;
        --output) OUTPUT="$2"; shift 2 ;;
        *) usage ;;
    esac
done

[[ -n "$ENVELOPE" && -n "$PHASE" ]] || usage

case "$PHASE" in
    after_specify|after_plan|after_tasks|after_implement|after_analyze| \
    after_checklist|after_clarify|after_constitution|after_converge| \
    after_taskstoissues) ;;
    *) echo "Error: unknown phase '$PHASE'." >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 2; }

BASENAME="$(basename "$ENVELOPE")"
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# ---------------------------------------------------------------------------
# Shared jq definitions: validation (mirrors the engine's strict
# loader, check for check, same order, same problem strings) and the
# result shell.
# ---------------------------------------------------------------------------

read -r -d '' JQ_DEFS <<'JQ' || true
def rep: if type == "string" then "'\(.)'" else "\(tojson)" end;
def typename:
    if type == "array" then "list"
    elif type == "string" then "str"
    elif type == "boolean" then "bool"
    elif type == "null" then "NoneType"
    elif type == "number" then (if . == floor then "int" else "float" end)
    else "dict" end;
def field_problem($expected; $where):
    (keys - $expected) as $unknown
    | if ($unknown | length) > 0
      then "\($where) carries unknown field(s): \($unknown | sort | join(", "))"
      else ($expected - keys) as $missing
      | if ($missing | length) > 0
        then "\($where) is missing field(s): \($missing | sort | join(", "))"
        else null end end;
def string_list_problem($where):
    if (type != "array") or (map(type) | any(. != "string"))
    then "\($where) must be a list of strings" else null end;
def in_list($list): . as $v | ($list | index($v)) != null;
def record_problem($where):
    if type != "object" then "\($where) must be a JSON object"
    else field_problem($RECORDF; $where) as $fp
    | if $fp then $fp
      elif .record_id != null and (.record_id | type) != "string"
      then "\($where).record_id must be a string or null"
      elif .content_hash != null and (.content_hash | type) != "string"
      then "\($where).content_hash must be a string or null"
      elif (.outcome | in_list($OUTCOMES)) | not
      then "\($where).outcome \(.outcome | rep) is not an R4 outcome"
      elif .claimed_producer_class != null
           and ((.claimed_producer_class | in_list($PRODUCERS)) | not)
      then "\($where).claimed_producer_class \(.claimed_producer_class | rep) is not an R5 producer class"
      elif .effective_producer_class != null
           and ((.effective_producer_class | in_list($PRODUCERS)) | not)
      then "\($where).effective_producer_class \(.effective_producer_class | rep) is not an R5 producer class"
      elif .applicability != null and (.applicability | type) != "object"
      then "\($where).applicability must be an object or null"
      elif .applicability != null
      then (.applicability | field_problem($APPF; "\($where).applicability")) as $afp
      | if $afp then $afp
        elif (.applicability.status | in_list($STATUSES)) | not
        then "\($where).applicability.status \(.applicability.status | rep) is not an R3 applicability status"
        elif (.applicability.relevant_changes | string_list_problem("\($where).applicability.relevant_changes")) != null
        then (.applicability.relevant_changes | string_list_problem("\($where).applicability.relevant_changes"))
        elif (.applicability.missing_test_ids | string_list_problem("\($where).applicability.missing_test_ids")) != null
        then (.applicability.missing_test_ids | string_list_problem("\($where).applicability.missing_test_ids"))
        elif (.applicability.understated_scope_paths | string_list_problem("\($where).applicability.understated_scope_paths")) != null
        then (.applicability.understated_scope_paths | string_list_problem("\($where).applicability.understated_scope_paths"))
        elif .date_freshness != null and ((.date_freshness | in_list($FRESHNESS)) | not)
        then "\($where).date_freshness \(.date_freshness | rep) is not an FR-8.6 freshness class"
        elif (.counted | type) != "boolean"
        then "\($where).counted must be a boolean"
        elif .superseded_by != null and (.superseded_by | type) != "string"
        then "\($where).superseded_by must be a string or null"
        else null end
      elif .date_freshness != null and ((.date_freshness | in_list($FRESHNESS)) | not)
      then "\($where).date_freshness \(.date_freshness | rep) is not an FR-8.6 freshness class"
      elif (.counted | type) != "boolean"
      then "\($where).counted must be a boolean"
      elif .superseded_by != null and (.superseded_by | type) != "string"
      then "\($where).superseded_by must be a string or null"
      else null end end;
def requirement_problem($where):
    if type != "object" then "\($where) must be a JSON object"
    else field_problem($REQF; $where) as $fp
    | if $fp then $fp
      elif (.requirement_id | type) != "string" or .requirement_id == ""
      then "\($where).requirement_id must be a non-empty string"
      elif (.outcome | in_list($OUTCOMES)) | not
      then "\($where).outcome \(.outcome | rep) is not an R4 outcome"
      elif (.records | type) != "array"
      then "\($where).records must be a list"
      else ([.records | to_entries[] | (.key as $i | .value | record_problem("\($where).records[\($i)]"))]
            | map(select(. != null)) | .[0] // null) end end;
def validate:
    if type != "object"
    then {problem: "the envelope must be a JSON object, got \(typename)", version: false}
    else field_problem($TOPF; "the envelope") as $fp
    | if $fp then {problem: $fp, version: false}
      elif .contract != $CONTRACT
      then {problem: "unknown contract \(.contract | rep)", version: false}
      elif (.contract_version | in_list($SUPPORTED)) | not
      then {problem: "unsupported contract version \(.contract_version | rep)", version: true}
      elif (.requirements | type) != "array"
      then {problem: "'requirements' must be a list", version: false}
      else ([.requirements | to_entries[] | (.key as $i | .value | requirement_problem("requirements[\($i)]"))]
            | map(select(. != null)) | .[0] // null) as $rp
      | if $rp then {problem: $rp, version: false}
        else {problem: null, version: false} end end end;
def shell($phase; $outcome; $summary; $findings; $basename; $ee):
    {
        schema_version: "1.0",
        evaluator: {id: "aee-execution-evidence", version: "1.0.0", name: "AEE Execution Evidence Adapter"},
        phase: $phase,
        outcome: $outcome,
        summary: $summary[0:500],
        findings: $findings,
        next_action: {kind: $outcome, target_phase: null, message: "Execution evidence outcome: \($outcome)."},
        metadata: {
            timestamp: $TIMESTAMP,
            duration_ms: 0,
            artifacts_evaluated: [$basename],
            deterministic: true,
            execution_evidence: $ee
        },
        state: {}
    };
JQ

JQ_ARGS=(
    --arg CONTRACT "aee.execution-evidence"
    --argjson SUPPORTED '["1.0"]'
    --argjson TOPF '["contract","contract_version","requirements"]'
    --argjson REQF '["requirement_id","outcome","records"]'
    --argjson RECORDF '["record_id","content_hash","outcome","claimed_producer_class","effective_producer_class","applicability","date_freshness","counted","superseded_by"]'
    --argjson APPF '["status","relevant_changes","missing_test_ids","understated_scope_paths"]'
    --argjson OUTCOMES '["verified_passing","failed","collection_error","incomplete","stale","untrusted","unknown","missing"]'
    --argjson PRODUCERS '["trusted_ci","locally_observed","agent_asserted"]'
    --argjson STATUSES '["applies","stale","unknown"]'
    --argjson FRESHNESS '["fresh","recent","stale","unknown"]'
)

RATIONALE="Composed from the AEE execution-evidence contract envelope (Spec 009 R6): the engine's R4 outcome is carried into the evaluator's outcome vocabulary, never rescaled or reinterpreted."

# jq with the shared definitions and vocabulary bound.
run_jq() {
    local filter="$1"; shift
    jq "${JQ_ARGS[@]}" --arg TIMESTAMP "$TIMESTAMP" "$JQ_DEFS $filter" "$@"
}

emit_and_exit() {
    local result_json="$1"
    local outcome
    outcome="$(jq -r .outcome <<<"$result_json")"
    if [[ -n "$OUTPUT" ]]; then
        printf '%s\n' "$result_json" > "$OUTPUT"
        echo "Execution evidence result written to $OUTPUT"
    else
        printf '%s\n' "$result_json"
    fi
    case "$outcome" in
        pass) exit 0 ;;
        gather_evidence) exit 1 ;;
        *) exit 2 ;;
    esac
}

error_result() {
    # $1 finding id, $2 description, $3 problem, $4 error kind, $5 document json (or null)
    local result
    result="$(run_jq '
        ($doc | if type == "object" then
            {contract: (if (.contract | type) == "string" then .contract else null end),
             contract_version: (if (.contract_version | type) == "string" then .contract_version else null end)}
         else {contract: null, contract_version: null} end) as $identity
        | shell($phase; "block"; $description;
            [{
                id: $fid, severity: "critical", kind: "schema_violation",
                subject: $basename,
                description: $description[0:500],
                evidence_refs: [{ref: $basename, kind: "observed", description: $problem[0:500]}],
                provenance_refs: [$basename],
                uncertainty: "none",
                recommended_action: "block",
                rationale: $RATIONALE
            }];
            $basename;
            ($identity + {error: $kind, problem: $problem}))
    ' --arg phase "$PHASE" --arg basename "$BASENAME" \
      --arg fid "$1" --arg description "$2" --arg problem "$3" --arg kind "$4" \
      --arg RATIONALE "$RATIONALE" \
      --argjson doc "$5" -n)"
    emit_and_exit "$result"
}

# -- Read and parse -----------------------------------------------------------
if [[ ! -r "$ENVELOPE" ]]; then
    error_result "EE-CONTRACT-INVALID" \
        "Invalid execution-evidence contract envelope '$BASENAME': the envelope file could not be read. The envelope was not composed; a malformed contract fails closed, never toward pass." \
        "the envelope file could not be read" "invalid_envelope" "null"
fi

if ! DOC="$(jq -c . "$ENVELOPE" 2>/dev/null)"; then
    error_result "EE-CONTRACT-INVALID" \
        "Invalid execution-evidence contract envelope '$BASENAME': malformed JSON: the envelope is not valid JSON. The envelope was not composed; a malformed contract fails closed, never toward pass." \
        "malformed JSON: the envelope is not valid JSON" "invalid_envelope" "null"
fi

# -- Validate -------------------------------------------------------------------
VALIDATION="$(run_jq 'validate' <<<"$DOC")"
PROBLEM="$(jq -r '.problem // empty' <<<"$VALIDATION")"
IS_VERSION="$(jq -r '.version' <<<"$VALIDATION")"

if [[ -n "$PROBLEM" && "$IS_VERSION" == "true" ]]; then
    VERSION_TEXT="$(jq -r 'if (.contract_version | type) == "string" then "\u0027\(.contract_version)\u0027" else (.contract_version | tojson) end' <<<"$DOC")"
    error_result "EE-CONTRACT-VERSION" \
        "Unsupported execution-evidence contract version $VERSION_TEXT: this adapter reads version 1.0. The envelope was not composed; an unknown contract version is an explicit error outcome, never a pass (Spec 009 R6.2)." \
        "$PROBLEM" "unsupported_contract_version" "$DOC"
fi
if [[ -n "$PROBLEM" ]]; then
    error_result "EE-CONTRACT-INVALID" \
        "Invalid execution-evidence contract envelope '$BASENAME': $PROBLEM. The envelope was not composed; a malformed contract fails closed, never toward pass." \
        "$PROBLEM" "invalid_envelope" "$DOC"
fi

# -- Adapt ----------------------------------------------------------------------
RESULT="$(run_jq '
    def mapping:
        {
            failed: ["block", "critical", "contradiction", "none", "block"],
            collection_error: ["block", "critical", "coverage_gap", "none", "block"],
            untrusted: ["block", "critical", "provenance_gap", "none", "block"],
            incomplete: ["gather_evidence", "high", "coverage_gap", "none", "gather_evidence"],
            missing: ["gather_evidence", "high", "missing_evidence", "insufficient_evidence", "gather_evidence"],
            stale: ["gather_evidence", "medium", "missing_evidence", "none", "gather_evidence"],
            unknown: ["gather_evidence", "medium", "missing_evidence", "insufficient_evidence", "gather_evidence"]
        };
    def severity_order: {critical: 0, high: 1, medium: 2, low: 3, info: 4};
    def req_finding:
        (.outcome) as $outcome
        | (mapping[$outcome]) as $m
        | ([.records[] | (if (.applicability | type) == "object" then .applicability.status else "none" end)] | unique) as $statuses
        | ([.records[] | (.effective_producer_class // "none")] | unique) as $classes
        | {
            id: "EE-\(.requirement_id)",
            severity: $m[1],
            kind: $m[2],
            subject: .requirement_id,
            description: (
                "Execution evidence for requirement \u0027\(.requirement_id)\u0027 is \u0027\($outcome)\u0027: \(.records | length) record(s) behind the outcome; applicability: \(if ($statuses | length) == 0 then "none" else ($statuses | join(", ")) end); effective producer class(es): \(if ($classes | length) == 0 then "none" else ($classes | join(", ")) end)."
            )[0:500],
            evidence_refs: [
                .records[] | {
                    ref: (.record_id // "unparseable-record"),
                    kind: "observed",
                    description: (
                        "record \(.record_id // "unparseable"): outcome \(.outcome), content hash \(.content_hash // "none"), applicability \(if (.applicability | type) == "object" then .applicability.status else "none" end)"
                    )[0:500]
                }
            ],
            provenance_refs: [.records[] | .record_id | select(. != null)],
            uncertainty: $m[3],
            recommended_action: $m[4],
            rationale: $RATIONALE
          };
    if (.requirements | length) == 0 then
        shell($phase; "block";
            "Execution evidence (AEE execution-evidence contract v1.0): the envelope names no requirements. Composed outcome: block.";
            [{
                id: "EE-NO-REQUIREMENTS", severity: "critical", kind: "missing_evidence",
                subject: "aee.execution-evidence",
                description: "The execution-evidence contract envelope names no requirements: no execution evidence was presented for any requirement. Absence of evidence is not a pass.",
                evidence_refs: [],
                provenance_refs: [$basename],
                uncertainty: "insufficient_evidence",
                recommended_action: "block",
                rationale: $RATIONALE
            }];
            $basename;
            {contract: .contract, contract_version: .contract_version, requirements: []})
    else
        ([.requirements[] | select(.outcome != "verified_passing") | req_finding]
         | sort_by([severity_order[.severity], .id])) as $findings
        | ([.requirements[] | if .outcome == "verified_passing" then "pass" else mapping[.outcome][0] end]) as $mapped
        | (if ($mapped | index("block")) != null then "block"
           elif ($mapped | index("gather_evidence")) != null then "gather_evidence"
           else "pass" end) as $outcome
        | ([["verified_passing", "failed", "collection_error", "incomplete", "stale", "untrusted", "unknown", "missing"][] as $name
            | "\($name)=\([.requirements[] | select(.outcome == $name)] | length)"] | join(", ")) as $counts
        | shell($phase; $outcome;
            "Execution evidence (AEE execution-evidence contract v1.0): \(.requirements | length) requirement(s) — \($counts). Composed outcome: \($outcome).";
            $findings; $basename;
            {contract: .contract, contract_version: .contract_version, requirements: .requirements})
    end
' --arg phase "$PHASE" --arg basename "$BASENAME" --arg RATIONALE "$RATIONALE" <<<"$DOC")"

emit_and_exit "$RESULT"
