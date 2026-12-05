#!/bin/zsh

set -euo pipefail

build_dir=$1
derived_data="$build_dir/DerivedData"
isolated_data="$build_dir/DerivedData.noindex"

# Serialize layout changes when separate Make invocations share a worktree.
zmodload zsh/system
lock_file="$build_dir/.prepare-derived-data.lock"
: >> "$lock_file"
zsystem flock "$lock_file"

if [[ -L $isolated_data || ( -e $isolated_data && ! -d $isolated_data ) ]]; then
  print -u2 "Expected a directory at $isolated_data"
  exit 1
fi

if [[ -L $derived_data ]]; then
  if [[ $derived_data -ef $isolated_data ]]; then
    exit 0
  fi
  print -u2 "Unexpected symlink at $derived_data"
  exit 1
fi

if [[ -d $derived_data ]]; then
  "${0:A:h}/unregister-derived-apps.sh" "$derived_data" || true
  migration_target=$isolated_data
  if [[ -d $isolated_data ]]; then
    # Preserve both caches if the physical destination already exists.
    backup_dir=$(mktemp -d "$isolated_data/.legacy.XXXXXX")
    migration_target="$backup_dir/DerivedData"
  fi
  mv -- "$derived_data" "$migration_target"
elif [[ -e $derived_data ]]; then
  print -u2 "Expected a directory at $derived_data"
  exit 1
else
  mkdir -p -- "$isolated_data"
fi

ln -sh -- DerivedData.noindex "$derived_data"
