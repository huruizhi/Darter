#!/bin/zsh

set -euo pipefail

repo_root=${0:A:h:h:h}
test_root=$(mktemp -d /private/tmp/inkora-derived-apps-test.XXXXXX)
trap 'rm -rf -- "$test_root"' EXIT
mkdir "$test_root/bin"
ln -s "$repo_root/scripts" "$test_root/scripts"
export HOME="$test_root"
export PATH="$test_root/bin:$PATH"

fixture_make() {
  LC_ALL=C env -u MAKEFLAGS -u MFLAGS make --no-print-directory -C "$test_root" \
    -f "$repo_root/Makefile" PNPM="$test_root/bin/pnpm" ARTIFACTS_DIR="$test_root/artifacts" "$@"
}

printf '%s\n' '#!/bin/zsh' '[[ -f build/.metadata_never_index ]]' > "$test_root/bin/xcodegen"
chmod +x "$test_root/bin/xcodegen"
ln -s xcodegen "$test_root/bin/pnpm"
for target in prepare-artifacts generate editor-build; do
  if ! fixture_make "$target" || [[ ! -f "$test_root/build/.metadata_never_index" ]]; then
    print -u2 "$target must create build/.metadata_never_index before producing artifacts"
    exit 1
  fi
  if [[ ! -L "$test_root/build/DerivedData" || ! -d "$test_root/build/DerivedData.noindex" ||
        ! "$test_root/build/DerivedData" -ef "$test_root/build/DerivedData.noindex" ]]; then
    print -u2 "$target must route build/DerivedData to build/DerivedData.noindex"
    exit 1
  fi
  rm -rf -- "$test_root/build"
done

unregister="$repo_root/scripts/ci/unregister-derived-apps.sh"
derived_data="$test_root/build/DerivedData"
debug_app="$derived_data/Build/Products/Debug/Darter.app"
release_app="$derived_data/Build/Products/Release/Darter Preview.app"
export INKORA_LSREGISTER_BIN="$test_root/bin/lsregister"
export LSREGISTER_LOG="$test_root/lsregister.log"
printf '%s\n' '#!/bin/zsh' \
  '[[ $# == 2 && $1 == -u ]] || exit 98' \
  'printf "%s\t%s\n" "$1" "$2" >> "$LSREGISTER_LOG"' \
  'print -u2 "Fixture lsregister failure"' 'exit 17' > "$INKORA_LSREGISTER_BIN"
chmod +x "$INKORA_LSREGISTER_BIN"

mkdir -p "$debug_app" "$release_app"
"$unregister" "$derived_data" > "$test_root/cleanup.log" 2>&1 || {
  cat "$test_root/cleanup.log" >&2
  exit 1
}
[[ -f "$test_root/build/.metadata_never_index" && ! -s "$test_root/cleanup.log" ]]
printf '%s\t%s\n' -u "$debug_app" -u "$release_app" > "$test_root/expected.log"
LC_ALL=C sort "$LSREGISTER_LOG" | cmp "$test_root/expected.log" -

expect_refusal() {
  local target=$1
  if "$unregister" "$target" > "$test_root/refusal.log" 2>&1; then
    print -u2 "Expected cleanup to reject installed app path $target"
    exit 1
  fi
  grep -q 'Refusing to unregister' "$test_root/refusal.log"
  [[ ! -s $LSREGISTER_LOG ]]
}

: > "$LSREGISTER_LOG"
mkdir -p "$test_root/Applications/Darter.app"
expect_refusal "$test_root/Applications/Darter.app"
expect_refusal /Applications/Darter.app
expect_refusal /System/Volumes/Data/Applications/Darter.app
ln -s "$test_root/Applications" "$test_root/installed-apps-link"
expect_refusal "$test_root/installed-apps-link/Darter.app"

ln -s "$test_root/Applications/Darter.app" "$derived_data/Installed.app"
"$unregister" "$derived_data"
LC_ALL=C sort "$LSREGISTER_LOG" | cmp "$test_root/expected.log" -

: > "$LSREGISTER_LOG"
fixture_make prepare-artifacts
if [[ ! -L $derived_data || ! -d "$test_root/build/DerivedData.noindex/Build/Products/Debug/Darter.app" ]]; then
  print -u2 'Expected the old DerivedData directory to be migrated with its products'
  exit 1
fi
LC_ALL=C sort "$LSREGISTER_LOG" | cmp "$test_root/expected.log" -
: > "$LSREGISTER_LOG"
fixture_make prepare-artifacts
[[ ! -s $LSREGISTER_LOG && -d $debug_app ]]
rm -rf -- "$test_root/build"

mkdir -p "$derived_data" "$test_root/build/DerivedData.noindex"
touch "$derived_data/legacy-cache" "$test_root/build/DerivedData.noindex/current-cache"
fixture_make prepare-artifacts
legacy_cache=("$test_root/build/DerivedData.noindex"/.legacy.*/DerivedData/legacy-cache(N))
[[ -L $derived_data && -f "$derived_data/current-cache" && ${#legacy_cache} == 1 ]]
rm -rf -- "$test_root/build"

ln -s "$repo_root/tests" "$test_root/tests"
printf '%s\n' '#!/bin/zsh' \
  '[[ $1 == -version || $1 == -checkFirstLaunchStatus ]] && exit 0' \
  'while (( $# )); do' \
  '  if [[ $1 == -derivedDataPath ]]; then' \
  '    mkdir -p "$2/Build/Products/Debug/Darter.app" || exit 98' \
  '    exit 23' \
  '  fi' \
  '  shift' \
  'done' \
  'exit 98' > "$test_root/bin/xcodebuild"
chmod +x "$test_root/bin/xcodebuild"

: > "$LSREGISTER_LOG"
if fixture_make test-bridge > "$test_root/bridge.log" 2>&1; then
  print -u2 'Expected test-bridge to report the Xcode failure'
  exit 1
fi
grep -q 'Error 23$' "$test_root/bridge.log" || { cat "$test_root/bridge.log" >&2; exit 1; }
[[ $(<"$test_root/artifacts/failures/bridge-native.status") == 23 ]]
failed_app="$test_root/build/DerivedData.noindex/Build/Products/Debug/Darter.app"
[[ -d $failed_app ]]
printf '%s\t%s\n' -u "$failed_app" | cmp "$LSREGISTER_LOG" -

: > "$LSREGISTER_LOG"
external_app="$test_root/Applications/Darter.app"
editor_resources="$external_app/Contents/Resources/editor"
mkdir -p "$editor_resources"
printf '%s\n' "script-src darter-editor://app; connect-src 'none'" \
  '<script defer src="./fixture.js"></script>' > "$editor_resources/index.html"
touch "$editor_resources/fixture.js"
printf '%s\n' '#!/bin/zsh' 'print com.apple.security.network.client' > "$test_root/bin/codesign"
chmod +x "$test_root/bin/codesign"
fixture_make release-bundle-check RELEASE_APP_BUNDLE="$external_app"
[[ ! -s $LSREGISTER_LOG ]]
