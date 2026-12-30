#!/usr/bin/env bash
# To repin, run a new producer and pack its artifacts unchanged into native-deps.
# Update CEF_PRODUCER_RUN in build.yml, source_sha in verify-cef-inputs.sh and
# the checksum table below.
set -euo pipefail

platform=$1
dest_dir=$2
producer="${CEF_PRODUCER_RUN:?CEF producer run is required}"

case "$producer:$platform" in
  52730297180:linux)
    checksum=30dbfa6301a268584fb0569b1c031de31cd7690aec308c24bf2af1da8160164b
    ;;
  52730297180:windows)
    checksum=56959b8d25b41fb6b7f2eeec26ff7e70bec98368bd8391c265856abf5ff92879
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
