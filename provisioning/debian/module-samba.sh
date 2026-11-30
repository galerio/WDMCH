#!/bin/sh
# Install minimal native Samba file server on Debian 13.
set -eu

apt-get install -y samba
systemctl enable --now smbd.service
