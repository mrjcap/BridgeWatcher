# Summary

- Describe what changed and why.

## Changelog

- [ ] Added Greek bullet(s) under `## [Unreleased]` in `CHANGELOG.md` for user-facing changes
  (or N/A for internal/CI/test-only PRs).

## Verification

- [ ] Local tests and `./gate.ps1` passed.

## Standing policy

- [ ] Preserves public exports, parameters, and `[OutputType]` contracts (`BW-01`),
  and keeps changes scoped without bundled BOM/style sweeps or speculative helpers
  (`BW-02`, `BW-04`).
- [ ] Rule exception (if any): N/A (or
  `Exception: <BW-XX> | Scope: <files/symbols> | Approved-by: <maintainer> | Plan: <summary>`).
