<!--
Thank you for the pull request. An automated staged review reads this
description, and maintainers decide from it, so clear facts here save rounds.
Remove HTML comments once filled in.
-->

## Summary

<!-- The concrete problem or need, and what this PR changes. Link the issue if there is one. -->

## Verification

<!--
What you ran and what you observed (`CI=1 make check`, `make harness`,
simulator or device runs). For runtime, daemon, packaging, or UI changes, note
the device/simulator, iOS version, package flavour (roothide/rootless `.deb`,
`.tipa`, or `.ipa`), what you tested, and what happened. Attach screenshots (or
recordings for motion; before/after for existing UI) when changing visible UI.
State plainly what you could not test.
-->

## AI assistance

<!-- Harness and model, e.g. "Claude Code, Claude Opus"; "unknown" if your session does not tell you; "None" if no AI was used. -->

## Self Agent Review Report

<!--
Required for every pull request (enforced by the PR hygiene check).
Complete a staged self-review following .github/prompts/auto-code-review.md
before opening or updating the PR.
-->

### Stage 1: Requirement

<!-- Why this change is needed (fix vs addition), whether existing code already covers it, and why the scope is minimal. -->

### Stage 2: Implementation approach

<!-- Why this mechanism addresses the root cause, key invariants checked (composition/module isolation, daemon/helper link budget, deletion protection, packaging/localization/iOS floor rules), and what device/simulator/UI evidence is attached or still pending. -->

### Stage 3: Code & Verification

<!-- Result of reviewing the full merge-base diff: edge cases, concurrency/memory/cleanup checks, tests run, and known limitations or remaining risks. -->
