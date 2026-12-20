#!/bin/bash
# 安装 MateBook E (DRC-WXX) OLED 修复的自动维护机制（deepin 25.x）
#
# 用法：sudo bash install-autoheal.sh
# 作用：
#   1) 以当前系统里已生效的固件/配置为母本，快照到 /var/lib/matebook-oled-fix
#   2) 安装自愈脚本 /usr/local/sbin/matebook-oled-fix-apply
#   3) 挂 apt/dpkg 钩子 + 开机自检服务，并立即跑一次

set -e

[ "$(id -u)" -eq 0 ] || { echo "请用 sudo 运行"; exit 1; }
SRC="$(cd "$(dirname "$0")" && pwd)"
LIB=/var/lib/matebook-oled-fix
SVC=/usr/local/sbin/matebook-oled-fix-apply

if [ ! -w /lib/firmware ]; then
    echo "错误：/lib/firmware 不可写（磐石只读）。"
    echo "      先执行 sudo deepin-immutable-writable enable 并重启。"
    exit 1
fi

mkdir -p "$LIB"

echo "== 1/4 收集母本 -> $LIB"
for f in vbt_60h.bin vbt_video.bin vbt_r262.bin; do
    if   [ -f "/lib/firmware/$f" ]; then install -m 0644 "/lib/firmware/$f" "$LIB/$f"
    elif [ -f "$SRC/$f" ];          then install -m 0644 "$SRC/$f" "$LIB/$f"
    else echo "错误：找不到 $f（系统里和脚本目录里都没有）"; exit 1; fi
done

if   [ -f /etc/modprobe.d/zz-i915-matebook.conf ];        then cp -a /etc/modprobe.d/zz-i915-matebook.conf "$LIB/zz-i915-matebook.conf"
elif [ -f "$SRC/zz-i915-matebook.conf" ];                 then cp -a "$SRC/zz-i915-matebook.conf" "$LIB/"
else echo "错误：找不到 zz-i915-matebook.conf"; exit 1; fi

if   [ -f /etc/initramfs-tools/hooks/i915-vbt ];          then cp -a /etc/initramfs-tools/hooks/i915-vbt "$LIB/i915-vbt"
elif [ -f "$SRC/i915-vbt" ];                              then cp -a "$SRC/i915-vbt" "$LIB/i915-vbt"
else echo "错误：找不到 initramfs hook（i915-vbt）"; exit 1; fi
chmod 0755 "$LIB/i915-vbt"

echo "== 2/4 安装自愈脚本与钩子"
install -m 0755 "$SRC/matebook-oled-fix-apply"      "$SVC"
install -m 0644 "$SRC/99matebook-oled-fix.conf"     /etc/apt/apt.conf.d/99matebook-oled-fix
install -m 0644 "$SRC/matebook-oled-fix.service"    /etc/systemd/system/matebook-oled-fix.service

echo "== 3/4 启用开机自检服务"
systemctl daemon-reload
systemctl enable matebook-oled-fix.service

echo "== 4/4 立即执行一次自检"
"$SVC"

echo
echo "== 完成。"
echo "   日志：tail -f /var/log/matebook-oled-fix.log"
echo "   手动触发：sudo matebook-oled-fix-apply"
