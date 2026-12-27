# ci-diag — hosted diagnosis and Linux resource verification assets

These files are verification aids prepared in phase C3-R1. They are **not**
part of the jobcompat v0.3.2 release candidate and they are not packaged
into the gem (`jobcompat.gemspec` packages `lib/**/*.rb`, `exe/*`,
`docs/*.md`, `README.md`, `CHANGELOG.md`, `SECURITY.md`, `LICENSE` only).

## Identities kept separate

| Id. | Meaning | Value |
| --- | --- | --- |
| A | Approved release candidate (unchanged) | commit `48c00f3804b6b7e54def31ad6620cddc6211dc4d`, tree `0e48039b4c106b783f615d3fd4ae412a0b230032` (branch `fix/jobcompat-v0.3.2-security`) |
| B | Diagnosis ref that carries these assets | branch `diag/jobcompat-v032-c3` |
| C | Post-remediation candidate (if any) | not created in C3-R1 |
| D | Linux resource workflow and runner | `.github/workflows/jobcompat-linux-resource.yml` + `ci-diag/resource/` |

## Contents

- `diagnose/c3_diagnose.sh` — hosted diagnosis probes for the 4 CI failures in
  `test/integration/git_limits_test.rb` (run 52071412411). It prints versions,
  exit codes and byte counts only; payload data is never printed.
- `resource/resource_linux.sh` — Linux port of the C1-R7 resource runner
  (`resource_r7.sh`). The 27 fixtures (lines 52–241 of the original) are copied
  verbatim; only the platform-dependent measurement is replaced.
- `resource/measure_linux.rb` — measures one command: process-group peak RSS
  sum (bytes, sampled from `/proc`), wall seconds, exit status, leftover
  processes.
- `resource/candidate.txt` — the candidate identity the resource runner
  requires (`candidate_commit`, `candidate_tree`, manifest, base).

## Workflows

- `.github/workflows/jobcompat-c3-diagnostics.yml` — push to
  `diag/jobcompat-v032-c3` only. Checks out candidate A, verifies its
  identity, runs the diagnosis probes and a preliminary resource harness
  smoke. The smoke is not a formal 27-condition verification.
- `.github/workflows/jobcompat-linux-resource.yml` — push to
  `verify/jobcompat-v032-resource` only, Ruby 3.3 / 3.4 / 4.0. Checks out the
  candidate named in `candidate.txt`, verifies its identity and runs the 27
  conditions. A formal run needs a separate Owner approval for the pinned
  candidate.

Both workflows use `permissions: contents: read`, the same action pins as
`ci.yml`, no secrets and no release operation.

## Local use

```sh
# Resource runner (27 conditions). OUT receives the full report.
# The candidate work tree must be a clean git checkout whose HEAD and tree
# match candidate.txt. JC_REQUIRE_IDENTITY=1 makes a mismatch fatal (exit 2).
sh ci-diag/resource/resource_linux.sh OUT [CANDIDATE_WT]

# Diagnosis probes. Run from the candidate work tree (or set JC_WT).
# Reports are written below JC_DIAG_OUT (default: ./c3-diag-out).
sh ci-diag/diagnose/c3_diagnose.sh
```

Exit codes of the resource runner: `0` all 27 conditions met, `1` at least one
condition failed, `2` harness or identity error.
