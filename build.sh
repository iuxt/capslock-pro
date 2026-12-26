#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
install_dir="$HOME/OneDrive/bin"

make BUILD_DIR=.build
mkdir -p "$install_dir"
install -S -m 755 .build/capslock-pro "$install_dir/"
echo "已安装到 $install_dir/capslock-pro"
