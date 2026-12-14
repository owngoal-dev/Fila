# Fila

iOS 15+ file manager for custom firmware (roothide/rootless) with a privileged `filad` LaunchDaemon and an in-process fallback. Core filesystem, protocol, client, format, media, terminal, remote, and backend-module sources live in `Packages/FilaKit` and test on macOS without a device or simulator.

## Verification Commands

- `make check` — validates Xcode project structure, packaging inputs, localization catalogues, accessibility, UI-library rules, process-launch rules, and architectural invariants (use `CI=1 make check` to avoid pruning stale strings in place).
- `make harness` (or `swift test --package-path Packages/FilaKit`) — builds and runs the macOS SwiftPM test suite and music-import check.
