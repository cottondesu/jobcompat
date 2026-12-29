# jobcompat v0.3.2 Security Specification

This specification is normative for jobcompat 0.3.2. It amends
[spec-v0.1.md](spec-v0.1.md), [spec-v0.3.md](spec-v0.3.md), and
[spec-v0.3.1.md](spec-v0.3.1.md) only where stated; those documents stay
unchanged as history. JSON `schema_version` stays `3`, the configuration
`version` stays `1`, JC001–JC007 semantics, rolling comparison, `--explain`,
and the exit codes 0 / 1 / 2 are unchanged.

## 1. Scope and non-goals

v0.3.2 closes the four findings reported by Codex Security for v0.3.1:

| Finding | Change |
| --- | --- |
| SEC-01 (PR checkout controls the compatibility gate) | The default policy is read only from the resolved base commit; new `--gate` flag for protected CI |
| SEC-02 (unbounded Git blob reads) | Fixed resource limits on Git tree, blob, and transport I/O, parser traversal, retained data, diagnostics, and output |
| SEC-03 (quadratic alias traversal) | Alias identity, chain depth, chain element, and resolution work budgets; existing resolver semantics kept |
| SEC-04 (default config follows symlinks and echoes diagnostics) | Symlink-safe config open for explicit paths, base-commit-only default policy, fixed diagnostic text |

Non-goals: no new compatibility rules, no JSON field additions, no memoized
alias resolver, no new runtime dependency, no change to the Sidekiq producer
coverage.

## 2. Threat model

Untrusted input is the content of the checked-out revision that a
contributor controls:

- any `.jobcompat.yml` in the working tree, index, or head revision;
- oversized, numerous, or deeply nested source blobs and Git objects;
- alias graphs with long chains, cycles, or shared suffixes;
- a `.jobcompat.yml` that is a symlink, directory, FIFO, or oversized file;
- YAML keys, tags, aliases, and byte sequences that carry control characters
  or markers.

Trusted input: the resolved base commit (the comparison source), an operator
supplied `--config PATH`, and the CI workflow definition, flags, and the
installed gem binary.

A completed run with exit 0 means "no proven compatibility errors under the
loaded policy". Warnings (JC006, JC007) never become pass claims.

## 3. Trusted configuration contract

### 3.1 Default policy: base commit only

`jobcompat check --base REF` resolves the base ref once to a commit SHA. The
policy is the `.jobcompat.yml` blob at the root of that same commit:

- `git ls-tree -l -z <base sha> -- :(literal).jobcompat.yml` (non-recursive,
  at most one entry) decides presence and mode;
- only mode `100644` or `100755` with type `blob` is accepted; a directory
  (`040000`), symlink (`120000`), or gitlink (`160000`) is `config_error`
  with `Base commit configuration is not a regular file: .jobcompat.yml`;
- an absent path yields the built-in defaults (no suppression entries);
- a Git command failure, malformed tree metadata (`Could not read Git tree <sha>.`),
  or a regular blob entry whose object/size is unavailable
  (`Git tree contains an unavailable blob.`) is `git_error`, never "defaults"
  and never `internal_error`;
- the blob is read through the same bounded blob reader as source files
  (policy blob limit 1 MiB, `resource_limit` on exceed);
- the configuration, the base snapshot, and the JSON `comparison.base.sha`
  share the one resolved SHA;
- there is no fallback to HEAD, the index, or the working tree.

`configuration.path` in JSON is `git:<full base sha>:.jobcompat.yml` when a
base policy was loaded, `null` when the built-in defaults were used, and the
expanded explicit path when `--config` was given. On failure before the
policy was loaded it is `null`, and `comparison.*.sha` reports the SHAs
resolved so far.

### 3.2 Explicit policy: `--config PATH`

`--config PATH` is the migration path for a local or uncommitted policy. A
relative path is resolved from the invocation directory as before. The file
is opened once with `RDONLY | O_NOFOLLOW | O_NONBLOCK`:

- the opened descriptor must be a regular file (`stat.file?`); a directory,
  FIFO, device, or the final path component being a symlink (internal,
  external, multi-hop, or dangling) is `config_error` with
  `Config file is not a readable file: <path>`;
- `ENOENT`, `ENOTDIR`, and `ELOOP` use the same message; other OS errors are
  `Invalid config: could not read the config file`;
- platforms without `File::NOFOLLOW` or `File::NONBLOCK` fail closed with
  `Safe config file opening is not supported on this platform.`;
- at most 1 MiB is read from the same descriptor; a file that grew past the
  limit after `stat` is `resource_limit`
  (`Configuration exceeds the size limit of 1048576 bytes.`);
- the descriptor is always closed, even when validation fails;
- parent directories are operator-managed and may be symlinked.

### 3.3 Gate mode: `--gate`

`--gate` makes the protected-CI contract explicit:

- the policy comes from the base commit only, exactly as in 3.1;
- `--gate` cannot be combined with `--config`
  (`--gate cannot be combined with --config`, `config_error`, exit 2, raised
  before any Git operation);
- completed text output carries exactly one provenance line after
  `Deployment model: rolling`:
  `Policy: git:<full base sha>:.jobcompat.yml` or
  `Policy: built-in defaults (.jobcompat.yml absent at <full base sha>)`;
- JSON output is unchanged apart from `configuration.path`;
- the legacy 64 MiB presence budget ends with `resource_limit` exit 2
  (`Presence verification exceeds the 67108864-byte budget for <label>.`)
  when names remain unresolved;
- it is not an "all unknown reasons are errors" mode; JC007 stays a warning.

### 3.4 Protected CI trust boundary

The workflow definition, the flags, the gem binary, and the runtime come only
from a trusted source: a workflow on a protected branch or made required by a
ruleset, a pinned jobcompat gem (version and checksum) from RubyGems or an
immutable runner image, and a pinned Ruby with dependencies installed from
the lock files of the trusted checkout. Never execute, install, or require
the pull request's Gemfile, Bundler configuration, gemspec, scripts, local
actions, hooks, tests, or submodules. The pull request contributes Git
objects only: its head commit is fetched into a job-owned clone of the
trusted base checkout without checkout, submodule initialization, or hooks.

Both revisions are passed as full pinned SHAs:

    jobcompat check --gate --base "$TRUSTED_BASE_SHA" --head "$PR_HEAD_SHA" --format json

The base is the trusted base-branch commit named by the workflow, never a
value read from the pull request; the head is the pull request's head commit,
not a mutable merge ref. Both revisions are read by SHA, so the state of the
working tree cannot change the compared trees. The job runs with read-only
repository permission, without secrets or write tokens, and with caches
disabled or restored only from the protected base branch.

Credential handling and required-check source binding are operator-side CI
deployment responsibilities (the `jobcompat` CLI inspects local Git objects
offline and does not automatically scrub credentials from arbitrary CI
environments):

- do not persist read credentials used to fetch Git objects beyond the
  acquisition step (for example, disable checkout/fetch credential
  persistence such as `persist-credentials: false`);
- after object acquisition completes, do not pass or inherit fetch credentials
  into the `jobcompat` analysis process;
- clear or isolate credentials stored in Git credential helpers, environment
  variables, or authenticated Git configuration / remote URLs (such as
  `http.extraHeader` or embedded tokens) according to the acquisition method
  used, separating the object-acquisition step or environment from the
  `jobcompat` analysis step where needed;
- do not make unnecessary permissions, tokens, or secrets available in the
  environment where `jobcompat` executes (isolate any dedicated status-posting
  credential to a separate reporting step);
- configure branch protection or repository rulesets to bind the required
  check explicitly to its expected trusted source (such as a ruleset-required
  workflow from the protected branch or a dedicated trusted App source),
  rather than relying on an unbound workflow or job name that a pull request
  could supply.

jobcompat's own CI (`rake test`, `gem build`) is not a compatibility gate.
Hosted protected CI deployment is out of scope for this release (NOT_RUN).

## 4. Resource budgets

All limits are fixed built-in constants (`Jobcompat::Limits`), inclusive on
both ends, and cannot be raised through configuration. Accounting happens
before the unit that would exceed it is consumed. Every exceed is a
`Jobcompat::Error` with category `resource_limit`, exit 2, a `failed`
envelope, and no partial results. Messages carry numbers only, never paths,
blob content, or exception text.

| Owner | Limit | Accounting point |
| --- | --- | --- |
| GitRepository / tree | 10,000 records, 8 MiB metadata per revision, 4 KiB path, 4 KiB + 256 B frame | counted when incrementally accepting NUL frames of `ls-tree -z`, before mode exclusion, sorting, or array storage; the base policy lookup is a separate query with at most 1 entry |
| GitRepository / object | source blob 1 MiB, policy blob 1 MiB, batch header 256 B, delimiter 1 B | tree size gates before the request; the response header must match OID and size before any payload byte is read |
| GitRepository / transport | short stdout 16 KiB; stderr 16 KiB retained and 1 MiB total per child; Git I/O 30 s per invocation | only real pipe wait time is charged; non-success exit or protocol corruption is `git_error` |
| SnapshotBuilder / source | selected source 32 MiB per revision; all source 128 MiB per base+head pair; `read_blobs` collection 32 MiB | selected set checked before reading; every requested source byte (normal and presence) is charged to the pair before the payload; the policy's 1 MiB is separate |
| RevisionSnapshot / presence | legacy 64 MiB per revision; 128 MiB pair; 1 MiB per blob shared; body search 1 GiB per pair | consumed in tracked-Ruby order while names remain unresolved; search bytes charged before each substring search |
| Analyzer / parser | AST depth 128; 250,000 walk visits per file; 5,000,000 common work units per pair; additional lex 8 MiB per file and 64 MiB per pair | charged before each walk visit, normalization, presence candidate comparison, glob decision, engine comparison, and each visit or comparison that orders include, scope, and `perform` fingerprints |
| Retained data | facts 32,000 per revision and 50,000 per pair; derived data 16 MiB per revision and 32 MiB per pair | charged before each record is created; derived volume is logical (8 B per array/hash slot plus new string bytes) |
| Diagnostics / config | 1,000 syntax diagnostics per pair plus 1 fixed notification; config 1 MiB; YAML 16,384 events; YAML depth 32; 128 globs of at most 1 KiB each; 1,024 ignore entries | details are limited at generation; YAML events are counted before object conversion |
| AliasResolver / Engine | alias identities 5,000 per revision and 10,000 per pair; 64 chain elements per identity; 100,000 chain elements per pair; 250,000 resolution work units per pair | charged before candidate aggregation, each chain append, each hop, each namespace candidate, each binding sort, filter, or compare, and each visit that measures or renders a nested fingerprint element for ordering |
| Engine / Formatter | 250,000 output structure entries per pair; 16 MiB completed report per invocation | charged before duplication or rendering; the whole report is rendered into a private buffer before anything reaches stdout |

A `SystemStackError` during analysis is `internal_error` with exit 2 and the
fixed text `Internal analysis error.` on both streams.

Fixed messages (N is the effective limit):

```
Blob exceeds the per-file limit of N bytes.
Selected source exceeds the per-revision limit of N bytes.
Analysis exceeds the pair source limit of N bytes.
Requested blobs exceed the collection limit of N bytes.
Git tree exceeds the record limit of N.
Git tree metadata exceeds the limit of N bytes.
Git tree entry path exceeds the limit of N bytes.
Git tree frame exceeds the limit of N bytes.
Git response exceeds the limit of N bytes.
Git stderr exceeds the total limit of N bytes.
Git I/O exceeds the time limit of N seconds.
Source nesting exceeds the depth limit of N.
Analysis exceeds the per-file visit limit of N.
Analysis exceeds the work limit of N units.
Lexing exceeds the per-file limit of N bytes.
Lexing exceeds the pair limit of N bytes.
Analysis exceeds the per-revision fact limit of N.
Analysis exceeds the pair fact limit of N.
Analysis exceeds the per-revision retained-data limit of N bytes.
Analysis exceeds the pair retained-data limit of N bytes.
Configuration exceeds the size limit of N bytes.
Configuration exceeds the YAML event limit of N.
Configuration exceeds the YAML nesting limit of N.
Configuration exceeds the scan glob limit of N.
Configuration exceeds the scan glob length limit of N bytes.
Configuration exceeds the ignore entry limit of N.
Alias graph exceeds the per-revision identity limit of N.
Alias graph exceeds the pair identity limit of N.
Alias chain depth exceeds the limit of N.
Alias chains exceed the per-snapshot limit of N elements.
Alias resolution exceeds the work limit of N units.
Report exceeds the output entry limit of N.
Report exceeds the output size limit of N bytes.
```

## 5. Git I/O behavior

- Git is a local subprocess with argv-only arguments (`--end-of-options` for
  refs), resolved SHAs, and `GIT_OPTIONAL_LOCKS=0`, `GIT_NO_LAZY_FETCH=1`,
  `GIT_NO_REPLACE_OBJECTS=1`; nothing is fetched from the network.
- Tree listings stream NUL-delimited frames; no whole-output capture.
- `cat-file --batch` reads at most 256 header bytes and the declared payload;
  a header whose OID or size differs from the tree entry, a negative size, or
  a non-blob type is `git_error` (`Invalid Git blob response.`); a short
  payload or a missing newline terminator is `git_error`
  (`Incomplete Git blob response.`); a non-zero child exit is `git_error`
  (`Git blob reader failed.`). A consistent header above the limit is
  `resource_limit`.
- On early stop, consumer exceptions, protocol corruption, or limit exceed,
  GitRepository closes the pipes, escalates TERM then KILL with 1 s grace,
  reaps the child, and always closes the stderr descriptor so the reader
  thread ends.
- Stderr is drained concurrently and never reaches diagnostics; at most the
  first 16 KiB are retained for debugging.

## 6. Alias limits

The existing resolver is kept (no suffix memoization); its results are
byte-identical to v0.3.1 for in-budget graphs (verified against a v0.3.1
oracle). Chain order, cycle closing, `alias_target_unresolved`,
`alias_binding_conflict`, `unsupported_alias_assignment`, and
`alias_cycle`, exact Client String and Class-object identity, location
ordering, and fingerprints are unchanged. The amendment to spec-v0.3
"finite chains have no arbitrary length cap" is: a chain longer than 64
elements is an analysis failure (`resource_limit`, exit 2), never a truncated
chain, never a different unknown reason.

## 7. Diagnostic confidentiality

- Unknown mapping keys: `<label> has unknown keys (N)` with
  `label` in `config`, `scan`, `ignore[i]`; key names, values, and non-string
  keys are never printed.
- YAML failures keep the `Invalid config: ` prefix with fixed suffixes:
  `malformed YAML at line L, column C`, `unsupported YAML tag or class`,
  `YAML aliases are not allowed`, `unsupported YAML construct`,
  `invalid text encoding`; explicit `--config PATH` missing, symlink, or
  non-regular paths keep the legacy operator-path template
  `Config file is not a readable file: <path>` (carrying only the
  operator-supplied path, never file contents or raw OS messages); other OS
  errors are `Invalid config: could not read the config file`.
- Duplicate ignore entries: `ignore[i] duplicates ignore[j]`.
- Validation messages (`version must be integer 1`, `ignore[i].worker is
  invalid`, `ignore[i].rule is invalid`, `ignore[i].reason must be
  non-blank`, `scan.<list>[i] is not a repository-relative glob`) are
  unchanged.
- Internal errors are `Internal analysis error.` on both streams; no
  separate stderr detail.
- The suppression audit (`rule_id`, `worker`, `reason`, `finding_count`)
  and text escaping are unchanged.

## 8. Failure and exit contract

| Situation | Category | Exit |
| --- | --- | --- |
| Any budget in section 4 exceeded | `resource_limit` | 2 |
| Git command failure, protocol corruption, child failure | `git_error` | 2 |
| Config unreadable, unsafe, or invalid | `config_error` | 2 |
| Selected file fails to parse | `parse_error` | 2 |
| `SystemStackError` during analysis | `internal_error` | 2 |
| Legacy 64 MiB presence budget reached, normal mode | JC007 warning | 0 or 1 |
| Legacy 64 MiB presence budget reached, `--gate` | `resource_limit` | 2 |

Only `parse_error` is aggregated across files and revisions; every other
error propagates immediately. A failed envelope has `status: "failed"`, empty
`findings`, `suppressions`, and `workers`, a `null` summary, and non-empty
`diagnostics`. JSON failures go to stdout with empty stderr; text failures
go to stderr. Nothing from a failed run is written as completed output.

## 9. JSON and text compatibility

JSON schema 3 is kept: no field is added or removed. Value-level changes are
the `configuration.path` locator (3.1), the additional
`diagnostics[].category` value `resource_limit`, the notification diagnostic
for capped syntax errors, and fixed config messages. Text output is
unchanged except for the single `Policy:` line in gate mode. `--explain`
output and its rejection with `--format json` are unchanged.

## 10. Migration

- Commit `.jobcompat.yml` to the base branch, or pass `--config PATH` for a
  local or uncommitted policy. A `.jobcompat.yml` that exists only in the
  working tree is no longer read.
- Replace symlinked config files with regular files; the final path component
  of `--config PATH` must not be a symlink.
- Repositories that exceed a limit fail with exit 2; raising a limit needs
  measurement and Owner re-approval.
- Protected CI should run `jobcompat check --gate --base <trusted base sha> --head <pr head sha>`
  with full pinned SHAs, non-persisted and non-inherited fetch credentials,
  an expected-source-bound required check, and the gem installed from a
  trusted source (§3.4).

## 11. Platform limitations

Verified on macOS arm64 with Ruby 3.4.8 and Prism 1.9.0. Linux and Ruby 3.3 /
4.0 are covered by the project CI matrix and, when run, by a supplementary
Docker check that does not replace the official CI. `O_NOFOLLOW` and
`O_NONBLOCK` are required for explicit config files: without either one the
file is not opened and the tool fails closed with `config_error`; parent
directories are trusted; Windows is unverified.

## 12. Test acceptance criteria

134 new tests: `test/unit/limits_test.rb` (15),
`test/unit/output_budget_test.rb` (18), `test/unit/alias_budget_test.rb` (15),
`test/unit/config_security_test.rb` (16), `test/integration/gate_test.rb`
(14), `test/integration/analysis_limits_test.rb` (34),
`test/integration/git_limits_test.rb` (22), with
`test/support/legacy_alias_resolver.rb` as the v0.3.1 oracle. Each budget is
checked just below, at, and above its limit with injected limits; Git
protocol violations use a `git` shim on `PATH`; cleanup is asserted per child
process and per GitProcess thread. Existing tests changed only for the
approved contract changes (D-6 policy source, duplicate-ignore message, fixed
internal-error text, chain cap).

## 13. Residual risks

- Gate safety depends on the CI contract in 3.4; a workflow that executes
  pull-request code or reads its Gemfile is outside jobcompat's control.
- Limits have no operator override; unusual but legitimate repositories may
  hit them.
- JC007 warning semantics remain: a warning never becomes an error.
- Platforms without `O_NOFOLLOW` or `O_NONBLOCK` cannot open an explicit config
  file safely; jobcompat fails closed with `config_error` instead of opening it.
- JSON diagnostics do not escape control characters in strings that do not
  come from configuration.
- A descendant of Git that outlives it cannot be waited on; its pipes are
  closed so no thread remains.
- Linux, Ruby 3.3, and Ruby 4.0 are not verified locally.
