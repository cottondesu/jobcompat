# Changelog

## 0.3.2 (Unreleased)

- Security: the default compatibility policy is now read only from the resolved base commit (`.jobcompat.yml` at its root; built-in defaults when absent), never from the working tree, index, or head revision; a new `--gate` flag makes the protected-CI contract explicit (policy from the base commit only, one `Policy:` provenance line in text output, legacy presence budget ends with exit 2) and cannot be combined with `--config`. (SEC-01)
- Security: analysis is bounded by fixed resource limits for Git tree, blob, and transport I/O, configuration, parser traversal, retained facts, presence verification, alias resolution, derived data, diagnostics, and report output; exceeding a limit is reported as `resource_limit` with exit 2 and no partial results. (SEC-02, SEC-03)
- Compatibility: stricter accounting for analysis work and derived data can make large comparisons reach the existing resource limits sooner, particularly when they contain repeated constant definitions, many unresolved producer calls, or workers with many declarations. Analysis stops with `resource_limit` (exit 2) and emits no partial completed report.
- Security: alias chains are limited to 64 elements and 100,000 chain elements per snapshot pair; longer chains fail with exit 2 instead of producing quadratic work and output.
- Security: `--config PATH` opens the file without following a final symlink (`O_NOFOLLOW`), requires a regular file, caps it at 1 MiB, and rejects directories and FIFOs; configuration diagnostics use fixed text and never echo key names, values, or file content. (SEC-04)
- Security: a `SystemStackError` during analysis is reported as `internal_error` with exit 2 and fixed text on both streams; syntax diagnostics are capped at 1,000 details plus one notification.
- Compatibility: `configuration.path` is `git:<base sha>:.jobcompat.yml` for a base-commit policy (null for built-in defaults); a worktree `.jobcompat.yml` is no longer read — use `--config PATH`; the new `resource_limit` diagnostic category is added under JSON schema 3; the duplicate-ignore message is now `ignore[i] duplicates ignore[j]` and unknown keys are reported by count only. If policy loading or validation fails after the base ref resolves, the failed JSON report includes the resolved base SHA. JSON schema 3, configuration schema 1, JC001–JC007, and text `--explain` remain supported.
- Documentation: see `docs/spec-v0.3.2.md` for the security contract, limits, and migration notes.
- Security: keep failure reports bounded and preserve exit status 2 when output limits are reached. Oversized reference labels may be replaced with an omission marker in fallback JSON reports, while resolved commit SHAs are preserved.
- Security: preserve typed errors and exit status 2 when non-UTF-8 locale data or undecodable reference labels appear in diagnostic output. Undecodable bytes are escaped for display without changing Git reference identity.

## 0.3.1 - 2026-11-07

- Add optional `--explain` text output showing the evidence, decision, and boundary behind each surviving JC001–JC007 finding, including alias provenance for serialized identities.
- Compatibility decisions, default text output, and JSON schema 3 content are unchanged; combining `--explain` with `--format json` fails with a config error before analysis.

## 0.3.0 - 2026-10-05

- Recognize static Sidekiq compatibility aliases, including finite chains and supported namespaces, to preserve old serialized identities across worker renames.
- Normalize Class-object producers through aliases to the terminal Class name while preserving exact Client String identities.
- Report relevant unresolved, cyclic, conflicting, or unsupported alias bindings conservatively as JC007.
- Emit JSON schema 3 with effective serialized-identity worker results, alias metadata, and resolved_alias presence; direct worker summary counts and config schema 1 remain unchanged.

## 0.2.1 - 2026-10-04

Canonical worker-name consistency:

- Accept canonical Unicode worker names, such as names with combining marks and qualified `Admin::ÁJob`, in targeted `.jobcompat.yml` suppressions. Matching stays exact and is not Unicode-normalized.
- Share one Prism-based canonical worker-name validator between Client String producer analysis and Config.
- Report malformed, non-constant, or invalid-byte `ignore[].worker` names as normal config errors (exit 2). Names that are not Ruby constants, such as `管理::輸出`, were previously accepted but could never match a finding.

## 0.2.0 - 2026-10-02

Broader native Sidekiq producer coverage:

- Recognize `perform_bulk`, Setter `perform_in` / `perform_at` / `perform_bulk`, and `Sidekiq::Client.push` / `push_bulk`.
- Normalize mixed bulk arities into distinct producer facts while retaining unknown rows.
- Emit JSON schema version 2 with producer uncertainty reasons for bulk and Client payloads.
- Resolve Client Hash splats and dynamic keys per key in source order, preserving known workers when only `"args"` is uncertain and preventing false JC005 when a later entry may replace `"class"`.
- Validate Client class Strings with Prism's Ruby constant syntax, preserving Unicode identities and reporting malformed or invalid-byte names as JC007.

## 0.1.0 - 2026-09-26

- Extract positional `perform` contracts from native `Sidekiq::Job` and `Sidekiq::Worker` classes, including reopened classes.
- Discover direct Sidekiq enqueue calls and compare Git base and head snapshots in all three rolling deployment directions.
- Report JC001–JC007 in text or JSON schema version 1, with targeted `.jobcompat.yml` suppression.
- Check tracked Ruby declarations through a separate `DefinedConstantIndex` before reporting class removal.
- Provide a Prism based static CLI and RubyGem for Ruby 3.3 or newer without booting Rails or connecting to Redis.
