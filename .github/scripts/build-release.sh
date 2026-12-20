#!/bin/sh
# Produce a standalone installer from the checked-out revision.
set -eu
out=${1:?usage: build-release.sh OUTPUT_DIRECTORY}
revision=$(git rev-parse --verify HEAD)
mkdir -p "$out"
sed "s/^SETUP_REF=main$/SETUP_REF=$revision/" install.sh > "$out/install.sh"
grep -Fxq "SETUP_REF=$revision" "$out/install.sh"
sh -n "$out/install.sh"
(cd "$out" && sha256sum install.sh > install.sh.sha256)
