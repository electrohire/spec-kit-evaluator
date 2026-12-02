# Adapt an AEE execution-evidence contract envelope to a result.
#
# Usage:
#   .\execution-evidence-adapter.ps1 -Envelope <path> -Phase <phase> [-Output <path>]
#
# The evaluator side of the AEE execution-evidence contract (engine
# Spec 009 R6), at parity with the Python and Bash adapters on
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
#     in the same order; the problem strings are the adapters' own
#     canonical set, identical in all three adapters (not the engine
#     loader's strings).
#   * The envelope's per-requirement data is carried verbatim in
#     metadata.execution_evidence — never merged or rescored.
#
# Exit codes: 0 pass, 1 gather_evidence, 2 block or hard error.
#
# Note: the script ends with `exit <code>`; invoke it as a child
# process (pwsh -File ...) when the caller needs to keep running.

param(
    [Parameter(Mandatory=$true)]
    [string]$Envelope,

    [Parameter(Mandatory=$true)]
    [string]$Phase,

    [string]$Output
)

$ErrorActionPreference = "Stop"

# The result is JSON consumed byte-for-byte across shells: stdout is
# UTF-8 regardless of the host console code page (the Python adapter
# reconfigures its stdio the same way).
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new() } catch { }

$script:ContractName = "aee.execution-evidence"
$script:SupportedVersions = @("1.0")
$script:Phases = @(
    "after_specify", "after_plan", "after_tasks", "after_implement",
    "after_analyze", "after_checklist", "after_clarify",
    "after_constitution", "after_converge", "after_taskstoissues"
)
$script:EngineOutcomes = @(
    "verified_passing", "failed", "collection_error", "incomplete",
    "stale", "untrusted", "unknown", "missing"
)
$script:ProducerClasses = @("trusted_ci", "locally_observed", "agent_asserted")
$script:ApplicabilityStatuses = @("applies", "stale", "unknown")
$script:FreshnessClasses = @("fresh", "recent", "stale", "unknown")
$script:TopFields = @("contract", "contract_version", "requirements")
$script:RequirementFields = @("requirement_id", "outcome", "records")
$script:RecordFields = @(
    "record_id", "content_hash", "outcome", "claimed_producer_class",
    "effective_producer_class", "applicability", "date_freshness",
    "counted", "superseded_by"
)
$script:ApplicabilityFields = @(
    "status", "relevant_changes", "missing_test_ids", "understated_scope_paths"
)
$script:SeverityOrder = @{ critical = 0; high = 1; medium = 2; low = 3; info = 4 }
$script:Rationale = "Composed from the AEE execution-evidence contract envelope (Spec 009 R6): the engine's R4 outcome is carried into the evaluator's outcome vocabulary, never rescaled or reinterpreted."

# engine outcome -> (evaluator outcome, severity, kind, uncertainty, action)
$script:Mapping = @{
    failed           = @("block", "critical", "contradiction", "none", "block")
    collection_error = @("block", "critical", "coverage_gap", "none", "block")
    untrusted        = @("block", "critical", "provenance_gap", "none", "block")
    incomplete       = @("gather_evidence", "high", "coverage_gap", "none", "gather_evidence")
    missing          = @("gather_evidence", "high", "missing_evidence", "insufficient_evidence", "gather_evidence")
    stale            = @("gather_evidence", "medium", "missing_evidence", "none", "gather_evidence")
    unknown          = @("gather_evidence", "medium", "missing_evidence", "insufficient_evidence", "gather_evidence")
}

function Get-GateExitCode([string]$Outcome) {
    switch ($Outcome) {
        "pass" { return 0 }
        "gather_evidence" { return 1 }
        default { return 2 }
    }
}

function Limit-Text([string]$Text) {
    if ($Text.Length -gt 500) { return $Text.Substring(0, 500) }
    return $Text
}

function Get-Rep($Value) {
    # Render a scalar for a problem string, identically in all three
    # adapters: strings single-quoted, other scalars in JSON form.
    if ($Value -is [string]) { return "'$Value'" }
    if ($null -eq $Value) { return "null" }
    return (ConvertTo-Json $Value -Compress)
}

function Get-TypeName($Value) {
    if ($null -eq $Value) { return "NoneType" }
    if ($Value -is [string]) { return "str" }
    if ($Value -is [bool]) { return "bool" }
    if ($Value -is [System.Array]) { return "list" }
    if ($Value -is [double] -or $Value -is [float] -or $Value -is [decimal]) {
        if ([double]$Value -eq [math]::Floor([double]$Value)) { return "int" }
        return "float"
    }
    return "int"
}

function Test-InList($Value, $List) {
    # Case-sensitive membership (PowerShell's -contains is not).
    foreach ($item in $List) {
        if ($item -ceq $Value) { return $true }
    }
    return $false
}

function Get-FieldProblem($Obj, [string[]]$Expected, [string]$Where) {
    $names = @($Obj.PSObject.Properties.Name)
    $unknown = @($names | Where-Object { $Expected -notcontains $_ } | Sort-Object)
    if ($unknown.Count -gt 0) {
        return "$Where carries unknown field(s): $($unknown -join ', ')"
    }
    $missing = @($Expected | Where-Object { $names -notcontains $_ } | Sort-Object)
    if ($missing.Count -gt 0) {
        return "$Where is missing field(s): $($missing -join ', ')"
    }
    return $null
}

function Get-StringListProblem($Value, [string]$Where) {
    if ($Value -isnot [System.Array]) { return "$Where must be a list of strings" }
    foreach ($item in $Value) {
        if ($item -isnot [string]) { return "$Where must be a list of strings" }
    }
    return $null
}

function Get-RecordProblem($Record, [string]$Where) {
    if ($Record -isnot [System.Management.Automation.PSCustomObject]) {
        return "$Where must be a JSON object"
    }
    $problem = Get-FieldProblem $Record $script:RecordFields $Where
    if ($problem) { return $problem }
    if ($null -ne $Record.record_id -and $Record.record_id -isnot [string]) {
        return "$Where.record_id must be a string or null"
    }
    if ($null -ne $Record.content_hash -and $Record.content_hash -isnot [string]) {
        return "$Where.content_hash must be a string or null"
    }
    if (-not (Test-InList $Record.outcome $script:EngineOutcomes)) {
        return "$Where.outcome $(Get-Rep $Record.outcome) is not an R4 outcome"
    }
    foreach ($classField in @("claimed_producer_class", "effective_producer_class")) {
        $value = $Record.$classField
        if ($null -ne $value -and -not (Test-InList $value $script:ProducerClasses)) {
            return "$Where.$classField $(Get-Rep $value) is not an R5 producer class"
        }
    }
    $applicability = $Record.applicability
    if ($null -ne $applicability) {
        if ($applicability -isnot [System.Management.Automation.PSCustomObject]) {
            return "$Where.applicability must be an object or null"
        }
        $problem = Get-FieldProblem $applicability $script:ApplicabilityFields "$Where.applicability"
        if ($problem) { return $problem }
        if (-not (Test-InList $applicability.status $script:ApplicabilityStatuses)) {
            return "$Where.applicability.status $(Get-Rep $applicability.status) is not an R3 applicability status"
        }
        foreach ($listField in @("relevant_changes", "missing_test_ids", "understated_scope_paths")) {
            $problem = Get-StringListProblem $applicability.$listField "$Where.applicability.$listField"
            if ($problem) { return $problem }
        }
    }
    if ($null -ne $Record.date_freshness -and -not (Test-InList $Record.date_freshness $script:FreshnessClasses)) {
        return "$Where.date_freshness $(Get-Rep $Record.date_freshness) is not an FR-8.6 freshness class"
    }
    if ($Record.counted -isnot [bool]) {
        return "$Where.counted must be a boolean"
    }
    if ($null -ne $Record.superseded_by -and $Record.superseded_by -isnot [string]) {
        return "$Where.superseded_by must be a string or null"
    }
    return $null
}

function Get-RequirementProblem($Requirement, [string]$Where) {
    if ($Requirement -isnot [System.Management.Automation.PSCustomObject]) {
        return "$Where must be a JSON object"
    }
    $problem = Get-FieldProblem $Requirement $script:RequirementFields $Where
    if ($problem) { return $problem }
    if ($Requirement.requirement_id -isnot [string] -or $Requirement.requirement_id -eq "") {
        return "$Where.requirement_id must be a non-empty string"
    }
    if (-not (Test-InList $Requirement.outcome $script:EngineOutcomes)) {
        return "$Where.outcome $(Get-Rep $Requirement.outcome) is not an R4 outcome"
    }
    if ($Requirement.records -isnot [System.Array]) {
        return "$Where.records must be a list"
    }
    for ($i = 0; $i -lt $Requirement.records.Count; $i++) {
        $problem = Get-RecordProblem $Requirement.records[$i] "$Where.records[$i]"
        if ($problem) { return $problem }
    }
    return $null
}

function Test-Envelope($Document) {
    # Returns @{ problem = <string or $null>; version = <bool> }.
    if ($Document -isnot [System.Management.Automation.PSCustomObject]) {
        return @{ problem = "the envelope must be a JSON object, got $(Get-TypeName $Document)"; version = $false }
    }
    $problem = Get-FieldProblem $Document $script:TopFields "the envelope"
    if ($problem) { return @{ problem = $problem; version = $false } }
    if ($Document.contract -cne $script:ContractName) {
        return @{ problem = "unknown contract $(Get-Rep $Document.contract)"; version = $false }
    }
    if (-not (Test-InList $Document.contract_version $script:SupportedVersions)) {
        return @{ problem = "unsupported contract version $(Get-Rep $Document.contract_version)"; version = $true }
    }
    if ($Document.requirements -isnot [System.Array]) {
        return @{ problem = "'requirements' must be a list"; version = $false }
    }
    for ($i = 0; $i -lt $Document.requirements.Count; $i++) {
        $problem = Get-RequirementProblem $Document.requirements[$i] "requirements[$i]"
        if ($problem) { return @{ problem = $problem; version = $false } }
    }
    return @{ problem = $null; version = $false }
}

function New-Shell([string]$Outcome, [string]$Summary, $Findings, [string]$Basename, $ExecutionEvidence) {
    return [ordered]@{
        schema_version = "1.0"
        evaluator = [ordered]@{ id = "aee-execution-evidence"; version = "1.0.0"; name = "AEE Execution Evidence Adapter" }
        phase = $Phase
        outcome = $Outcome
        summary = (Limit-Text $Summary)
        findings = @($Findings)
        next_action = [ordered]@{
            kind = $Outcome
            target_phase = $null
            message = "Execution evidence outcome: $Outcome."
        }
        metadata = [ordered]@{
            timestamp = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            duration_ms = 0
            artifacts_evaluated = @($Basename)
            deterministic = $true
            execution_evidence = $ExecutionEvidence
        }
        state = [ordered]@{}
    }
}

function New-ErrorResult([string]$FindingId, [string]$Description, [string]$Problem, [string]$ErrorKind, $Document) {
    $basename = [System.IO.Path]::GetFileName($Envelope)
    $finding = [ordered]@{
        id = $FindingId
        severity = "critical"
        kind = "schema_violation"
        subject = $basename
        description = (Limit-Text $Description)
        evidence_refs = @(
            [ordered]@{ ref = $basename; kind = "observed"; description = (Limit-Text $Problem) }
        )
        provenance_refs = @($basename)
        uncertainty = "none"
        recommended_action = "block"
        rationale = $script:Rationale
    }
    $contract = $null
    $version = $null
    if ($Document -is [System.Management.Automation.PSCustomObject]) {
        if ($Document.contract -is [string]) { $contract = $Document.contract }
        if ($Document.contract_version -is [string]) { $version = $Document.contract_version }
    }
    $ee = [ordered]@{
        contract = $contract
        contract_version = $version
        error = $ErrorKind
        problem = $Problem
    }
    return (New-Shell "block" $Description @($finding) $basename $ee)
}

function Emit-Result($Result) {
    $json = $Result | ConvertTo-Json -Depth 20
    if ($Output) {
        $parent = Split-Path $Output -Parent
        if ($parent -and -not (Test-Path $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        $json | Set-Content -Path $Output -Encoding UTF8
        Write-Host "Execution evidence result written to $Output"
    } else {
        Write-Output $json
    }
    exit (Get-GateExitCode $Result.outcome)
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if (-not (Test-InList $Phase $script:Phases)) {
    [Console]::Error.WriteLine("Error: unknown phase '$Phase'.")
    exit 2
}

$basename = [System.IO.Path]::GetFileName($Envelope)

try {
    $raw = Get-Content -Path $Envelope -Raw -ErrorAction Stop
} catch {
    $problem = "the envelope file could not be read"
    Emit-Result (New-ErrorResult "EE-CONTRACT-INVALID" `
        "Invalid execution-evidence contract envelope '$basename': $problem. The envelope was not composed; a malformed contract fails closed, never toward pass." `
        $problem "invalid_envelope" $null)
}

try {
    $document = $raw | ConvertFrom-Json -ErrorAction Stop
} catch {
    $problem = "malformed JSON: the envelope is not valid JSON"
    Emit-Result (New-ErrorResult "EE-CONTRACT-INVALID" `
        "Invalid execution-evidence contract envelope '$basename': $problem. The envelope was not composed; a malformed contract fails closed, never toward pass." `
        $problem "invalid_envelope" $null)
}

$verdict = Test-Envelope $document
if ($verdict.problem -and $verdict.version) {
    $versionText = Get-Rep $document.contract_version
    Emit-Result (New-ErrorResult "EE-CONTRACT-VERSION" `
        "Unsupported execution-evidence contract version ${versionText}: this adapter reads version 1.0. The envelope was not composed; an unknown contract version is an explicit error outcome, never a pass (Spec 009 R6.2)." `
        $verdict.problem "unsupported_contract_version" $document)
}
if ($verdict.problem) {
    Emit-Result (New-ErrorResult "EE-CONTRACT-INVALID" `
        "Invalid execution-evidence contract envelope '$basename': $($verdict.problem). The envelope was not composed; a malformed contract fails closed, never toward pass." `
        $verdict.problem "invalid_envelope" $document)
}

$requirements = @($document.requirements)

if ($requirements.Count -eq 0) {
    $finding = [ordered]@{
        id = "EE-NO-REQUIREMENTS"
        severity = "critical"
        kind = "missing_evidence"
        subject = $script:ContractName
        description = "The execution-evidence contract envelope names no requirements: no execution evidence was presented for any requirement. Absence of evidence is not a pass."
        evidence_refs = @()
        provenance_refs = @($basename)
        uncertainty = "insufficient_evidence"
        recommended_action = "block"
        rationale = $script:Rationale
    }
    $ee = [ordered]@{
        contract = $document.contract
        contract_version = $document.contract_version
        requirements = @()
    }
    Emit-Result (New-Shell "block" `
        "Execution evidence (AEE execution-evidence contract v1.0): the envelope names no requirements. Composed outcome: block." `
        @($finding) $basename $ee)
}

$findings = @()
$mapped = @()
foreach ($requirement in $requirements) {
    if ($requirement.outcome -eq "verified_passing") {
        $mapped += "pass"
        continue
    }
    $m = $script:Mapping[$requirement.outcome]
    $mapped += $m[0]
    $records = @($requirement.records)
    $statuses = @($records | ForEach-Object {
        if ($_.applicability -is [System.Management.Automation.PSCustomObject]) { $_.applicability.status } else { "none" }
    } | Sort-Object -Unique)
    $classes = @($records | ForEach-Object {
        if ($_.effective_producer_class) { $_.effective_producer_class } else { "none" }
    } | Sort-Object -Unique)
    $statusText = if ($statuses.Count -eq 0) { "none" } else { $statuses -join ", " }
    $classText = if ($classes.Count -eq 0) { "none" } else { $classes -join ", " }
    $description = "Execution evidence for requirement '$($requirement.requirement_id)' is '$($requirement.outcome)': $($records.Count) record(s) behind the outcome; applicability: $statusText; effective producer class(es): $classText."
    $evidenceRefs = @($records | ForEach-Object {
        $refId = if ($_.record_id) { $_.record_id } else { "unparseable" }
        $refField = if ($_.record_id) { $_.record_id } else { "unparseable-record" }
        $hash = if ($_.content_hash) { $_.content_hash } else { "none" }
        $status = if ($_.applicability -is [System.Management.Automation.PSCustomObject]) { $_.applicability.status } else { "none" }
        [ordered]@{
            ref = $refField
            kind = "observed"
            description = (Limit-Text "record ${refId}: outcome $($_.outcome), content hash $hash, applicability $status")
        }
    })
    $provenanceRefs = @($records | ForEach-Object { $_.record_id } | Where-Object { $null -ne $_ })
    $findings += [ordered]@{
        id = "EE-$($requirement.requirement_id)"
        severity = $m[1]
        kind = $m[2]
        subject = $requirement.requirement_id
        description = (Limit-Text $description)
        evidence_refs = $evidenceRefs
        provenance_refs = $provenanceRefs
        uncertainty = $m[3]
        recommended_action = $m[4]
        rationale = $script:Rationale
    }
}

$findings = @($findings | Sort-Object -Property `
    @{ Expression = { $script:SeverityOrder[$_["severity"]] } }, `
    @{ Expression = { $_["id"] } })

$outcome = "pass"
foreach ($candidate in @("block", "gather_evidence", "iterate", "clarify", "warn", "pass")) {
    if ($mapped -contains $candidate) { $outcome = $candidate; break }
}

$countParts = @()
foreach ($name in $script:EngineOutcomes) {
    $count = @($requirements | Where-Object { $_.outcome -eq $name }).Count
    $countParts += "$name=$count"
}
$summary = "Execution evidence (AEE execution-evidence contract v1.0): $($requirements.Count) requirement(s) — $($countParts -join ', '). Composed outcome: $outcome."
$ee = [ordered]@{
    contract = $document.contract
    contract_version = $document.contract_version
    requirements = $document.requirements
}
Emit-Result (New-Shell $outcome $summary $findings $basename $ee)
