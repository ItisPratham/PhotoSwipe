#!/bin/bash
set -euo pipefail
scratch=$(mktemp -d "${TMPDIR:-/tmp}/photoswipe-verify-test.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/repo/scripts" "$scratch/repo/PhotoSwipe.xcodeproj" "$scratch/bin" "$scratch/artifacts"
cp "$(dirname "$0")/verify.sh" "$scratch/repo/scripts/verify.sh"
cd "$scratch/repo"
printf '{ objects = {}; /* DEVELOPMENT_TEAM = ignored_comment; */ }\n' > PhotoSwipe.xcodeproj/project.pbxproj
printf 'original\n' > source.txt
git init -q
git add scripts/verify.sh PhotoSwipe.xcodeproj/project.pbxproj source.txt
git -c user.name=Test -c user.email=test@example.invalid commit -qm fixture
cat > "$scratch/bin/xcodebuild" <<'MOCK'
#!/bin/bash
if [ "$1" = -version ]; then echo 'Xcode mock'; exit 0; fi
printf '%s\n' "$*" >> "$MOCK_CALLS"
case "${MOCK_MODE:-}: $* " in
    build_fail:*' build '*) exit 65 ;;
    test_fail:*' test '*) exit 66 ;;
    release_fail:*' -configuration Release '*) echo 'Required model is missing'; exit 67 ;;
    change:*' test '*) printf 'changed\n' >> source.txt ;;
    untracked:*' test '*) printf 'new\n' > added.txt ;;
esac
MOCK
chmod +x "$scratch/bin/xcodebuild"
export PATH="$scratch/bin:$PATH" TMPDIR="$scratch/artifacts" MOCK_CALLS="$scratch/calls"
run_check() {
    expected=$1; export MOCK_MODE=$2; shift 2
    : > "$MOCK_CALLS"
    set +e
    ./scripts/verify.sh "$@" > "$scratch/output" 2>&1
    actual=$?
    set -e
    if [ "$actual" -ne "$expected" ]; then cat "$scratch/output"; exit 1; fi
    artifacts=$(sed -n 's/^Verification artifacts: //p' "$scratch/output")
}
destination='platform=iOS Simulator,id=fixture'
run_check 2 ''
run_check 0 '' --destination "$destination"
first=$artifacts
[ "$(wc -l < "$MOCK_CALLS" | tr -d ' ')" = 2 ]
grep -q -- '-skip-testing:PhotoSwipeTests/SearchPerformanceTests -skip-testing:PhotoSwipeTests/FacePerformanceTests test' "$MOCK_CALLS"
grep -q -- '-onlyUsePackageVersionsFromResolvedFile' "$MOCK_CALLS"
grep -q -- "-derivedDataPath $first/DerivedData" "$MOCK_CALLS"
grep -q -- "-resultBundlePath $first/tests.xcresult" "$MOCK_CALLS"
run_check 0 '' --destination "$destination"
[ "$first" != "$artifacts" ]
run_check 65 build_fail --destination "$destination"
[ "$(wc -l < "$MOCK_CALLS" | tr -d ' ')" = 1 ]
run_check 66 test_fail --destination "$destination"
run_check 1 change --destination "$destination"
grep -q '^INVALID:' "$artifacts/report.txt"
git checkout -- source.txt
run_check 1 untracked --destination "$destination"
grep -q '^INVALID:' "$artifacts/report.txt"
rm added.txt
run_check 67 release_fail --release
grep -q -- '-destination generic/platform=iOS ' "$MOCK_CALLS"
! grep -q -- ' test$' "$MOCK_CALLS"
printf '{ DEVELOPMENT_TEAM = forbidden; }\n' > PhotoSwipe.xcodeproj/project.pbxproj
run_check 1 '' --destination "$destination"
[ ! -s "$MOCK_CALLS" ]
git checkout -- PhotoSwipe.xcodeproj/project.pbxproj
printf 'trailing whitespace \n' >> source.txt
git add source.txt
run_check 2 '' --destination "$destination"
[ ! -s "$MOCK_CALLS" ]
echo 'PASS: verification script regression checks.'
