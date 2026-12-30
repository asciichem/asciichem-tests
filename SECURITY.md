# Security Policy

## Supported versions

The latest release of the conformance corpus receives security fixes.
Older releases are not maintained — upgrade to the latest version.

| Version | Supported |
|---|---|
| 0.x (latest) | yes |
| older than latest | no |

## Reporting a vulnerability

Please report security vulnerabilities privately through GitHub's
private vulnerability reporting:

<https://github.com/asciichem/asciichem-tests/security/advisories/new>

Do not open a public issue, pull request, or discussion for a suspected
vulnerability.

Please include:

- a description of the vulnerability and its impact
- steps to reproduce, or a proof of concept
- the affected version(s) and environment
- any suggested remediation

We will acknowledge the report in the GitHub advisory thread, investigate
it, and coordinate a fix and disclosure with you. Please allow time for a
fix to be released before public disclosure.

## Scope

In scope:

- the conformance corpus: the fixtures, their YAML Schemas, the suite
  manifest and the validator scripts
- the differential fuzz harness and the scripts that record fixtures
- the GitHub Actions workflows in this repository

Out of scope:

- parser behaviour in the implementations that run the corpus
  (asciichem-ruby, asciichem-ts, asciichem-py, asciichem-rs) — report
  those to their own projects
- vulnerabilities in the transitive dependencies of the tooling —
  report those to the upstream package maintainers (our scheduled
  dependency scan surfaces them here as well)
- resource-exhaustion reports that rely on unbounded input beyond
  normal corpus validation use
