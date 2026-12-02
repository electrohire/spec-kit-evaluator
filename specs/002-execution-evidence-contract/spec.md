# Feature Specification: Execution-Evidence Contract Adapter (engine Spec 009 R6, evaluator half)

**Feature Branch**: `impl/009-execution-evidence-contract`

**Created**: 2026-11-29

**Status**: Implemented on this branch (2026-11-29). OD-009-2 is
settled below, in this repo's own change, as the engine spec's gate
requires — before any adapter shipped.

**Input**: Engine Spec 009 (execution evidence) R6 in
`electrohire/applied-epistemic-engineering`
(`specs/009-execution-evidence/spec.md`), under evaluator issue #17
(version the gate contracts without duplicating AEE semantics). The
engine publishes a versioned contract envelope — contract
`aee.execution-evidence`, version `1.0`, its own schema version,
independent of the methodology version — carrying, per requirement:
the R4 outcome (`verified_passing`, `failed`, `collection_error`,
`incomplete`, `stale`, `untrusted`, `unknown`, `missing`), the record
references and content hashes behind it, the claimed and effective
producer classes, and the applicability facts. This change is the
evaluator side: envelope validation and deterministic composition.

## OD-009-2 — the preflight representation (SETTLED)

**Decision: a compatible existing-phase envelope. No new phase.**

The execution-evidence evaluation is issued as an ordinary evaluator
result — the shipped result schema, unmodified — at whichever
existing phase the caller names, produced by a dedicated adapter
(`aee-execution-evidence`) whose input is the engine's contract
envelope. Composition then proceeds through the unchanged composers.

Rationale, against the evaluator's actual phase model:

1. **The phase vocabulary is the host's hook surface, and it has no
   preflight hook.** `extension.yml` registers only `after_*` hooks,
   and the result schema's `phase` enum is exactly those hooks. A
   new phase (say `before_implement`, or a generic `preflight`)
   would name a lifecycle point nothing fires: no hook would ever
   produce or request such a result, so the phase would exist only
   as vocabulary. The engine spec states the same constraint from
   its side (R6.3): it does not invent a hook the evaluator does not
   have.
2. **The semantics already fit.** Execution evidence answers "did
   the work's tests actually run, on this code, from a credited
   producer" — a judgment *about* a completed phase's output, which
   is precisely what an `after_*` evaluation is. Issued at
   `after_implement` (or any phase the pipeline chooses), the
   adapter's result gates the same lifecycle point as every other
   evaluator, under the same composition.
3. **The result schema already carries the surface.** Findings hold
   the per-requirement outcomes with the record references and
   hashes as evidence and provenance refs; `metadata` carries the
   envelope's per-requirement data verbatim (the lane-pairing
   discipline of Spec 004 P5: carried through, never merged or
   rescored). A new phase would buy nothing and would force a
   result-schema version decision plus new phase handling in every
   consumer.
4. **Least invention, and reversible.** If a future host grows a
   genuine preflight hook, the adapter's result can be issued at
   that phase with no change to the contract, the mapping, or the
   validation — the decision costs nothing to revisit, while a
   premature phase would be a published vocabulary to retract.

The alternative — a new result phase — is therefore rejected: it
invents a hook, changes the schema's phase enum, and expresses no
gate the existing phases cannot.

## The adapter contract

Three implementations of one contract —
`scripts/python/execution_evidence_adapter.py`,
`scripts/bash/execution-evidence-adapter.sh`,
`scripts/powershell/execution-evidence-adapter.ps1` — each taking an
envelope file and an existing phase, each emitting one standard
evaluator result (stdout, or a file with `--output` / `-Output`).

- **Registration.** The three adapters are registered in
  `extension.yml` under `provides.scripts`
  (`execution-evidence-adapter`, `execution-evidence-adapter-sh`,
  `execution-evidence-adapter-ps`). They are deliberately not
  entries in `evaluators.yml`: that file registers result-producing
  evaluators (spec-structure); the adapters are a contract surface
  invoked on an envelope, not discovered evaluators.

- **Validation** mirrors the engine's strict loader
  (`aee.execution_contract.load_contract_envelope`) check for check,
  in the same order: JSON object;
  exact top-level fields; known contract name; supported contract
  version; per-requirement and per-record fields, outcome,
  producer-class, applicability, and freshness vocabularies. The
  problem strings are the adapters' own canonical set — identical
  across the three adapters, deliberately not the engine loader's
  strings (the loader's carry reader-context suffixes the adapters
  do not reproduce). Scalar
  values in problem strings render identically in all three
  (strings single-quoted, other scalars in JSON form).
- **Error outcomes are outcomes, not crashes.** An unsupported
  contract version yields a blocking `schema_violation` result
  naming the version (`EE-CONTRACT-VERSION`); any other validation
  failure, an unreadable file, or malformed JSON yields the same
  shape naming the first problem (`EE-CONTRACT-INVALID`). Neither is
  ever a pass (engine Spec 009 R6.2). An envelope naming no
  requirements is a block (`EE-NO-REQUIREMENTS`): absence of
  evidence is not a pass, as everywhere in this contract.
- **The mapping is fixed** — composed, never rescaled, never
  invented:

  | Engine outcome | Evaluator outcome | Severity | Finding kind | Uncertainty |
  |---|---|---|---|---|
  | `verified_passing` | `pass` (no finding) | — | — | — |
  | `failed` | `block` | critical | `contradiction` | none |
  | `collection_error` | `block` | critical | `coverage_gap` | none |
  | `untrusted` | `block` | critical | `provenance_gap` | none |
  | `incomplete` | `gather_evidence` | high | `coverage_gap` | none |
  | `missing` | `gather_evidence` | high | `missing_evidence` | insufficient_evidence |
  | `stale` | `gather_evidence` | medium | `missing_evidence` | none |
  | `unknown` | `gather_evidence` | medium | `missing_evidence` | insufficient_evidence |

  The result outcome is the strict composition (the composers'
  precedence) of the per-requirement mapped outcomes. One finding
  per non-passing requirement, its evidence refs naming the records
  and their content hashes. The envelope's per-requirement data is
  carried verbatim in `metadata.execution_evidence`.
- **Exit codes** follow the gate contract: 0 pass, 1
  gather_evidence, 2 block or hard error (bad arguments, unknown
  phase).

## Acceptance

- `tests/test_execution_evidence_adapter.py`: the three adapters
  over the shared fixture corpus
  (`tests/fixtures/execution-evidence/`, genuine engine output — see
  its PROVENANCE.md) produce deep-identical results (modulo the run
  timestamp), the expected outcomes, and the expected exit codes for
  the R6 case set: complete, conflicting, stale, blocking,
  incomplete, empty, unknown-version, malformed. Every result
  validates against the shipped evaluator-result schema.
- The adapted result composes as a first-class result: beside
  another evaluator's `warn` result, a passing envelope composes to
  `warn` / exit 0 and a conflicting envelope to `block` / exit 2,
  identically through all three composers under strict composition.
- Released envelopes keep working: the fixtures are engine output at
  contract version 1.0, and the engine side pins the same version
  with its own frozen-envelope test.
