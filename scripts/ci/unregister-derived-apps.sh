#!/bin/zsh

set -u

if (( $# != 1 )) || [[ -z $1 ]]; then
  print -u2 "Usage: unregister-derived-apps.sh <derived-data-directory>"
  exit 64
fi

system_applications=/Applications
user_applications="${HOME:?}/Applications"

is_installed_path() {
  local directory=$1
  while [[ $directory != / ]]; do
    # File identity also recognizes the APFS Data volume's Applications path.
    if [[ ${directory:l} == ${system_applications:l} || ${directory:l} == ${user_applications:l} ||
          $directory -ef $system_applications || $directory -ef $user_applications ]]; then
      return 0
    fi
    directory=${directory:h}
  done
  return 1
}

target=${1:a}
resolved_target=$(/bin/realpath -q -- "$1") || {
  [[ ! -d $1 ]] || exit 0
  resolved_target=${1:A}
}
if is_installed_path "$target" || is_installed_path "$resolved_target"; then
  print -u2 "Refusing to unregister apps from an installed application path: $1"
  exit 64
fi

build_dir=${target:h}
{ mkdir -p -- "$build_dir" && touch -- "$build_dir/.metadata_never_index"; } 2>/dev/null || true

lsregister=${INKORA_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}
[[ -d $1 && -d $resolved_target && -x $lsregister ]] || exit 0

while IFS= read -r -d '' app; do
  is_installed_path "$app" && continue
  "$lsregister" -u "$app" >/dev/null 2>&1 || true
done < <(find -P "$resolved_target" -mindepth 1 -type d -name '*.app' -print0 2>/dev/null)
