#!/usr/bin/env bash
# Fail make check when a user-facing string is not something Xcode's extractor
# can see for itself.
#
# The catalogue carries no `extractionState`. That field is how a key stops
# being Xcode's problem: `manual` means "keep this even though I cannot find
# it", and a catalogue full of `manual` keys accumulates orphans invisibly —
# twenty-five of them, once. Without the field, a key that loses its last call
# site is marked `stale` on the next build and someone notices.
#
# Keeping it out costs one rule at the call site, enforced below: user-facing
# alert labels passed to plain `String` APIs (UIAlertController, UIAlertAction,
# UIAlertController.input) must be wrapped in `String(localized:)` so Xcode's
# extractor records them.

set -Eeuo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
fail=0

error() {
    echo "error: $*" >&2
    fail=1
}

# 1. No extraction markers in a catalogue whose keys come from source.
#
# `InfoPlist.xcstrings` is exempt: its keys are Info.plist entries, Xcode marks
# them `extracted_with_value`, and no call site exists to fix.
while IFS= read -r catalogue; do
    [ -n "$catalogue" ] || continue
    if grep -q '"extractionState"' "$catalogue"; then
        manual="$(grep -c '"extractionState" : "manual"' "$catalogue" || true)"
        stale="$(grep -c '"extractionState" : "stale"' "$catalogue" || true)"
        error "${catalogue#"$root"/} carries extraction markers ($manual manual, $stale stale).
    Every key must be one Xcode extracts by itself. A stale key is either dead —
    delete it — or its call site hides the literal from the extractor; see rule 2.
    Do not add \"extractionState\" back to silence this."
    fi
done < <(find "$root/Fila" "$root/Frameworks" "$root/Packages" "$root/FilaArchive" "$root/FilaSaveAction" \
    -name 'Localizable.xcstrings' -not -path '*/.build/*' 2>/dev/null || true)

# 2. No bare literal at an alert or menu label parameter.
#
# A bare literal written straight at a plain-`String` parameter (UIAlertController,
# UIAlertAction, UIAlertController.input, UIAction, UIMenu) is not localized and
# never reaches the catalogue, so the app ships English everywhere.
labels='title|message|placeholder|cancelTitle|confirmTitle'
alert_roots=(
    "$root/Fila"
    "$root/Frameworks"
    "$root/FilaSaveAction"
    "$root/Packages/FilaKit/Sources/FilaBackendUI"
    "$root/Packages/FilaKit/Sources/FilaApplications"
    "$root/Packages/FilaKit/Sources/FilaMusicLibrary"
    "$root/Packages/FilaKit/Sources/FilaSMB"
    "$root/Packages/FilaKit/Sources/FilaWebDAV"
    "$root/Packages/FilaKit/Sources/FilaTerminal"
)
alert_uses='UIAlertController\(|UIAlertAction\(|UIAlertController\.input\('
while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    error "$hit
    A bare literal here is invisible to Xcode's string extractor.
    Write String(localized: \"...\") for user-facing strings."
done < <(
    grep -rlE --include='*.swift' "$alert_uses" "${alert_roots[@]}" 2>/dev/null |
        xargs grep -nE "(^|[( ])($labels): \"[^\"]" 2>/dev/null |
        sed "s|^$root/||" || true
)

if [ "$fail" -ne 0 ]; then
    exit 65
fi
echo "localization: no extraction markers, no unextractable literals"
