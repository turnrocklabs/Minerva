#!/usr/bin/env bash
# To repin, run a new producer and pack its artifacts unchanged into native-deps.
# Update CEF_PRODUCER_RUN in build.yml, source_sha in verify-cef-inputs.sh and
# the checksum table below.
set -euo pipefail

platform=$1
dest_dir=$2
producer="${CEF_PRODUCER_RUN:?CEF producer run is required}"

case "$producer:$platform" in
  52842123708:linux)
    checksum=8c7fe00daeb530166f212812d66926ea09fc13f28cd0a3f98e661c628f61981c
    ;;
  52842123708:windows)
    checksum=7d1f2087b08a088c029a3dd4eb17e2277c184e32cef69fe40af9dd8ed318e214
    ;;
  *)
    echo "::error::Add the CEF checksum pin for producer $producer and platform $platform in $0." >&2
    exit 1
    ;;
esac

archive=$(mktemp)
trap 'rm -f "$archive"' EXIT
url="https://github.com/$GITHUB_REPOSITORY/releases/download/native-deps/godot-cef-$platform-x86_64-$producer.tar.gz"
curl -fL --retry 3 -o "$archive" "$url"
printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check -
mkdir -p "$dest_dir"
tar -xzf "$archive" -C "$dest_dir"
