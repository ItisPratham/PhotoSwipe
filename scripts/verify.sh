#!/bin/bash
set -euo pipefail

usage() {
    echo "Usage: $0 --destination 'platform=iOS Simulator,id=<UDID>' | --release" >&2
    exit 2
}
configuration=Debug
destination=
case "${1:-}" in
    --destination) [ "$#" -eq 2 ] || usage; destination=$2
        case "$destination" in platform=iOS\ Simulator,*) ;; *) usage ;; esac ;;
    --release) [ "$#" -eq 1 ] || usage; configuration=Release ;;
    *) usage ;;
esac
cd "$(dirname "$0")/.."
run=$(mktemp -d "${TMPDIR:-/tmp}/photoswipe-verify.XXXXXX")
report="$run/report.txt"
echo "Verification artifacts: $run" | tee "$report"

# ponytail: compare endpoints, not every write; exclusive worktrees prevent edit-and-revert races.
snapshot() {
    git rev-parse HEAD
    git ls-files --stage -z
    git ls-files --cached --others --exclude-standard -z | while IFS= read -r -d '' path; do
        printf '%s\0' "$path"
        if [ -L "$path" ]; then
            printf 'symlink\0'; readlink "$path"
        elif [ -f "$path" ]; then
            if [ -x "$path" ]; then printf 'executable\0'; fi
            git hash-object --no-filters -- "$path"
        elif [ ! -e "$path" ]; then
            printf 'missing\0'
        else
            echo "Unsupported snapshot entry: $path" >&2; return 1
        fi
    done
}
finish() {
    result=$?
    trap - EXIT
    if [ -f "$run/before.snapshot" ]; then
        if ! snapshot > "$run/after.snapshot" || ! cmp -s "$run/before.snapshot" "$run/after.snapshot"; then
            echo 'INVALID: HEAD, index, or working files changed during verification.' | tee -a "$report"
            result=1
        fi
    fi
    if [ "$result" -eq 0 ]; then
        echo 'PASS: requested checks passed for the recorded snapshot.' | tee -a "$report"
    else
        echo "FAIL: verification exited with status $result." | tee -a "$report"
    fi
    echo "Report: $report"
    exit "$result"
}
trap finish EXIT
command_log() {
    printf 'Command:' | tee -a "$report"
    printf ' %q' "$@" | tee -a "$report"
    printf '\n' | tee -a "$report"
    "$@" 2>&1 | tee -a "$report"
}
{
    date -u '+Started: %Y-%m-%dT%H:%M:%SZ'
    printf 'HEAD: '; git rev-parse HEAD
    git status --short --branch --untracked-files=all
    echo 'Scope: tracked and nonignored untracked contents, file modes, index, and HEAD.'
    echo 'Ignored inputs (including models and Local.xcconfig) are not fingerprinted.'
    echo 'Physical-device behaviour, signing, and performance checks are not run.'
    if [ "$configuration" = Debug ]; then
        echo 'Skipped: PhotoSwipeTests/SearchPerformanceTests and PhotoSwipeTests/FacePerformanceTests (device only).'
    else
        echo 'Release build only; simulator and device tests are not run. Required models must be installed.'
    fi
} >> "$report"
snapshot > "$run/before.snapshot"
shasum -a 256 "$run/before.snapshot" | tee -a "$report"
command_log git diff --check
command_log git diff --cached --check
[ -z "$(git ls-files --unmerged)" ] || { echo 'Unresolved merge entries.' >&2; exit 1; }
gitdir=$(git rev-parse --git-path MERGE_HEAD)
[ ! -e "$gitdir" ] || { echo 'Finish the active merge before verification.' >&2; exit 1; }
plutil -convert xml1 -o "$run/project.xml" PhotoSwipe.xcodeproj/project.pbxproj
if grep -q '<key>DEVELOPMENT_TEAM</key>' "$run/project.xml"; then
    echo 'DEVELOPMENT_TEAM belongs in ignored Local.xcconfig, not project.pbxproj.' >&2
    exit 1
fi
command_log xcodebuild -version
common=(-project PhotoSwipe.xcodeproj -scheme PhotoSwipe -configuration "$configuration"
    -derivedDataPath "$run/DerivedData" -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO)
if [ "$configuration" = Release ]; then
    command_log xcodebuild "${common[@]}" -destination 'generic/platform=iOS' \
        -resultBundlePath "$run/build.xcresult" build
else
    command_log xcodebuild "${common[@]}" -destination 'generic/platform=iOS Simulator' \
        -resultBundlePath "$run/build.xcresult" build
    command_log xcodebuild "${common[@]}" -destination "$destination" \
        -resultBundlePath "$run/tests.xcresult" \
        -skip-testing:PhotoSwipeTests/SearchPerformanceTests \
        -skip-testing:PhotoSwipeTests/FacePerformanceTests test
fi
