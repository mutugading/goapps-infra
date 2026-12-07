#!/bin/bash
# GitHub Actions Self-Hosted Runner Installation Script
# Run this on staging and production VPS
# Usage: ./install-runner.sh <staging|production> [instance-number]
set -e

# GitHub refuses registration from old runners, so default to the latest release.
RUNNER_VERSION="${RUNNER_VERSION:-$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | grep -m1 '"tag_name"' | sed -E 's/.*"v([^"]+)".*/\1/')}"
[ -n "$RUNNER_VERSION" ] || { echo "❌ Could not resolve latest runner version; set RUNNER_VERSION=x.y.z" >&2; exit 1; }
ORG_URL="https://github.com/mutugading"

# Determine environment from first argument or hostname
if [ -n "$1" ]; then
    ENV="$1"
elif [[ $(hostname) == *"staging"* ]]; then
    ENV="staging"
elif [[ $(hostname) == *"prod"* ]]; then
    ENV="production"
else
    read -p "Environment (staging/production): " ENV
fi

# Optional 2nd arg = instance number for extra runners on the same VPS
# (e.g. `./install-runner.sh staging 2` -> ~/actions-runner-2, staging-runner-2).
SUFFIX="${2:+-$2}"
RUNNER_DIR="$HOME/actions-runner${SUFFIX}"
RUNNER_NAME="${ENV}-runner${SUFFIX}"
if [ -f "$RUNNER_DIR/.runner" ]; then
    echo "❌ $RUNNER_DIR is already a configured runner; pass a new instance number." >&2
    exit 1
fi
LABELS="self-hosted,linux,${ENV},goapps-runner,kubectl"

echo "╔════════════════════════════════════════════════════════════╗"
echo "║  GitHub Actions Self-Hosted Runner Installer               ║"
echo "╠════════════════════════════════════════════════════════════╣"
echo "║  Environment: ${ENV}                                       ║"
echo "║  Runner Name: ${RUNNER_NAME}                               ║"
echo "║  Labels: ${LABELS}                                         ║"
echo "╚════════════════════════════════════════════════════════════╝"
echo ""

# Create runner directory
mkdir -p "$RUNNER_DIR" && cd "$RUNNER_DIR"

# Download runner
echo "📥 Downloading runner v${RUNNER_VERSION}..."
curl -sL "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" | tar xz

# Prompt for token
echo ""
echo "📋 Get registration token from:"
echo "   ${ORG_URL} → Settings → Actions → Runners → New self-hosted runner"
echo ""
read -p "Registration token: " TOKEN

# Configure runner
echo "⚙️ Configuring runner..."
./config.sh --url "$ORG_URL" \
    --token "$TOKEN" \
    --name "$RUNNER_NAME" \
    --labels "$LABELS" \
    --work "_work" \
    --replace

# Install and start service
echo "🔧 Installing as service..."
sudo ./svc.sh install
sudo ./svc.sh start

# Verify
echo ""
echo "✅ Runner installed successfully!"
echo ""
echo "📊 Service status:"
sudo ./svc.sh status

echo ""
echo "📝 Next steps:"
echo "   1. Verify runner appears at: ${ORG_URL} → Settings → Actions → Runners"
echo "   2. Runner should show as 'Idle'"
echo ""
