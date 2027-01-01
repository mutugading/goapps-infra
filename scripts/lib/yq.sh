#!/usr/bin/env bash
# ensure_yq: make mikefarah yq v4 available as `yq` (sourced by scripts that read
# services/registry.yaml). Uses the one on PATH if it is mikefarah v4; otherwise
# downloads a pinned, checksum-verified binary (self-hosted runners may lack it).
# Linux only for the download; on macOS install it with `brew install yq`.
YQ_VERSION=v4.45.1
ensure_yq() {
  if command -v yq >/dev/null 2>&1 && yq --version 2>/dev/null | grep -q 'mikefarah.* v4\.'; then
    return 0
  fi
  local arch sha dir
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) arch=amd64 sha=654d2943ca1d3be2024089eb4f270f4070f491a0610481d128509b2834870049 ;;
    Linux-aarch64 | Linux-arm64) arch=arm64 sha=ceea73d4c86f2e5c91926ee0639157121f5360da42beeb8357783d79c2cc6a1d ;;
    *) echo "yq v4 (mikefarah) not found; install it (macOS: brew install yq)" >&2; return 1 ;;
  esac
  dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/yq-$YQ_VERSION"
  if [ ! -x "$dir/yq" ]; then
    mkdir -p "$dir"
    curl -fsSL -o "$dir/yq.tmp" "https://github.com/mikefarah/yq/releases/download/$YQ_VERSION/yq_linux_$arch" || return 1
    echo "$sha  $dir/yq.tmp" | sha256sum -c --quiet - || { rm -f "$dir/yq.tmp"; echo "yq checksum mismatch" >&2; return 1; }
    chmod +x "$dir/yq.tmp" && mv "$dir/yq.tmp" "$dir/yq"
  fi
  PATH="$dir:$PATH"; export PATH
}
