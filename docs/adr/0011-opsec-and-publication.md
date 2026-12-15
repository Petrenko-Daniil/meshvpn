# ADR-0011: Repository OPSEC: Secrets and Addresses Excluded from Git

**Status:** accepted · 2026-12-11

## Context

The repository is intended for public release. Any operational secret or private server address committed to git history is permanently compromised.

## Decision

1. Store all operational secrets, server addresses, hostnames, and private network paths solely in `.private/` (git-ignored and blocked from staging by pre-commit hook) or an external password manager.
2. Rotate any secret that has ever appeared in drafts or external tools prior to production use.
3. Enforce `.gitignore` rules, pre-commit secret scanning (`gitleaks` + literal denylist in `.private/denylist.txt`), and identical scanning in CI.
4. Establish maintainer publication identity (name, account, commit email) before public release, accounting for legal risks to censorship-circumvention authors.
5. Restrict all repository examples and tests to documentation IP ranges (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`, `2001:db8::/32`) and dummy keys.

## Consequences

Prevents accidental credential or infrastructure leaks in public git history.
