#!/bin/bash
# PiKVM の remote wakeup パッチを当てた dwc2 / usb_f_hid を、今動いているカーネル向けに作って入れる。
# 使い方: ./build.sh <raspberrypi/linux のコミット (40 桁の SHA)>
#   uname -r と同じ版のもの。例: 6.18.65 なら rpi-6.18.y の "Linux 6.18.65" のコミット
#   gh api "repos/raspberrypi/linux/commits?sha=rpi-6.18.y&path=Makefile" で探せる
# 要るもの: linux-headers-$(uname -r)、build-essential、git。Pi Zero W で約 6 分。
set -euo pipefail
commit=${1:?usage: build.sh <raspberrypi/linux commit>}
here=$(cd "$(dirname "$0")" && pwd)
kver=$(uname -r)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

git -C "$work" init -q src
cd "$work/src"
git remote add origin https://github.com/raspberrypi/linux
git sparse-checkout set --no-cone /drivers/usb/dwc2/ /drivers/usb/gadget/function/f_hid.c /drivers/usb/gadget/function/u_hid.h
git fetch -q --depth 1 --filter=blob:none origin "$commit"
git checkout -q FETCH_HEAD
git apply "$here/hid-remote-wakeup-6.18.patch"

mkdir -p "$work/dwc2" "$work/f_hid"
cp drivers/usb/dwc2/* "$work/dwc2/"
cp drivers/usb/gadget/function/f_hid.c drivers/usb/gadget/function/u_hid.h "$work/f_hid/"
printf 'obj-m += usb_f_hid.o\nusb_f_hid-y := f_hid.o\n' > "$work/f_hid/Kbuild"
make -C "/lib/modules/$kver/build" M="$work/dwc2" modules
make -C "/lib/modules/$kver/build" M="$work/f_hid" modules

sudo install -D -m644 "$work/dwc2/dwc2.ko" "/lib/modules/$kver/updates/wakemod/dwc2.ko"
sudo install -D -m644 "$work/f_hid/usb_f_hid.ko" "/lib/modules/$kver/updates/wakemod/usb_f_hid.ko"
sudo depmod -a "$kver"
# initramfs に素の dwc2 が入っていると先に読まれるので作り直す
sudo update-initramfs -u -k "$kver"
echo "installed. reboot, then check: sudo grep -c dwc2_hsotg_wakeup /proc/kallsyms  (1 なら OK)"
