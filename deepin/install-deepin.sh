#!/bin/bash
# MateBook E (DRC-WXX) OLED 修复 —— deepin 25.x 一键落地脚本
#
# 用法：sudo bash install-deepin.sh [配置包目录]
#   配置包目录里需要有：vbt_60h.bin、vbt_video.bin、vbt_r262.bin、zz-i915-matebook.conf
#   不给参数则默认用脚本自身所在目录
#
# 前置条件：先执行 sudo deepin-immutable-writable enable 并重启，
#           否则 /lib/firmware 是只读的（磐石），第一步就会失败。

set -e

KIT_DIR="${1:-$(cd "$(dirname "$0")" && pwd)}"
KERNEL="$(uname -r)"
FW=/lib/firmware
MODDIR="/lib/modules/${KERNEL}/kernel/drivers/gpu/drm/i915"
BK=/root/matebook-deepin-backup

echo "== 内核: ${KERNEL}"
echo "== 配置包目录: ${KIT_DIR}"

for f in vbt_60h.bin vbt_video.bin vbt_r262.bin zz-i915-matebook.conf; do
    [ -f "${KIT_DIR}/${f}" ] || { echo "错误：缺少 ${f}"; exit 1; }
done

if [ ! -w "${FW}" ]; then
    echo "错误：${FW} 不可写。先执行 sudo deepin-immutable-writable enable 并重启。"
    exit 1
fi

mkdir -p "${BK}"

echo "== 1/5 复制 VBT 固件到 ${FW}"
install -m 644 "${KIT_DIR}"/vbt_60h.bin "${KIT_DIR}"/vbt_video.bin "${KIT_DIR}"/vbt_r262.bin "${FW}"/
ls -l "${FW}"/vbt_*.bin

echo "== 2/5 写 modprobe 参数（指向 vbt_60h.bin）"
install -m 644 "${KIT_DIR}/zz-i915-matebook.conf" /etc/modprobe.d/zz-i915-matebook.conf
cat /etc/modprobe.d/zz-i915-matebook.conf

echo "== 3/5 写 initramfs hook（关键：把 VBT 打进 initrd）"
# i915 在 initramfs 阶段就 probe，此时真实根文件系统还没挂载，
# 只能读到 initrd 里打包的固件。不打包就会出现：
#   i915: firmware: failed to load vbt_60h.bin (-2)
cat > /etc/initramfs-tools/hooks/i915-vbt <<'HOOK'
#!/bin/sh
PREREQ=""
prereqs()
{
    echo "$PREREQ"
}
case $1 in
prereqs)
    prereqs
    exit 0
    ;;
esac
. /usr/share/initramfs-tools/hook-functions
for f in vbt_60h.bin vbt_video.bin vbt_r262.bin; do
    if [ -f "/lib/firmware/$f" ]; then
        copy_file firmware "/lib/firmware/$f"
    fi
done
HOOK
chmod 755 /etc/initramfs-tools/hooks/i915-vbt

echo "== 4/5 备份原厂 i915 模块并重建 initramfs"
if [ -f "${MODDIR}/i915.ko" ] && [ ! -f "${MODDIR}/i915.ko.orig" ]; then
    cp -a "${MODDIR}/i915.ko" "${MODDIR}/i915.ko.orig"
    echo "已备份 ${MODDIR}/i915.ko.orig"
fi
update-initramfs -u -k all

echo "== 5/5 自检"
lsinitramfs "/boot/initrd.img-${KERNEL}" | grep -i 'vbt' || {
    echo "警告：initrd 里没找到 vbt 固件，hook 可能没生效"; exit 1; }

cp -a "${FW}"/vbt_*.bin /etc/modprobe.d/zz-i915-matebook.conf \
      /etc/initramfs-tools/hooks/i915-vbt /etc/default/grub "${BK}/" 2>/dev/null || true
tar czf "${BK}/kit-applied-$(date +%Y%m%d-%H%M).tar.gz" -C / \
    "$(basename ${BK})" 2>/dev/null || true

cat <<'TIP'

== 完成。重启后验证：
   sudo cat /sys/module/i915/parameters/vbt_firmware
       期望：vbt_60h.bin
   sudo dmesg | grep -iE "failed to load vbt|Requesting VBT"
       期望：无输出（加载成功时不打印）
   sudo cat /sys/kernel/debug/dri/0/i915_display_info | head -6
       期望：adjusted_mode="2560x1600": 60 381990 2560 2762 2802 3722 1600 1615 1630 1710

== 另外确认 /etc/default/grub 里没有 nomodeset，
   否则 i915 不接管显示，再好的 VBT 也用不上。
TIP
