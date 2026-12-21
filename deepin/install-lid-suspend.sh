#!/bin/bash
# 安装 MateBook E 合盖休眠守护（替代 deepin 因无 EDID 认不出内置屏而失效的合盖逻辑）
set -e
if [ "$(id -u)" -ne 0 ]; then echo "请用 sudo 运行"; exit 1; fi
D=$(cd "$(dirname "$0")" && pwd)

install -m 755 "$D/lid-suspend/matebook-lid-suspend" /usr/local/sbin/matebook-lid-suspend
install -m 644 "$D/lid-suspend/matebook-lid-suspend.service" /etc/systemd/system/matebook-lid-suspend.service
systemctl daemon-reload
systemctl enable --now matebook-lid-suspend

echo "== 已安装。当前状态："
systemctl --no-pager --lines=3 status matebook-lid-suspend | head -6
echo
echo "== 验证：合上盖子应在约 2 秒内进入睡眠，按电源键唤醒"
echo "   日志：journalctl -u matebook-lid-suspend -f"