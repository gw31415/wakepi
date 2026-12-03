#!/bin/bash
# USB HID キーボードのガジェットを configfs で作る (wakepi)
set -e
modprobe libcomposite
modprobe dwc2
# 起動の早い段階で動くので、UDC (dwc2) が現れるまで待つ
for _ in $(seq 1 100); do [ -n "$(ls /sys/class/udc 2>/dev/null)" ] && break; sleep 0.1; done
# USB の ID と名前は /etc/wakepi/wakepi.conf で変えられる。Mac 側の defaults (usbVendorID など) と揃える
[ -r /etc/wakepi/wakepi.conf ] && . /etc/wakepi/wakepi.conf
: "${USB_VENDOR_ID:=0x1d6b}" "${USB_PRODUCT_ID:=0x0104}" "${USB_PRODUCT_NAME:=wakepi keyboard}"
G=/sys/kernel/config/usb_gadget/wakepi
[ -d $G ] && exit 0
mkdir -p $G && cd $G
echo "$USB_VENDOR_ID" > idVendor
echo "$USB_PRODUCT_ID" > idProduct
echo 0x0100 > bcdDevice
echo 0x0200 > bcdUSB
mkdir -p strings/0x409
echo wakepi > strings/0x409/serialnumber
echo wakepi > strings/0x409/manufacturer
echo "$USB_PRODUCT_NAME" > strings/0x409/product
mkdir -p configs/c.1/strings/0x409
echo "keyboard" > configs/c.1/strings/0x409/configuration
echo 0xa0 > configs/c.1/bmAttributes   # bus powered + remote wakeup
echo 100 > configs/c.1/MaxPower
mkdir -p functions/hid.usb0
echo 1 > functions/hid.usb0/protocol   # keyboard
echo 1 > functions/hid.usb0/subclass   # boot interface
echo 8 > functions/hid.usb0/report_length
# パッチ済み usb_f_hid (wakemod) があれば、書き込み時にスリープ中のホストを起こす
[ -e functions/hid.usb0/wakeup_on_write ] && echo 1 > functions/hid.usb0/wakeup_on_write
printf '\x05\x01\x09\x06\xa1\x01\x05\x07\x19\xe0\x29\xe7\x15\x00\x25\x01\x75\x01\x95\x08\x81\x02\x95\x01\x75\x08\x81\x03\x95\x05\x75\x01\x05\x08\x19\x01\x29\x05\x91\x02\x95\x01\x75\x03\x91\x03\x95\x06\x75\x08\x15\x00\x25\x65\x05\x07\x19\x00\x29\x65\x81\x00\xc0' > functions/hid.usb0/report_desc
ln -s functions/hid.usb0 configs/c.1/
# 状態を Mac に伝える口 (ベンダー定義の HID、8 バイトの入力レポート。wakepi-status が /dev/hidg1 に書く)。
# [0] 形式の版=1 [1] 状態 0=準備中 1=疎通OK 2=失敗 [2] 送るたびに増える番号。ここへの書き込みでは Mac を起こさない
mkdir -p functions/hid.usb1
echo 0 > functions/hid.usb1/protocol
echo 0 > functions/hid.usb1/subclass
echo 8 > functions/hid.usb1/report_length
echo 1 > functions/hid.usb1/no_out_endpoint
[ -e functions/hid.usb1/wakeup_on_write ] && echo 0 > functions/hid.usb1/wakeup_on_write
printf '\x06\x00\xff\x09\x01\xa1\x01\x15\x00\x26\xff\x00\x75\x08\x95\x08\x09\x01\x81\x02\xc0' > functions/hid.usb1/report_desc
ln -s functions/hid.usb1 configs/c.1/
ls /sys/class/udc | head -1 > UDC
