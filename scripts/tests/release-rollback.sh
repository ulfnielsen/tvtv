#!/usr/bin/env bash
# Exercise release orchestration in throwaway Git repos without Apple or GitHub calls.
set -euo pipefail

SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/bin"

# Each external tool validates just the arguments needed by the simulated
# boundary. Everything before publication (including git and version.sh) is real.
cat > "$WORK/bin/tool" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "${0##*/}" in
  gh) [ "$*" = 'auth status' ] ;;
  xcodebuild)
    [ "$1" = test ]
    echo app >> "$CALLS"
    [ "$CASE" != app ] ;;
  swift)
    [ "$1" = test ]
    echo core >> "$CALLS"
    [ "$CASE" != core ] ;;
  cargo)
    [ "$1" = test ]
    echo rust >> "$CALLS"
    [ "$CASE" != rust ] ;;
  xcodegen)
    echo stamp >> "$CALLS"
    echo regenerated >> TVTV.xcodeproj/project.pbxproj
    [ "$CASE" != xcodegen ] ;;
  xcrun)
    case "$1 $2" in
      'notarytool history'|'stapler staple'|'stapler validate') ;;
      'notarytool submit') echo 'status: Accepted' ;;
      'otool -l')
        printf '      cmd LC_BUILD_VERSION\n    minos 14.0\n'
        if [ "$CASE" = deployment ]; then printf '      cmd LC_BUILD_VERSION\n    minos 27.2\n'; fi ;;
      *) exit 2 ;;
    esac ;;
  codesign)
    if [ "$1" = -dvvv ]; then
      printf 'Authority=Developer ID Application: Test\nCodeDirectory flags=0x10000(runtime)\nTimestamp=now\n'
    fi ;;
  spctl) [ "$1" = -a ] ;;
  ditto)
    [ "$CASE" != ditto ]
    for dest; do :; done
    case "$dest" in *.zip) touch "$dest" ;; *.app) mkdir -p "$dest" ;; *) exit 2 ;; esac ;;
  hdiutil)
    [ "$1" = create ]
    for dest; do :; done
    touch "$dest" ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$WORK/bin/tool"
for name in gh xcodebuild swift cargo xcodegen xcrun codesign spctl ditto hdiutil; do
    ln -s tool "$WORK/bin/$name"
done

failures=0
check() {
    if ! "$@"; then
        echo "FAIL ($case_name): $*" >&2
        failures=$((failures + 1))
    fi
}

for case_name in xcodegen ditto deployment dry-run app core rust; do
    repo="$WORK/$case_name"
    mkdir -p "$repo/scripts" "$repo/TVTV.xcodeproj"
    cp "$SOURCE/scripts/"{release,version,signing}.sh "$repo/scripts/"
    cp "$SOURCE/project.yml" "$repo/project.yml"
    printf 'original generated project\n' > "$repo/TVTV.xcodeproj/project.pbxproj"
    cat > "$repo/scripts/build.sh" <<'BUILD'
#!/usr/bin/env bash
set -euo pipefail
[ "$*" = --release ]
mkdir -p dist/TVTV.app/Contents/PlugIns/TVTVQuickLook.appex
BUILD
    chmod +x "$repo/scripts/build.sh"
    printf 'dist/\n' > "$repo/.gitignore"
    git -C "$repo" init -q
    git -C "$repo" add .
    git -C "$repo" -c core.hooksPath=/dev/null -c user.name=Test -c user.email=test@example.invalid \
        commit --no-gpg-sign -qm fixture
    git -C "$repo" remote add origin "$repo"
    head_before="$(git -C "$repo" rev-parse HEAD)"

    calls="$WORK/$case_name.calls"
    output="$WORK/$case_name.log"
    touch "$calls"
    status=0
    (cd "$repo"; env -u TVTV_NOTARY_KEY CASE="$case_name" CALLS="$calls" \
        TVTV_IDENTITY=mock-only PATH="$WORK/bin:$PATH" scripts/release.sh minor --dry-run) > "$output" 2>&1 || status=$?

    if [ "$case_name" = dry-run ]; then
        check test "$status" -eq 0
        check grep -q 'DRY RUN complete' "$output"
        for suite in app core rust; do check grep -qx "$suite" "$calls"; done
    else
        check test "$status" -ne 0
        case "$case_name" in
            xcodegen|ditto) check grep -qx stamp "$calls" ;;
            deployment)
                check grep -qx stamp "$calls"
                check grep -q 'Rust archive.*newer' "$output" ;;
            app|core|rust)
                check grep -qx "$case_name" "$calls"
                check test "$(grep -c '^stamp$' "$calls")" -eq 0 ;;
        esac
    fi
    check git -C "$repo" diff --quiet HEAD -- project.yml TVTV.xcodeproj/project.pbxproj
    check test "$(git -C "$repo" rev-parse HEAD)" = "$head_before"
    check test -z "$(git -C "$repo" tag --list)"
done

if [ "$failures" -ne 0 ]; then
    echo "$failures release regression assertions failed" >&2
    exit 1
fi
echo 'Release rollback and test-gating regressions passed.'
