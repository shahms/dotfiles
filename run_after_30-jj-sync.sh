#!/bin/sh
# Builds jj-sync, which the `jj sync` alias runs. cargo skips the build when
# the installed commit is already current. The SSH URL and git CLI work for a
# private repository too, through the same keys as this one's remote.
set -eu
command -v cargo >/dev/null || exit 0
url=ssh://git@github.com/shahms/jj-sync.git
if ! cargo --config net.git-fetch-with-cli=true install --quiet --locked --git "$url" jj-sync; then
  # `chezmoi update` itself runs `jj sync`, so keep any working binary.
  command -v jj-sync >/dev/null || exit 1
  echo "jj-sync: update failed; keeping the installed binary" >&2
fi
