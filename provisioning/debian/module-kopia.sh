#!/bin/sh
# Install Kopia CLI from official apt repository on Debian 13 ARM64.
set -eu

install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://kopia.io/signing-key | gpg --batch --yes --dearmor -o /etc/apt/keyrings/kopia-keyring.gpg
chmod a+r /etc/apt/keyrings/kopia-keyring.gpg

cat > /etc/apt/sources.list.d/kopia.list <<'EOF'
deb [signed-by=/etc/apt/keyrings/kopia-keyring.gpg] https://packages.kopia.io/apt/ stable main
EOF

apt-get update -y
apt-get install -y kopia
