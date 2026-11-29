# Execution-evidence contract fixtures — provenance

The `envelope.json` files in this directory are inputs to the
execution-evidence adapter parity tests
(`tests/test_execution_evidence_adapter.py`). They are AEE
execution-evidence contract envelopes (engine Spec 009 R6, contract
`aee.execution-evidence` version `1.0`).

`complete`, `conflicting`, `stale`, `blocking`, `incomplete`, and
`empty` were produced by the engine itself
(`applied-epistemic-engineering` at the Phase 4 change): real
execution records were ingested and checked with
`aee.execution.ingest_execution_record` /
`aee.execution_check.check_requirement`, and the envelope was built
by `aee.execution_contract.build_contract_envelope`. They are engine
output, not hand-written approximations of it:

- `complete` — R1, R2 `verified_passing`.
- `conflicting` — R1 `verified_passing`, R2 `failed` (composition
  must never upgrade this to a pass).
- `stale` — R1 `stale`, R2 `unknown`, R3 `missing` (no record).
- `blocking` — R1 `collection_error`, R2 `untrusted` (artifact hash
  tampered).
- `incomplete` — R1 `incomplete` (partial test inventory).
- `empty` — no requirements at all.

`unknown-version` and `malformed` are deliberate corruptions of
`complete`, made by hand for the error paths: `unknown-version`
carries `contract_version: "2.0"` (an explicit error outcome, never
a pass), and `malformed` carries the non-vocabulary outcome
`"passed"` for R2 (a blocking contract violation).
