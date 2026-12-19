#!/usr/bin/env bash
# Install pinned kubeconform into $HOME/.local/bin, verifying the release CHECKSUMS file.
set -euo pipefail
V="${KUBECONFORM_VERSION:-v0.8.0}"
base="https://github.com/yannh/kubeconform/releases/download/${V}"
tmp=$(mktemp -d)
curl -fsSL -o "$tmp/kc.tgz" "$base/kubeconform-linux-amd64.tar.gz"
curl -fsSL -o "$tmp/CHECKSUMS" "$base/CHECKSUMS"
want=$(grep ' kubeconform-linux-amd64.tar.gz$' "$tmp/CHECKSUMS" | cut -d' ' -f1)
echo "$want  $tmp/kc.tgz" | sha256sum -c -
mkdir -p "$HOME/.local/bin"
tar -xzf "$tmp/kc.tgz" -C "$HOME/.local/bin" kubeconform
[ -n "${GITHUB_PATH:-}" ] && echo "$HOME/.local/bin" >> "$GITHUB_PATH"
"$HOME/.local/bin/kubeconform" -v
