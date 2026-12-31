#!/bin/sh
# Builds usb/secureboot/gbos-menu (static, x86-64). Needs: rustup target add x86_64-unknown-linux-musl
set -e
cd "$(dirname "$0")"
cargo build --release
mkdir -p ../usb/secureboot
cp target/x86_64-unknown-linux-musl/release/gbos-menu ../usb/secureboot/gbos-menu
ls -l ../usb/secureboot/gbos-menu
