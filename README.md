# MateBook E（DRC-WXX）Ubuntu 24.04 OLED 显示问题修复记录

日期：2026-12-21　　主机名：matebook-oled　　局域网 IP：<笔记本IP>

---

## 一、结论先说

这块 12.6" 2560×1600 OLED 在 i915 下花屏/半屏/死锁，**根因是 BIOS VBT 把面板描述成了"命令模式（command mode）"，而这块屏实际必须走"视频模式（burst）"**。

修复方式：**改 VBT 里 1 个 bit**（把 `is_cmd_mode` 从 1 改成 0），做成固件文件用 `i915.vbt_firmware=` 加载，配合一次整机断电。不需要编译内核，不需要改驱动。

验证结果：`/sys/class/drm/card1-DSI-1/modes` = `2560x1600`、status = `connected`，整屏完整、不闪、VA-API 硬件解码可用（`vainfo` → `va_openDriver() returns 0`，iHD 24.1.0）。

---

## 二、机器与系统

| 项目 | 值 |
|---|---|
| 型号 | HUAWEI DRC-WXX（铭牌 DRC-W56），MateBook E 2022 |
| CPU / 内存 | i5-1130G7（4C8T，Iris Xe）/ 16GB LPDDR4x |
| 屏幕 | 12.6" OLED，2560×1600，DSI 面板（Port A） |
| 硬盘 | 512GB NVMe（Windows 已整盘抹除） |
| BIOS | 1.35（2023-10-26） |
| 系统 | Ubuntu 24.04.5 LTS，单系统，用户 `<用户名>` |
| 工作内核 | **6.8.0-155-generic**（已 apt-mark hold） |

---

## 三、故障表现与排除过程

**表现**：不加 `nomodeset` 时——装系统阶段卡 splash；加 `i915.enable_psr=0` 只亮左半屏；再加 `i915.enable_fbc=0` 能进系统但画面错位花屏；6.14 / 6.17 / 7.0 内核冷启动直接整机死锁（i915 在 probe 阶段锁死）。

**排掉的假设**（都验过，别再走）：

- 不是带宽不足：2560×1600×60×24bit ≈ 5.9 Gbps，双 4-lane DSI ≈ 12 Gbps，够。
- 不是第二条链路没点亮：寄存器实测 `TRANS_CONF_DSI0 = TRANS_CONF_DSI1 = 0xc0000024`，`TRANS_HTOTAL_DSI0/1 = 0x054f04ff`（各 1280 active / 1360 total，正好半宽），两条链路逐字节对称。
- 不是 PHY 层问题：combo PHY A（0x162000）/ B（0x6C000）除 0x0C 的 bit30（power-down enable）外完全一致。
- 不是 DSC：这块屏走 DSI 而非 eDP，`i915_dsc_fec_support` 节点根本不存在，debugfs 也没暴露可关的开关。
- 不是 VBT 读不到：TGL 的 VBT 在 ACPI OpRegion 里，PCI Option ROM 读取会报 I/O error；必须起一次 i915 后从 `/sys/kernel/debug/dri/0000:00:02.0/i915_vbt` 取（10752 字节）。

**真正的矛盾点**：VBT 里 `is_cmd_mode = 1`（命令模式），但同一段又写 `video_transfer_mode = 3`（BURST）。i915 采信了前者，于是按命令模式初始化——面板要的是视频模式，所以只出半屏或干脆没信号。

对应源码：`icl_dsi.c` 里 `panel.vbt.dsi.config->is_cmd_mode` 决定走 `MIPI_SEQ_DISPLAY_ON` 还是视频模式时序，而这条路径上 `MIPI_SEQ_DISPLAY_ON` 实际从未执行。

---

## 四、修复动作（可复现）

**1. 从运行中的 i915 导出 VBT**

```bash
sudo cat /sys/kernel/debug/dri/0000:00:02.0/i915_vbt > /tmp/vbt.txt
```

**2. 打补丁：清掉 `is_cmd_mode` 这一个 bit**

对 10342 字节的 VBT 镜像：

- `0x18` = vbt_size（10342）
- `0x1a` = 校验和（要求全文件字节和 ≡ 0 mod 256，改完重算）
- `0x1c` = bdb_offset（48）
- `0x30` = "BIOS_DATA_BLOCK "
- **`mipi_config[0]`：general params u32 @4253，bit5 = `is_cmd_mode`；portdesc u16 @4257**

改法：`payload[4253] &= ~0x20`，然后重算 `payload[0x1a]`。

（识别方法：在 `<struct mipi_config>` 里 `portdesc` 低 8 位应为 `0x0D`（dual_link=1 + lane_cnt=3），且前 4 字节 general params 满足 cmd_mode=1 / transfer=3 / color_fmt=4 —— 全文件唯一命中偏移 4257。）

**3. 装机固件并打进 initramfs**

```bash
sudo cp vbt_video.bin /lib/firmware/
# /etc/initramfs-tools/hooks/vbttest 中把 vbt_video.bin 用 copy_file 拷进 initrd
sudo update-initramfs -u -k 6.8.0-155-generic
lsinitramfs /boot/initrd.img-6.8.0-155-generic | grep vbt   # 必须能看到
```

i915 在 initramfs 阶段就加载，固件进不了 initrd 等于没装。

**4. 加引导项并设为默认**

`/etc/grub.d/40_matebook` 里的生产项：

```
ro quiet splash i915.enable_psr=0 i915.enable_fbc=0 i915.enable_dc=0 \
i915.fastboot=0 i915.nuclear_pageflip=1 i915.vbt_firmware=vbt_video.bin
```

**关键一步**：改完必须**长按电源彻底断电一次**。第一次改完直接重启是黑屏的——面板需要一次真正的电源环才会重新接受新时序。断电后开机即正常。

---

## 五、当前生效状态

**引导菜单（5 项）**

| 位置 | 名称 | 用途 |
|---|---|---|
| 0 | Ubuntu | 标准项，7.0 内核 + `nomodeset`，不开图形驱动 |
| 1–2 | Memory test | 内存检测 |
| 3 | **Ubuntu 6.8 i915 MateBook** | **默认项，生产用** |
| 4 | Ubuntu 6.8 nomodeset 安全模式 | 兜底 |

`/etc/default/grub`：`GRUB_DEFAULT="Ubuntu 6.8 i915 MateBook"`、`GRUB_TIMEOUT=5`、`GRUB_TIMEOUT_STYLE=menu`；`GRUB_CMDLINE_LINUX_DEFAULT` **故意保留 `nomodeset`** 作保险（即使默认项匹配失败回落到 0 号项也能开机，不会死锁）。

**已装的其他东西**

- 输入法：fcitx5 + 拼音 + GTK3/GTK4/Qt5/Qt6 前端全套，`~/.xinputrc` = `run_im fcitx5`，已开机自启
- 合盖不休眠：`/etc/systemd/logind.conf.d/99-matebook-lid.conf`（三个 HandleLidSwitch=ignore）
- 时区：`Asia/Shanghai (CST, +0800)`
- SSH 常驻：`enabled` + `active`，从家中主力 PC 用密钥免密登录 `user@<笔记本IP>`
- 免密 sudo：`/etc/sudoers.d/90-nopasswd`（`<用户名> ALL=(ALL) NOPASSWD:ALL`）
- 内核锁定：`linux-image / linux-modules / linux-modules-extra-6.8.0-155-generic` 已 `apt-mark hold`

---

## 六、出问题怎么恢复

**情况一：开机黑屏但机器活着**
长按电源 10 秒断电，再开机。多半是面板没走完电源环，不是配置坏了。

**情况二：默认项进不去**
开机按方向键停在 GRUB 菜单，选 `Ubuntu 6.8 nomodeset 安全模式`——能进桌面（分辨率低、无硬件加速），然后 SSH 进去修。

**情况三：想完全回到原状**
```bash
sudo rm /etc/grub.d/40_matebook /lib/firmware/vbt_video.bin
sudo rm /etc/initramfs-tools/hooks/vbttest
sudo update-initramfs -u -k 6.8.0-155-generic && sudo update-grub
```
然后回到 `nomodeset` 模式（0 号标准项）即可开机。回滚备份在 `/root/grub.default.bak.*`、`/etc/grub.d/42_k68.bak`。

**重要**：`/boot/vmlinuz-6.8.0-155-generic` 一旦被删，默认项就失效。所以已 hold 这三个包。若哪天手动升级内核，记得重新确认 6.8 还在。

---

## 七、还可以继续优化的（未做）

1. **省电**：当前关掉了 PSR / FBC / DC 三个省电特性，续航会比理想状态差。可以逐个放开测试（先 `i915.enable_psr=1`），每个都要断电冷启动验证，有再次花屏的风险。
2. **PIXEL_ALT 交织模式**：`/lib/firmware/vbt_alt.bin`（dual_link=2）已做好但未测试，仅在需要对比双链路方案时有意义。
3. **诊断残留清理**：`/var/log/diag/`、`/etc/xtrial.*`、`/etc/systemd/system/xtrial-cycle.service`、`~/diag1..4.txt`、`/etc/modprobe.d/blacklist-xe.conf` 等，无功能影响，可删。
4. **蓝牙/音频/SOF 声卡**（Conexant CX11970）未做专项验证。

---

## 八、踩坑清单（下次别再犯）

- **远程 `systemctl reboot` 会被安全策略强制终止**（理由：远程强制重启导致服务中断）。所有重启必须人在机器前按电源。
- `<用户名>` 用户无密码，`su - <用户名>` 一律认证失败；`im-config -n fcitx5` 因此报错，但 `~/.xinputrc` 内容正确，实际已生效。
- `/etc/grub.d/` 下**带执行位的 `.bak` 文件也会被执行**，会生成重复引导项。备份文件必须 `chmod -x`。
- TGL 平台别指望从 PCI Option ROM 读 VBT（`输入/输出错误`）；`/tmp/vbt.txt` 重启即清空，要重新从 debugfs 取。
- PowerShell 里传 ssh 参数必须用数组 `@('-i',$f,...)` + `& ssh @a`，字符串拼接会被当成身份文件名然后卡住。
- `C:\Users\<用户名>\.ssh\` 的 ACL 曾被错误的 `icacls` 写坏（用户名变量为空导致写成 `<本机名>\:(F)`），密钥统一放 `%TEMP%\<密钥目录>\` 下，并先用 `[System.Security.Principal.WindowsIdentity]::GetCurrent().Name` 取真实身份。
- 内嵌 `sudo` 的脚本里**绝不能** `systemctl restart systemd-logind`，会直接杀掉图形会话黑屏。
