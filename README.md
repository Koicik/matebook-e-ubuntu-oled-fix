# MateBook E（DRC-WXX）OLED 显示问题修复记录

日期：2026-12-21　　主机名：matebook-oled　　局域网 IP：<笔记本IP>

> 本文主体（一～十一章）是 **Ubuntu 24.04** 上的完整排查过程。2026-12-21 整盘换成 **deepin 25.3.0** 后，同一套方案在新系统上重新落地，新增的坑与结论见 **第十二章**。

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

---

## 九、第二阶段：右半屏"果冻/滞后"的追查（v1→v4 全部实测）

屏幕点亮之后暴露出的第二个问题：**快速左右滑动时，右半边在正中接缝处比左半边晚约一帧**，画面像被拉出一条约 1 像素宽的横向错位缝；手指停下来后右半边会"顿一下"再追平。

### 9.1 关键推翻：`video_transfer_mode` 只是个"骗时钟"的开关

早先以为 v1（保留 BURST 枚举）和 v2（清掉该枚举）的差别是"传输模式语义"。**实测和源码都否掉了这个假设。**

`drivers/gpu/drm/i915/display/icl_dsi.c` 的 `gen11_dsi_configure_transcoder()` 里，OP_MODE 的 switch **只有两个 case**：

```c
switch (intel_dsi->video_mode) {
case VIDEO_MODE_NON_BURST_SYNC_PULSE: ...
case VIDEO_MODE_NON_BURST_SYNC_EVENTS: ...
default:
    MISSING_CASE(intel_dsi->video_mode);   /* BURST(3) 与 0 都掉到这里 */
    fallthrough;                            /* → 实际按 SYNC_EVENTS 跑 */
}
```

也就是说 **i915 在 ICL+ 上根本不支持 BURST 传输语义**，写 3 只是触发 `Missing case` 告警，然后落到 `SYNC_EVENTS`。

BURST 枚举真正的作用在 `intel_dsi_vbt.c:813-841`：它让 `pclk` 乘以 burst ratio，而 `burst_mode_ratio = 目标频率 / 当前实际 bitrate × 100`。**所以这个字段的真实功能是"把 DSI 链路时钟抬高"，不是"换传输模式"。**

### 9.2 实测三档链路速率

用 `journalctl -k -b -N | grep pixel_rate` 读内核 verify 报出的实际值（`afe_clk = pixel_rate × bpp ÷ lane_count`）：

| 变体 | `target_burst_mode_freq` | 实际 pixel_rate | 链路速率/通道 | 现象 |
|---|---|---|---|---|
| v1（默认） | 996 000 | 332 418 | **1.99 Gbps** | 正常滑动无感，只有极快左右滑动才有缝 |
| v2（非突发回退） | 不用该字段 | 145 797 | **0.87 Gbps** | 缝明显 |
| 2.10G（新增） | 1 050 000 | 350 000（预期） | **2.10 Gbps** | 待测 |
| 2.48G | 1 240 000 | 414 064 | **2.48 Gbps** | 满屏彩色雪花 = 链路误码 |
| 4G 高突发 | 2 000 000 | 667 752 | **4.00 Gbps** | 全黑，零错误码（纯物理超限） |

日志原文：

```
mismatch in pixel_rate (expected 291594, found 332418)   # v1
mismatch in pixel_rate (expected 291594, found 414064)   # 2.48G
mismatch in pixel_rate (expected 291594, found 667752)   # 4G
```

**结论：可用上限约 2.0 Gbps**（Tiger Lake DSI 规格 2.5 Gbps/通道，但 combo PHY 的 TX 均衡参数在 i915 里是写死的，抬高到 2.4 以上就开始误码）。链路越快，一行像素越早送完，右半边的滞后越短——这是唯一有效的变量。

### 9.3 三条实验路线全部撞墙

**① 命令模式（`is_cmd_mode=1`）→ 花屏 + 卡死**

i915 走 `CMD_MODE_TE_GATE | TE_SOURCE_GPIO`，靠 TE 信号让面板按行取数。源码注释自己写着 `FIXME` 和"假设 TE 接在 UTIL_PIN 上"，从代码里推不出 TE 的真实引脚映射。实测结果：**画面错位花屏，随后卡住**。

**② 接缝重叠（`pixel_overlap=4`）→ 内核崩**

`gen11_dsi_set_transcoder_timings()` 里 `hactive += intel_dsi->pixel_overlap`，同时 `configure_dual_link_mode()` 把 `dl_buffer_depth = hactive/2 + pixel_overlap`。改成 4 之后内核直接报时序非法：

```
mismatch in hw.pipe_mode.crtc_htotal      (expected 2842, found 2720)
mismatch in hw.pipe_mode.crtc_hsync_start (expected 2762, found 1380)
mismatch in hw.pipe_mode.crtc_hsync_end   (expected 2802, found 1400)
mismatch in hw.pipe_mode.crtc_vtotal      (expected 1710, found 1800)
```

后续 atomic commit 连锁失败，内核崩溃重启。**这个字段在这块面板上不能用。**

**③ 单链路（`dual_link=0`）→ 黑屏 + flip_done 超时**（早期已验，`SPLITTER + 左右 DL 缓冲`是这条链路的必需环节）

### 9.4 剩下那一帧差在哪

VBT 的 `port_desc` 里有个 `port_sync`（双 DSI 端口同步位）。翻遍 i915 源码：**只在 `intel_vbt_defs.h` 的结构体里定义，没有任何一处代码读它**。也就是说"两个 DSI 端口的帧相位对齐"这件事，驱动根本没实现。

右半边的固定一帧滞后，最可能就是两个端口帧相位没锁在一起（静态画面看不出来，一动就露）。**这层没有 VBT 级开关，只能改内核。**

### 9.5 目前可用的档位

| GRUB 菜单项 | VBT | 链路速率 | 状态 |
|---|---|---|---|
| `Ubuntu`（默认） | v1 | 1.99 Gbps | 正常，最佳 |
| `Ubuntu 7.0 试验 链路2.10G` | 2.10G | 2.10 Gbps | 待测 |
| `Ubuntu 7.0 非突发 (回退)` | v2 | 0.87 Gbps | 正常，缝更明显 |
| `Ubuntu 7.0 试验 同步脉冲` | v3 | 0.87 Gbps | 正常，无改善 |
| ~~高突发 4G / 命令模式 / 接缝重叠4~~ | — | — | 已从菜单移除（黑屏 / 花屏 / 崩溃） |

### 9.6 改 VBT 的通用脚本

```python
import struct, hashlib
base = bytearray(open('/lib/firmware/vbt_orig.bin','rb').read())
vsz  = struct.unpack_from('<H', base, 0x18)[0]     # 总长
b    = bytearray(base[:vsz])
GEN, PD, TBF = 4253, 4257, 4262                    # general_params / port_desc / target_burst_mode_freq

def fixck(x):                                      # 重算 0x1a 校验和
    x[0x1a] = 0
    x[0x1a] = (0x100 - (sum(x) & 0xFF)) & 0xFF

g = struct.unpack_from('<I', b, GEN)[0]
g = (g & ~(1 << 5)) | (3 << 6)      # bit5 is_cmd_mode=0（点亮必需）；bit[7:6]=3 借 burst 比例抬链路
struct.pack_into('<I', b, GEN, g)
struct.pack_into('<I', b, TBF, 1050000)            # 目标 2.10 Gbps/通道
fixck(b)
open('/lib/firmware/vbt_custom.bin','wb').write(bytes(b))
```

**换算公式**（实测反推）：`比例% = target / 437391 × 100`；`pclk = 145797 × 比例 ÷ 100`；`链路速率 = pclk × 24 ÷ 4`。

### 9.7 还没试的方向

- 改内核：`configure_dual_link_mode()` 里的 `dl_buffer_depth = hactive/2`（本机 = 1280）是硬编码的，改成更小的值可能缩短右半边的缓冲延迟。i915 在本机是**模块**（`CONFIG_DRM_I915=m`），可以只重编 `i915.ko`，不必全量编译内核。
- 降 bpp（RGB565）以减少每行位数，理论上能让右半边提前 1/3 到达，但 OLED 渐变会出色带，且面板 COLMOD 未必接受。
## 10. 链路速率阶梯：把 DSI 压到面板上限

第 9 章只验证了「越快越好」和「约 2.0 Gbps 上限」这两个粗结论。这一章把 2.0–2.5 Gbps 之间按 ratio 单步（0.0087 Gbps）扫了一遍，找到真正的硬上限，并记录了过程中一个很坑的问题。

### 10.1 换算链条（源码依据）

`drivers/gpu/drm/i915/display/intel_dsi_vbt.c` 里，双链路 FRONT_BACK 的起始 pclk 是 `mode->clock / 2`，随后：

```c
bitrate = intel_dsi_bitrate(intel_dsi);          /* = pclk * bpp / lane_count */
burst_mode_ratio =
    DIV_ROUND_UP(mipi_config->target_burst_mode_freq * 100, bitrate);
intel_dsi->pclk = DIV_ROUND_UP(intel_dsi->pclk * burst_mode_ratio, 100);
```

本机 `bpp=24`、`lane_count=4`、`mode->clock=291594`，所以：

- 起始 pclk = 145797（每通道）
- ratio 每 +1，pclk +1458，单通道链路 +0.0087 Gbps
- 用多条实测点反推 `bitrate` 落在 434k–438k，取 **435.4k** 换算误差不超过一个 ratio 步进

`链路速率 = pclk × 24 ÷ 4 = pclk × 6`。注意 pclk 是向上取整的，实测值会比公式值高几 kHz，属正常。

### 10.2 实测阶梯

同一台机器、同一 VBT 基底，**只改 `target_burst_mode_freq` 这一个 u32**：

| target_burst_mode_freq | 观测 pclk | 单通道链路 | 现象 |
|---|---|---|---|
| 996 000（原始 v1） | 332 418 | 1.994 Gbps | 只有极快滑动才看得出接缝 |
| 1 050 000 | 352 830 | 2.117 Gbps | 比 v1 好一点 |
| 1 127 000 | 376 158 | 2.257 Gbps | 明显更好，稳定 |
| **1 138 900** | **381 990** | **2.292 Gbps** | **最佳档，滑动无接缝，稳定** |
| 1 153 000 | 384 906 | 2.309 Gbps | 花屏、闪屏 |
| 1 240 000 | 414 064 | 2.484 Gbps | 大块彩色雪花（链路误码） |

结论：**2.292 到 2.309 只差 0.74% 就翻车**。这不是线性劣化，而是 DSI PHY / 面板锁频的硬上限，继续往上加没有意义。日常使用取 2.292 Gbps。

旁证：同一份 VBT 在 6.8 内核下 `found` 值同样是 332418，说明链路速率只由 VBT 的 target 决定，与内核版本无关；不同内核版本的观感差异来自水位/边界处理，不是速率。

### 10.3 一个必须记住的坑：手写 menuentry 漏 `initrd` 行

**现象**：开机紫屏 `KERNEL PANIC!` + `VFS: Unable to mount root fs on unknown-block(0,0)`，重启后换内核可进系统。

**真实原因**：手写的实验引导项只写了 `linux` 行，**漏了 `initrd` 行**。内核启动了但没有 initramfs，自然找不到 nvme 上的根分区。

**误判代价**：很容易先怀疑 `update-initramfs` 把 initrd 弄坏了，白查一轮。实际上 initrd 完全正常——`lsinitramfs` 列出 2061 个条目、`exit=0`、`nvme.ko.zst` 都在、`/` 也有 425G 空闲。

**检查方法**：

```sh
awk '/menuentry .你的标题/,/^}/' /boot/grub/grub.cfg   # 有没有 initrd 行
```

自己写 `/etc/grub.d/4x_xxx` 时，`linux` 行和 `initrd` 行必须成对出现，标题里带中文也别用双引号混 `f-string` 拼，容易被替换搞出半截标题导致 `GRUB_DEFAULT` 匹配不上。

### 10.4 最终落地配置

- 默认项：`Ubuntu 7.0 主力 DSI 2.292G`，`i915.vbt_firmware=vbt_r262.bin`，target 1 138 900
- `GRUB_DEFAULT=saved` + `grub-set-default`，其余档位收进 `submenu`，菜单不再冗长
- 固件要**同时**放 `/lib/firmware/` 和写进 initramfs（`/etc/initramfs-tools/hooks/` 里 `copy_file`），否则早期 KMS 加载 i915 时取不到 VBT，会退化成黑屏或原版参数
- 换档验证只需要一条：`journalctl -k -b 0 | grep pixel_rate`，看 `found` 值即可

### 10.5 生成脚本

```python
import struct
src = open('/lib/firmware/vbt_video.bin', 'rb').read()   # 已改好的视频模式基底
TBF = 4262        # target_burst_mode_freq 的偏移
CK  = 0x1a        # 校验和字节

def mk(target, out):
    b = bytearray(src)
    struct.pack_into('<I', b, TBF, target)
    b[CK] = 0
    b[CK] = (0x100 - (sum(b) & 0xFF)) & 0xFF
    open(out, 'wb').write(bytes(b))

mk(1138900, '/lib/firmware/vbt_r262.bin')   # 2.292 Gbps 主力档
```
---

## 十一、收尾：让帧率自洽、把面板请回 60 Hz

第十章把链路速率摸到了 2.292 Gbps 的天花板，但那只是"像素送得快"，屏幕刷新的**节奏**还是一片混沌：内核以为 60 Hz，硬件实际在 78.6 Hz。这一章是把这个错位彻底拆掉之后的三次实验记录。

### 11.1 DRM 报 60 Hz，面板却在 78.6 Hz

burst 模式只做一件事：把像素时钟乘以 `burst_mode_ratio`，**不改模式本身**。源码链条（`drivers/gpu/drm/i915/display/intel_dsi_vbt.c`）：

```c
/* 第 795 行 */
intel_dsi->pclk = mode->clock;          /* 取 VBT 里的 dclk */
if (intel_dsi->dual_link)
    intel_dsi->pclk /= 2;               /* 双链路每口半速 */

/* 第 831–841 行 */
if (mipi_config->target_burst_mode_freq < bitrate) {   /* 硬性拒绝 */
    drm_err(..., "Burst mode freq is less than computed\n");
    return false;
}
burst_mode_ratio = DIV_ROUND_UP(mipi_config->target_burst_mode_freq * 100, bitrate);
intel_dsi->pclk   = DIV_ROUND_UP(intel_dsi->pclk * burst_mode_ratio, 100);
```

其中

```
bitrate = pclk × bpp / lane_count = pclk × 24 / 4 = pclk × 6
```

所以 VBT 的 `target_burst_mode_freq` 是**唯一的速率旋钮**，而模式的 `clock` 字段始终是原始 dclk。三个实测点回代全部吻合：

| target_burst_mode_freq | ratio | pclk(单口) | CRTC 时钟 | 面板实际刷新 |
|---|---|---|---|---|
| 996 000 | 114 | 166 209 | 332 418 | 68.4 Hz |
| 1 138 900 | 131 | 190 995 | 381 990 | 78.6 Hz |
| 1 153 000 | 132 | 192 453 | 384 906 | 79.2 Hz（花屏） |

即：用户看到的"更顺滑"是真，但桌面出帧节奏和面板扫描节奏从这一刻起就分家了。所谓 `mismatch in pixel_rate (expected 291594, found 381990)` 那条报错，正是这个分家的收据。

### 11.2 改 VBT dclk 让时钟自洽，只改一半就会卡开机

思路很直接：把 VBT 里的 dclk 也改成 381 990，再把 `target` 设成等于 bitrate，让 `ratio = 100%`，硬件行为一个像素都不变，但内核和桌面都知道"这是 78.6 Hz"。

VBT 里这块时序的实际布局（文件偏移，u16 除 dclk 外）：

| 偏移 | 字段 | 原值 |
|---|---|---|
| 7936 | dclk（u32） | 291 594 |
| 7940 | hactive | 2560 |
| 7942 | hblank | 282 |
| 7944 | hsync_offset | 202 |
| 7946 | hsync_width | 40 |
| 7948 | vactive | 1600 |
| 7950 | vblank | 110 |
| 7952 | vsync_offset | 15 |
| 7954 | vsync_width | 15 |

**坑在这里**：dclk 和 target 是耦合的。第一次只把 dclk 改成 381 990、target 拍脑袋填成"原来的一半"572 985，结果：

```
i915 0000:00:02.0: [drm] *ERROR* Burst mode freq is less than computed
i915 0000:00:02.0: [drm] *ERROR* crtc 170: Can't calculate constants, dotclock = 0!
```

表现为**开机卡在启动画面**——但系统其实是起来的，SSH 能进、`uptime` 正常，只是显示配置阶段被内核拒绝，没有任何 CRTC 被点亮。

正确值是 `bitrate = (381990/2) × 24 / 4 = 1 145 970`。改对之后 `ratio = 100%`，`port_clock` 保持不变（2 291 940），刷新率在 DRM 里如实报成 78.60 Hz，`mismatch in pixel_rate` 消失。

教训可以概括成一句：**VBT 的 dclk 与 target_burst_mode_freq 必须同改，且 target 不许小于当帧的 bitrate**，否则不是花屏，是根本没有模式。

### 11.3 78.6 Hz 的代价：面板被超频了

时钟自洽之后残影依然存在，于是排除了"桌面与硬件帧率错配"这一条。剩下的共同点只有一个——**面板实际被扫在 78.6 Hz**，而这块屏标称 60 Hz。

这是行扫被拉快 31% 的典型后果：快速移动的垂直边缘会留下"自上而下逐步生成"的痕。把面板请回 60 Hz 后，左右两侧的残影明显减轻。

要把帧率压回 60，同时保住 2.292 Gbps 的链路（错位改善靠它），只有两条路：

| 做法 | 改动 | 结果 |
|---|---|---|
| 加宽垂直消隐 | vblank 110 → 640（vtotal 1710 → 2240） | 60.004 Hz，行数变 2240，长空白期面板易出痕 |
| 加宽水平消隐 | hblank 282 → 1163（htotal 2842 → 3723） | 60.002 Hz，**行频 102.60 kHz 与原厂完全一致** |

推荐后者。第二种做法下面板看到的垂直线数、行频、垂直同步位置全部是原厂值，唯一变化是每行结束后多空 921 个像素的时间，驱动 IC 的充放电与 OLED 保持时序完全不受打扰。

顺带说明这条路为什么能兼顾两头：错位（半边滞后）由链路速率决定，帧率由 htotal×vtotal 决定，两者在 burst 模式下本来是绑死的，靠"加消隐"才被拆开。

### 11.4 FBC 为什么开不起来：白名单只认 8 bit

想再用 FBC 压一压连续拖动时的显示取数带宽，结果：

```
$ cat /sys/kernel/debug/dri/1/i915_fbc_status
FBC disabled: pixel format not supported
  [PLANE:34:plane 1A]: pixel format not supported
```

原因在 `intel_fbc.c`：

```c
static bool pixel_format_is_valid(const struct intel_plane_state *plane_state)
{
    ...
    else if (DISPLAY_VER(display) >= 5 || display->platform.g4x)
        return g4x_fbc_pixel_format_is_valid(plane_state);
```

TGL（DISPLAY_VER 12）走的是 `g4x_fbc_pixel_format_is_valid()`，只接受 8 bit 的 `XRGB8888`。而桌面合成器的 framebuffer 是 `XR30`（10 bit）：

```
uapi: [FB:633] XR30 little-endian (0x30335258), 2560x1600, visible=visible
```

`0x30335258` 就是 `'XR30'`。所以 `i915.enable_fbc=1` 在这台机器上**等于没开**，只会多两条 WARN。想真正吃到 FBC，得先让合成器退到 8 bit 输出，是否值得牺牲色深另说。

### 11.5 一批"看起来吓人但其实无害"的 WARN

| 日志 | 来源 | 判断 |
|---|---|---|
| `WARNING: display/icl_dsi.c:787 at gen11_dsi_pre_enable` | `MISSING_CASE(intel_dsi->video_mode)`——OP_MODE 寄存器没有 BURST 档 | 从强制视频模式起就一直在，无害 |
| `mismatch in set_context_latency (expected 0, found 63936)` | `intel_modeset_verify.c` 校验 DSI 某寄存器读到垃圾值 | 无害噪声 |
| `mismatch in crtc_htotal (expected 3723, found 3722)` | 硬件按 htotal−1 编码，校验未折算 | 属正常差值 |
| `pipe state doesn't match!` | 上面几条的汇总输出 | 无害 |

判据很简单：只要 `i915_display_info` 里 CRTC 是 `active=yes`、`plane 1A visible=yes`、`port_clock` 符合预期，这些 WARN 都可以忽略。

### 11.6 最终落地配置

| 项 | 值 |
|---|---|
| 模式 | `2560x1600 60.002 Hz`，htotal 3723 / vtotal 1710 |
| 行频 | 102.60 kHz（与原厂 291594/2842 完全一致） |
| VBT | `vbt_60h.bin`：dclk 381 990、hblank 1163、vblank 110、target 1 145 970、ratio 100% |
| DSI 链路 | 2.292 Gbps（相对原始 1.994 G 提升 15%，左半边滞后的修复来源） |
| DL 缓冲深度 | 640 行（低于 512 会出现拖动时局部重绘/内容不完整） |
| PSR / FBC / DC | 全部关闭 |
| 内核参数 | `i915.enable_psr=0 i915.enable_fbc=0 i915.enable_dc=0 i915.nuclear_pageflip=1 i915.vbt_firmware=vbt_60h.bin i915.dsi_dl_depth=640` |

遗留问题：连续快速拖动窗口时，边框仍会有极轻微的生成痕迹。推断是扫描取数在持续高负载下偶发追不上（显示取数率比原厂高 31%，而 FBC 又用不了），属这套方案的固有成本。

### 11.7 生成脚本

```python
import struct

src = open('/lib/firmware/vbt_video.bin', 'rb').read()   # 已修正为视频模式的基底
DCLK, HBL, VBL, TBF, CK = 7936, 7942, 7950, 4262, 0x1a

b = bytearray(src)
struct.pack_into('<I', b, DCLK, 381990)   # 让模式本身就是 78.6 Hz 的像素率
struct.pack_into('<H', b, HBL, 1163)      # htotal 2842 -> 3723，把帧率压回 60
struct.pack_into('<H', b, VBL, 110)       # vtotal 保持原厂 1710

pclk    = 381990 // 2                     # 双链路每口半速
bitrate = pclk * 24 // 4                  # bpp 24 / 4 lane
struct.pack_into('<I', b, TBF, bitrate)   # target == bitrate -> ratio 100%

b[CK] = 0
b[CK] = (0x100 - (sum(b) & 0xFF)) & 0xFF  # 校验和必须重算
open('/lib/firmware/vbt_60h.bin', 'wb').write(bytes(b))
```

配套内核参数里记得带 `i915.dsi_dl_depth=640`，那一项是第十一章之前就定下来的安全下限。

---

## 十二、迁到 deepin 25.3.0：同一套方案在新系统上重落地

日期：2026-12-21　　主机名：Qin-PC　　用户：`Qin`

2026-12-21 把这台机器从 Ubuntu 24.04 **整盘覆盖**安装成 deepin 25.3.0 社区版（内核 `6.6.159-amd64-desktop-hwe`，ostree + 磐石不可变结构）。VBT 那套思路完全通用，但踩了三个 Ubuntu 上没有的坑，其中一个直接导致"配了等于没配"。

### 12.1 坑一：磐石只读，`/lib/firmware` 写不进去

```
$ sudo cp vbt_60h.bin /lib/firmware/
cp: 无法创建普通文件 '/lib/firmware/vbt_60h.bin': 只读文件系统
```

deepin 25 的"磐石"把 `/usr`（连带 `/lib` → `/usr/lib` 的软链）只读挂载。要开写：

```bash
sudo deepin-immutable-writable enable      # 新版
# 旧版：sudo deepin-immutable-ctl disable-system-protect enable
# 执行后需重启生效
```

代价是快照与原子回滚失效。要往 `/lib/firmware`、`/lib/modules` 里写东西，这个取舍绕不过去。

### 12.2 坑二：VBT 必须打进 initramfs（本章最关键的一条）

装完脚本、modprobe 参数也写对了，`cat /sys/module/i915/parameters/vbt_firmware` 确实返回 `vbt_60h.bin`，但屏幕依旧是半屏果冻。dmesg：

```
i915: firmware: failed to load vbt_60h.bin (-2)
i915: *ERROR* Requesting VBT firmware "vbt_60h.bin" failed (-2)
...
mismatch in crtc_htotal (expected 2842, found 2720)
```

**`-2` 就是 `ENOENT`，文件根本没过手。** 文件在 `/lib/firmware` 里躺着，但 i915 是在 **initramfs 阶段** probe 的，那一刻真正的根文件系统还没挂载，它只能看到 initrd 里打包的内容。

initrd 里本来有一整目录 `usr/lib/firmware/i915/*`，但**没有任何 `vbt_*.bin`**：initramfs-tools 只会自动收集模块通过 `MODULE_FIRMWARE` 声明过的固件，而 `vbt_firmware=` 是运行时参数，它不知道，不会主动打包。Ubuntu 那边是靠 `/etc/initramfs-tools/hooks/` 里的自定义 hook 解决的，deepin 全新安装后这个 hook 不存在。

补一个 hook（`/etc/initramfs-tools/hooks/i915-vbt`，权限 755）：

```sh
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case $1 in
prereqs) prereqs; exit 0 ;;
esac
. /usr/share/initramfs-tools/hook-functions
for f in vbt_60h.bin vbt_video.bin vbt_r262.bin; do
    [ -f "/lib/firmware/$f" ] && copy_file firmware "/lib/firmware/$f"
done
```

然后 `sudo update-initramfs -u -k all`，用 `lsinitramfs /boot/initrd.img-<内核> | grep -i vbt` 确认三行都在，再重启。

**判断固件到底加载成功没有，看 dmesg 有没有 `failed to load vbt_*.bin`，不要只看 `/sys/module/i915/parameters/vbt_firmware`——那个参数只说明"参数值被记下了"，不代表文件读到了。**

### 12.3 坑三：`nomodeset` 是持久化在 `/etc/default/grub` 里的

deepin 安装器的 `installation without graphics driver` 选项等价于带 `nomodeset`，它会写进 `/etc/default/grub` 的 `GRUB_CMDLINE_LINUX_DEFAULT`，再由 `update-grub` 展开到 `/boot/grub/grub.cfg`（本机 4 处）。

在 GRUB 菜单里按 `e` 临时删掉**只能管这一次**，重启就回来了。要持久生效必须：

```bash
sudo sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="video=efifb:nobgrt splash quiet loglevel=0 locales=zh_CN.UTF-8"/' /etc/default/grub
sudo update-grub
```

排查期间建议先把 `quiet splash loglevel=0` 换成 `loglevel=7`：屏幕万一挂了，开机报错直接显示在屏上；另外 `sudo journalctl -k -b -1` 能读上一次启动的内核日志，黑屏也不会丢证据。

### 12.4 结果：一次对上

12.2 + 12.3 修完重启，`i915_display_info` 直接给出与 Ubuntu 完全一致的时序：

```
[CRTC:98:pipe A]:
    adjusted_mode="2560x1600": 60 381990 2560 2762 2802 3723 1600 1615 1630 1710
[CONNECTOR:308:DSI-1]: status: connected
    "2560x1600": 60 381990 2560 2762 2802 3723 1600 1615 1630 1710 0x48 0x5
```

刷新 \(381990000 \div (3722 \times 1710) = 60.018\ \text{Hz}\)。屏幕正常，无果冻、无残影。

**与 Ubuntu 最大的不同：这一版没有替换 `i915.ko`。** deepin `6.6.159` 的原厂模块在 2.292 G 链路上没有出现 Ubuntu 上那种果冻，说明 `dsi_dl_depth=640` 在这台机器的这个内核上不是必需的。**说明：原厂模块不提供 `dsi_dl_depth` 参数，也没有暴露读取实际 DL 深度的接口，所以这条判据只有"画面是否果冻"，没有数值证据。**

这个差异带来一个很实际的好处：不需要编译模块、不需要 DKMS、不需要给模块签名，**Secure Boot 可以直接重新打开**——整套修复只有"一个数据文件 + 一个 modprobe 参数 + 一个 initramfs hook"，全是纯数据。

### 12.5 顺手消掉 htotal 的 3723/3722 报错

VBT 里 hblank 1163 → htotal 3723（奇数），而转码器只存偶数值，硬件读回来是 3722，于是每次开机刷 8 行：

```
*ERROR* [CRTC:98:pipe A] mismatch in crtc_htotal (expected 3723, found 3722)
```

把 hblank 改成 1162（htotal 3722）：硬件实际值一个像素都没变，刷新仍是 60.018 Hz，但校验通过、日志彻底安静。改完记得重算 `0x1a` 的校验和并重建 initrd。

**校验和的口径容易搞错**：`0x1a` 要让**整个 VBT 文件**逐字节求和的低 8 位为 0，而不是只算头部 0x20 字节。实测两种口径给出的字节值完全不同（整个文件 0x5c / 仅头部 0x26），按头部算出来的值会被 i915 拒收，表现是 **VBT 静默回退到原厂、症状打回半屏果冻**，而且 dmesg 里只会留下一条容易被忽略的校验失败，很容易误判成"这次改动无效"。

### 12.6 deepin 版最终配置

| 项 | 值 |
|---|---|
| 系统 | deepin 25.3.0 社区版，ostree + 磐石（已 `deepin-immutable-writable enable`） |
| 内核 | `6.6.159-amd64-desktop-hwe`，**原厂 i915.ko（未替换）** |
| VBT | `vbt_60h.bin`：dclk 381 990、hblank 1162、vblank 110、target 1 145 970、`general_params` bit5 = 0 |
| initramfs hook | `/etc/initramfs-tools/hooks/i915-vbt` |
| modprobe | `/etc/modprobe.d/zz-i915-matebook.conf`：`enable_psr=0 enable_fbc=0 enable_dc=0 nuclear_pageflip=1 vbt_firmware=vbt_60h.bin` |
| 启动参数 | `video=efifb:nobgrt splash quiet loglevel=0 locales=zh_CN.UTF-8`（**无 nomodeset**） |
| 实测时序 | `60 381990 2560 2762 2802 3723/3722 1600 1615 1630 1710`，60.018 Hz，DL 双链路 |
| 备份 | `/root/matebook-deepin-backup/`（固件、modprobe、hook、grub 及打包 tar.gz） |

### 12.7 验证与回滚

验证：

```bash
sudo cat /sys/module/i915/parameters/vbt_firmware            # 应输出 vbt_60h.bin
sudo dmesg | grep -iE "failed to load vbt|Requesting VBT"    # 应无输出（加载成功时不打印）
sudo cat /sys/kernel/debug/dri/0/i915_display_info | head -6 # 看 adjusted_mode
```

回滚：`/root/matebook-deepin-backup/vbt_60h.bin.hblank1163` 拷回 `/lib/firmware/vbt_60h.bin` 后 `update-initramfs -u`；或在 modprobe 里改成 `vbt_firmware=vbt_video.bin`（只做了视频模式修正、保留原厂时序）做对比排查。

### 12.8 脚本

`deepin/install-deepin.sh` 一把梭：复制固件、写 modprobe、写 initramfs hook、重建 initrd、备份原厂模块。执行前请先 `deepin-immutable-writable enable` 并重启。

`deepin/mkvbt_1162.py`：从 `vbt_video.bin` 生成 hblank=1162 的版本并重算校验和。

### 12.9 系统升级后自动重建：自愈机制

这套修复横跨三个位置，任何一处被升级动作碰到都会失效：

| 升级动作 | 会被破坏的东西 | 表现 |
|---|---|---|
| 内核升级 | 新内核的 initrd 重新生成，若 hook 被覆盖/丢失则不含 VBT | 半屏果冻 |
| 系统（ostree）升级 | `/usr/lib/firmware` 整体换新，VBT 文件消失 | 半屏果冻 |
| GRUB 配置重写 | `nomodeset` 可能被写回 `/etc/default/grub` | i915 不接管，黑屏/低分辨率 |

**做法：母本 + 双触发 + 幂等。**

- **母本**：`/var/lib/matebook-oled-fix/`（数据分区 p5，系统升级不会覆盖），存放三个 VBT、modprobe 配置、initramfs hook。升级时只需保证母本在。
- **自愈脚本**：`/usr/local/sbin/matebook-oled-fix-apply`（`/usr/local` 同样在数据分区上）。做五件事：固件存在且哈希一致、modprobe 参数正确、hook 存在、`/etc/default/grub` 无 `nomodeset`、**每个已安装内核的 initrd 都含 VBT**。全部已正确时不做任何改动。
- **触发一**：`/etc/apt/apt.conf.d/99matebook-oled-fix` 里的 `DPkg::Post-Invoke`，任何 apt/dpkg 事务结束就校验一次——内核包装完、initrd 刚生成的那一刻正好接上。
- **触发二**：`matebook-oled-fix.service`（oneshot，`multi-user.target`），每次开机再兜一次底。

实测（都是真跑出来的）：

| 测试 | 手段 | 结果 |
|---|---|---|
| initrd 缺 VBT | 移走 hook、重建 initrd（vbt 条目数 0），再触发自愈 | 检出 → 自动重建 → 复查 vbt 条目数 3 |
| 固件被改坏 | `dd` 往 `vbt_video.bin` 里写随机字节 | 检出 → 还原，md5 与母本一致 |
| 正常态 | 直接执行 | `状态正常，无需改动`，不做多余重建 |

**三个必须知道的边界：**

1. **自愈只对"下一次启动"生效**。initrd 是启动期读进内存的，当前这次启动坏了它修不了，只能是重启后恢复。所以升级完内核后，出事的那一次重启仍然会花屏，第二次就好。
2. **磐石如果被重新启用，自愈会失败**。脚本第一件事就是探测 `/lib/firmware` 可写性，只读会先尝试 `mount -o remount,rw /usr`，仍不行就写日志 + 留 `/run/matebook-oled-fix.warn`，退出码 2。这种情况需要人工 `deepin-immutable-writable enable`。系统大版本升级后建议 `tail /var/log/matebook-oled-fix.log` 看一眼有没有这个报错。
3. **不要手动替换 `i915.ko`**。这一版方案全程用原厂模块，一旦有人往 `/lib/modules` 塞自编译模块，内核一升级就会 DKMS/签名两头踩坑。

安装方式：`sudo bash deepin/install-autoheal.sh`（会以当前系统已生效的文件为母本快照）。日志在 `/var/log/matebook-oled-fix.log`，手动触发 `sudo matebook-oled-fix-apply`。
---

## 第十三章：升级到 6.18 滚动内核（2026-12-21）

### 13.1 为什么升内核

deepin 27（25 直升）官方规划页写的是 2026 年 12 月、状态【规划中】；论坛 12-15 开内测、12-18 推 Beta2，需论坛等级 ≥4，入口在「控制中心 → 系统更新 → 更新设置 → 高级设置」。进不去内测，于是改为只升内核试水——这套显示修复是纯 VBT 数据 + i915 时序，内核越新越可能自带修复，风险也比整系统内测低得多。

### 13.2 源里有什么

`community-packages.deepin.com/beige/ crimson` 上 6.6 分支已到顶（`6.6.159-amd64-desktop-hwe` 就是最新），另有 `-amd64-desktop-rolling` 的 6.12.x / 6.18.x。选 `6.18.63-amd64-desktop-rolling`（包版本 25.01.01.42，安装体积约 210 MB），**与 6.6 并存，不卸载任何东西**。

### 13.3 升级前先留退路

```bash
# GRUB 菜单等待 1s → 5s：新内核起不来时来得及手选旧内核
sudo sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=5/' /etc/default/grub
grep -q '^GRUB_TIMEOUT_STYLE' /etc/default/grub || echo 'GRUB_TIMEOUT_STYLE=menu' | sudo tee -a /etc/default/grub
sudo update-grub
sudo cp /etc/default/grub /root/matebook-deepin-backup/grub.before-kernel618
```

### 13.4 安装

```bash
sudo apt-get update
sudo apt-get install -y linux-image-6.18.63-amd64-desktop-rolling linux-headers-6.18.63-amd64-desktop-rolling
```

DKMS 会用 MOK 签名重建 `deepin-anything`，日志里能看到签名流程跑完。

### 13.5 重启前四项验证（别省）

| 检查 | 命令 | 期望 |
|---|---|---|
| 新 initrd 含三份 VBT | `lsinitramfs /boot/initrd.img-6.18.63-amd64-desktop-rolling \| grep -i vbt` | 3 行 |
| 新内核 i915 五个参数都在 | `sudo modinfo -k 6.18.63-amd64-desktop-rolling i915 \| grep parm` 里含 `enable_psr/enable_fbc/enable_dc/nuclear_pageflip/vbt_firmware` | 5 个都有 |
| i915 是模块不是内置 | `sudo grep CONFIG_DRM_I915= /boot/config-6.18.63-amd64-desktop-rolling` | `=m` |
| 默认启动项指向 6.18 | `grep -n "vmlinuz-6" /boot/grub/grub.cfg` | 默认项是 6.18 |

> **坑：`modinfo` 必须 root。** 用普通用户跑 `modinfo -k 6.18…` 读不到 `/lib/modules` 的模块索引，会看到"五个参数全缺失"的假象。本人当场误判过一次，换 root 复核才确认全在。

### 13.6 重启后实测结果

| 项目 | 6.6.159 | 6.18.63 |
|---|---|---|
| `vbt_firmware` 参数 | `vbt_60h.bin` | `vbt_60h.bin` |
| 时序 | `60 381990 2560 2762 2802 3722 1600 1615 1630 1710` | **完全一致** |
| i915 ERROR/WARNING 计数 | 9（含 `DSI link not ready`） | **0** |
| 背光 | `intel_backlight` | `intel_backlight`（4095/4095，唤醒后自动恢复） |
| 触摸 / 笔 | `HID 12d1:10b8` | Touchpad / Stylus / Mouse / Keyboard 全在 |
| 无线 / 传感器 / 音频 | — | `iwlwifi`、`intel_ish_ipc`、`hid_sensor_accel_3d`、`sof-hda-dsp` 全加载 |
| 升级自愈自检 | `状态正常，无需改动` | `状态正常，无需改动` |

启动耗时 35.3s（firmware 6.4 + loader 17.4 + kernel 3.7 + userspace 7.8），loader 段里含着留给手选的 5s 菜单窗口。

### 13.7 一条必知的无害警告

```
Missing case (intel_dsi->video_mode == 3)
WARNING: CPU: … at drivers/gpu/drm/i915/display/icl_dsi.c:780 gen11_dsi_configure_transcoder
```

**开机第一帧就有**，每次点亮屏幕/唤醒各来两条，跟睡眠无关。原因：VBT 里 `is_cmd_mode` 已清零，但原厂的 `video_transfer_mode=3` 没动，6.18 把它映射到枚举第 3 项，落进 `switch` 的 `default` 报 MISSING_CASE。

画面、时序、背光全部正常，说明 DSI 的 timing 寄存器由 `gen11_dsi_set_transcoder_timings` 那条路径写入，不依赖这个分支。**结论：不动它。** 这一版时序是逐字对齐 Ubuntu 基线的，改 `video_transfer_mode` 有把 2.292 Gbps 双链路带偏的风险，收益为零。

### 13.8 回退

- 临时：重启进 GRUB，选第 4 项 `…, Linux 6.6.159-amd64-desktop-hwe`
- 永久：`sudo apt remove linux-image-6.18.63-amd64-desktop-rolling linux-headers-6.18.63-amd64-desktop-rolling`，之后可把 `GRUB_TIMEOUT` 改回 1

---

## 第十四章：合盖不休眠

### 14.1 现象

合上盖子什么都不发生：不睡、不关屏，机器继续跑。

### 14.2 排查链（四层，缺一层就解释不通）

| 层 | 读数 | 结论 |
|---|---|---|
| logind 配置 | `/etc/systemd/logind.conf`：`HandleLidSwitch=ignore` | systemd 被明确要求不处理合盖 |
| 抑制锁 | `systemd-inhibit --list` 里有 `org.deepin.dde.Power1 … handle-lid-switch … block` | deepin 抢了处理权，logind 更不会动手 |
| deepin 显示守护 | `daemon/display: manager_lid.go:120: Lid event, but no builtin monitor found` | deepin 收到事件后**早退**，既不关屏也不睡 |
| 面板信息 | `/sys/class/drm/card0-DSI-1/edid` = **0 字节** | DSI 面板没有 EDID，deepin 无法把它标记成"内置屏" |

链条串起来：**EDID 为空 → 认不出内置屏 → `manager_lid.go` 提前 return → deepin 什么都不做；但它已经 block 了 logind → 系统层面也没人做。**

顺带确认 deepin 没留开关：`org.deepin.dde.daemon.power` 的 dconfig 里只有休眠延时一类键（`linePowerSleepDelay` 等），**没有** `lidSwitchAction` / `lidIsPresent`。

### 14.3 为什么不去硬改 logind

`HandleLidSwitch=suspend` 会被那把 block 抑制锁挡住，而抑制锁是 deepin 自己注册的，没有配置项能撤。硬绕（杀进程、清锁）会连带破坏它的锁屏与延时逻辑，得不偿失。所以选择自己接管。

### 14.4 做法：evdev 守护 + 二次校验

`deepin/lid-suspend/matebook-lid-suspend`：直接读 `/dev/input/eventX` 的 `SW_LID`，看到"合上"后**等 1.5 秒再读一次 `/proc/acpi/button/lid/*/state`**，仍为 `closed` 才 `systemctl suspend`。

去抖不是多余的：deepin 自己的日志里就出现过 1 秒内 `closed → open → closed` 的来回抖动（`manager_lid.go:45/52` 交替），这种抖动如果直接拿来触发，会出现"一盖就秒醒"。

### 14.5 验证

| 测试 | 手段 | 结果 |
|---|---|---|
| 睡眠 / 唤醒 | 桌面 → 电源 → 待机，按电源键唤醒 | `PM: suspend entry (s2idle)` → `PM: suspend exit`，唤醒后时序仍为 `… 3722 …`，背光自动回 4095，无 i915 错误 |
| 合盖 | 合盖 → 睡眠 → 开盖唤醒 | 合盖后 **1 秒**进睡眠（`SW_LID value=1` → `确认合盖` → `suspend 返回码 0`），开盖直接唤醒，时序仍为 `… 3722 …`，背光回 4095，`i915` 报错 0 |

**实测日志（2026-12-21 12:33–12:34，两次合盖）：**

```
12:33:33 SW_LID 事件 value=1
12:33:34 确认合盖，执行 systemctl suspend      ← 合盖到入睡 1 秒
12:33:34 suspend 返回码 0
12:33:48 唤醒后盖子状态: open                  ← 开盖唤醒
12:33:48 SW_LID 事件 value=0
12:33:48 SW_LID 事件 value=1
12:33:49 去抖后状态为 open，忽略               ← 抖动被正确过滤
12:33:59 SW_LID 事件 value=1
12:34:01 确认合盖，执行 systemctl suspend
12:34:05 唤醒后盖子状态: open
```

**两个必须知道的现象：**

1. **偶发"进睡 → 3 秒退出 → 自动重入"**。内核日志表现为 `PM: suspend entry` / `exit` / `entry` 紧邻出现，最终稳定睡下。这不是守护重复触发（守护第二条 `确认合盖` 隔了 28 秒才出现），而是 systemd 在 `wakeup_count` 竞争下的重试：合盖瞬间的事件可能被计作 pending wakeup，导致第一次进睡被内核中止，systemd 立刻重试。代价是盖上后屏幕可能闪一下再黑，不影响结果。
2. **开盖瞬间 `SW_LID` 会连续抖动** `0 → 1 → 0 → 1`。这正是 14.4 里 1.5 秒二次校验存在的理由——实测证明，若只信事件，盖上后会立刻被自己的抖动唤醒。

### 14.6 边界

- **外接显示器时合盖也会睡。** deepin 原设计是"有外接屏就只关内屏"，这里做不到——它认不出内屏，自然分不清谁是谁。要"合盖只关内屏不睡"得另写一套。
- 守护是 `Restart=always`，脚本异常退出 3 秒后自起。
- 与升级自愈机制相互独立：自愈管显示，守护管合盖，互不依赖。

安装：`sudo bash deepin/install-lid-suspend.sh`。
---

## 第十五章：指纹 27c6:5105 的逆向记录（结论：Linux 侧暂不可支持）

本章记录的是**做过什么、拿到什么证据、卡在哪里**，不是"怎么装"。结论先给：**在可预见的工作量内，这颗传感器在 Linux 上跑不起来**；想用指纹，只能走"Windows 虚拟机 + USB 直通"。

### 15.1 设备形态

- USB ID `27c6:5105`（Shenzhen Goodix），序列号 `00000000001A`，挂在 `Bus 003`。
- 复合设备，两个接口：
  - 接口 0：CDC Comm，中断 IN `0x82`（8 字节，bInterval 16）
  - 接口 1：CDC Data，批量 OUT `0x01`（64 字节）、批量 IN `0x81`（64 字节）
- CDC 描述符齐全（ACM / SubClass 1 / Protocol 1 / Call Management→接口 1 / Union 0→1），所以 Linux 会把它认成串口，而不是"指纹设备"。
- `fprintd-list` 报 `No devices available`，属正常：libfprint 里没有任何驱动认领它。

### 15.2 Windows 侧驱动取证

从 Windows Update 取到官方包 **Goodix FP - Biometric 1.1.126.15**（updateID `7c567f31-cadd-433b-8b75-1c4a0a4348ae`），解出 9 个文件。关键信息：

- `gfusb.dll` 是 UMDF2 驱动（唯一导出 `FxDriverEntryUm`），USB 走 WUDF 而不是 WinUSB；导入只有 KERNEL32/ADVAPI32/CRYPT32/api-ms-win-power-*/ntdll。
- PDB 路径指向 Goodix **Milan** 家族（`MilanWatt` / `MilanSpi`）。
- 内嵌完整 **mbedTLS**，设备侧是 **TLS 服务端**，协商的套件只有 `TLS-PSK-WITH-AES-128-CBC-SHA256` / `TLS-PSK-WITH-AES-128-GCM-SHA256`。
- 也就是说：**USB 上跑的是 PSK-TLS，不是明文指令**。这一点决定了后面所有的失败。

### 15.3 帧格式（已在真机上验证）

反汇编 `UsbSendDataToDevice`（`0x5ebd4`）还原出的封装，并用真实设备回包交叉验证过：

```
头 4 字节： [0]=0xA0|nibble
            [1..2]=u16LE 正文长度
            [3]=(b0+b1+b2)&0xFF
正文：      [cmd]
            [len+1 u16LE]
            [data ...]
            [尾：0x88（明文） 或 累加和]
整包按 64 字节分块写 0x01
```

命令字编码：`cmd = (group<<4) | (op<<1)`，所以命令字节恒为偶数（`group` 0x01–0x0f）。

### 15.4 命令表（从 65 个调用点提取出 27 条）

用 `.pdata` 定界 + 交叉引用，把 `SendCmd(ctx, ?, group, op, len, ...)` 的所有调用点扫出来，得到驱动实际会发的命令：

| cmd | group/op | 载荷长度 | 说明（推断） |
|---|---|---|---|
| 0x40 / 0x60 / 0x70 | 04/00 06/00 07/00 | 变长 | 数据通道 |
| 0x82 | 08/01 | 5 | 设置参数 |
| 0x90 / 0x92 / 0x96 / 0x98 / 0x9a | 09/00..05 | 0/0/2/8/变长 | 采集/控制 |
| 0xa0 / 0xa2 / 0xa4 / 0xa6 / 0xa8 / 0xac / 0xae | 0a/00..07 | 变长/2/0/2/变长/5 | 图像与匹配 |
| 0xd0 / 0xd2 / 0xd4 / 0xd8 | 0d/00,01,02,04 | 2/2/2/2 | 初始化握手 |
| 0xe0 / 0xe4 / 0xe6 / 0xee | 0e/00,02,03,07 | 变长/0/2/2 | MCU 状态、版本 |
| 0xf0 / 0xf4 | 0f/00,02 | 变长/12 | 固件/配置 |

其中 `0xe4`（group 0x0e / op 0x02）对应 `MCU 状态`解析函数（`0x5d118`），日志格式串为
`mcu state: version:%d, isPOVImageValid:%d, isTlsConnected:%d, isLocked:%d, captured_num:%d(%d), ...`——`isTlsConnected` 这个字段本身就说明了设备在等 TLS。

### 15.5 真机探测结果（全部实测）

- 全 0x00–0xFF 偶数命令字扫描（载荷 `01 00`）：**只有 0x1e 应答**。
- 全命令字 + 空载荷扫描：**0 应答**。
- 按 15.4 表里 27 条命令逐条"复位后单发"（避免互相污染）：**全部 0 应答**。
- `0x1e`（group 01 / op 0f）需要载荷恰好是 `01 00` 才应答，回包：

```
a0 06 00 a6 | b0 03 00 | 1e 07 d2
头校验自洽（A0+06+00=0xA6），正文 cmd=0xB0、数据=1e 07 d2
```

- 直接把裸 TLS ClientHello 写 `0x01`：无回包；把 ClientHello 套进 15.3 的帧格式、换 11 种命令头（0x1e/0x40/0x60/0x70/0x80/0x90/0xa0/0xa2/0xac/0xe0/0xf0）再发：**依然 0 回包**。

### 15.6 PSK 引导链（这是真正卡死的地方）

`0x3ee18` 是生产/配网流程，日志串连成一条完整链路：

```
0.generate random psk  → 1.seal psk  → 2.process encrypted psk  → 3.write to mcu
```

- 生成：`generate_rand` 取 32 字节 PSK（失败串 `generate_rand failed with error code 0x%x`）。
- 封装：`gf_sgx_seal_data` → 内层 `gf_seal_data`（`0xbf50`）→ `0xc574`，输出 2040 字节上限、头部 TLV `0xBB010003`（字节序 `03 00 01 BB`），长度字段先填 `0x7f8` 再写实际值，整体对外层再按 4 字节对齐（日志 `remainder4 is not 0, add %d bytes`）。
  名字里带 `sgx`，但实现是**驱动内的软件函数**（二进制里能找到 AES S 盒表），不是真的要 SGX 硬件。
- 写入：`3.write to mcu`，把整包交给 MCU。

结论：**PSK 是主机侧随机生成的**，但要让 MCU 接受，必须先过 `seal` + `process` 两段基于驱动内密钥的封装。这两段的密钥与算法没有完全还原，且即使还原，"过 TLS 之后"还有一整套应用层指令（15.4 表里那一堆）以及模板比对逻辑。

### 15.7 为什么判定"移植级不可修"

四道门，缺一道都白搭：

1. **CDC 认领**：要自己写 USB 驱动/用户态栈，不能用 libfprint 现成的 MOC 驱动（`goodixmoc` 对 5105 零应答，已实测）。
2. **TLS PSK**：设备是服务端，必须先有 PSK；PSK 由 seal/process 这段厂商密钥封装，未还原完。
3. **应用层指令**：TLS 通了还要按 15.4 的表实现采集、上传图像、模板注册/比对。
4. **匹配算法**：模板比对付费算法在 `AlgoChicago*.dll` / `AlgoMilan.dll` 里，没有开源对应物。

前两条是"能不能连上"，后两条是"连上能不能用"。任何一条都够一个项目周期。

### 15.8 已经试过、确认做不通的路（别再重复）

- libfprint `goodixmoc`：加 ID 表 `27c6:5105`、认领接口 1、补 CDC `SET_LINE_CODING`/`SET_CONTROL_LINE_STATE` 之后，错误从 `submiturb failed errno=2` 变成 `transfer timed out`；用 pyusb 构造合法 CRC 轮询 MOC `GET_VERSION(0xD0)` 4 秒零字节 → 该固件不讲 MOC。
- 10 种简单 framing 探针：零应答。
- 裸 TLS ClientHello + 9 组 PSK/identity 组合（mbedTLS 客户端）：零 ClientHello 回应。
- 512 种 vendor 控制请求：只有 `SET_CONFIGURATION` 被 ACK。
- NOP（cmd 0x00）：无应答。

### 15.9 想用指纹，怎么办

- **可行**：Windows 虚拟机 + USB 直通（把 `27c6:5105` 整设备透传进去，指纹只在虚拟机里用）。成本是一个 Windows 镜像 + 一次直通配置。
- **不可行**：等 deepin/内核侧出驱动。上游 libfprint 的支持列表里没有 5105，deepin 源里也没有对应包。
- **不建议**：继续在真机上盲扫命令字或试写固件——后者有变砖风险，且即使写通也过不了 15.7 的第 3、4 道门。

### 15.10 复现材料（在本机 `/root/fp-build/`）

| 路径 | 用途 |
|---|---|
| `windrv/goodix5105.cab`、`windrv/ex/gfusb.dll` | 官方驱动与逆向对象 |
| `re/peutils.py` | 纯 stdlib 的 PE 解析（节表/导入/导出/字符串） |
| `re/rex.py` + `re/index.pkl` | 字符串↔代码交叉引用索引（93k 字符串 / 1197 函数） |
| `re/fn.py`、`re/flist.py`、`re/anno.py` | 按函数定界反汇编 / 列边界 / 给 rip 常量加字符串注释 |
| `re/gfusb.asm` | 全量反汇编（139,940 行） |
| `re/cmds2.py` | 从调用点提取命令表（15.4 那张表就是它出的） |
| `probe_frame.py`、`sweep.py`、`sweep2.py`、`sweep3.py`、`iso.py`、`tlswrap.py` | 真机发包探测（帧格式、命令扫描、单发隔离、TLS 套壳） |
| `re/NOTES.md` | 帧格式与命令空间速查 |

设备处于干净状态：`libfprint` 库已还原为原厂版本（md5 `ee7cd5e967b5cb8cf1be18aa6d0b23b3`），临时 polkit 规则已删除，`fprintd-list` 仍为 `No devices available`。

### 15.11 摄像头（同一批硬件缺件的结论）

前摄 8MP 为 SK 海力士 **HI846**（i2c `HYV0846:00`），后摄 13MP 为三星 **S5K3L6**，均直连 Intel **IPU6**（MIPI，非 UVC，`lsusb` 里没有摄像头）。内核自带的 `hi846.ko` 只有 OF 别名、没有 `acpi:HYV0846`，永远不会绑定；`/dev/video0` 只是 isys 的空壳节点，只报 Bayer 格式，`fuser` 证明没有进程真占用——所谓"被占用"是应用层拿不到可用格式后的误报。deepin 源里 `ipu6`/`icamerasrc`/`libcamhal` 零结果。**结论：同样属移植级，不建议投入。**

### 15.12 固件镜像的真实格式：22 字节头（2026-12-21 新发现）

`gfusb.dll` 里的 `GF_ST411SEC_APP_12609` 并不是裸字符串，而是一段**带长度前缀的镜像头**：

```
15 | 47 46 5f 53 54 34 31 31 53 45 43 5f 41 50 50 5f 31 32 36 30 39 | 00 00 02 20 | 09 c3 03 08
 ^  0x15 = 21，即 "GF_ST411SEC_APP_12609" 的长度                        ^ SP=0x20020000  ^ RESET=0x0803C309
```

即 `u8 长度 + 版本串` 共 22 字节，紧跟 Cortex-M 标准向量表。

- 位置：1.1.126.13 的 `gfusb.dll` @ `0x93d80`；1.1.126.15 的 @ `0x95370`
- 同一 dll 内共 **19 份副本**，全部带同样的头
- 头后 246,258 字节 md5 = `31b7c6d46644a12c990268426c181961`，与 `cand_95386_3c1f2.bin` 逐字节一致
- 同一 dll 还含 `GF_HC460SEC_APP_12609`（SP=0x20016ac0、RESET=0x0006ad01），说明一个驱动按 PID 分发两种芯片的固件

**结论：此前一直用于写入的 246,258 字节镜像是"去掉 22 字节头"的，整体偏移。**

### 15.13 bootloader 不验 HMAC（实测推翻旧假设）

用"无头"镜像经 `0xf0` 写入 `0..0x1F000`、`0xf4` CRC 自洽通过后，`0xa2` 软复位：

- 设备重新枚举后**不再回到 IAP**（`0xa8` 不再返回 `MILAN_ST411SEC_IAP_12602`）
- 而是卡在 `usb 3-3: new full-speed USB device number N` → `device descriptor read/64, error -110`

说明 bootloader **判定这段内容有效并执行了跳转**，不校验 PSK/HMAC。此前"卡在 HMAC/PSK"的假设在这一步被推翻，真正卡住的是**镜像格式错位**。

### 15.14 镜像缺 279 字节，RESET 落点在区外

- `cand_95386_3c1f2.bin` = 246,258 字节（0x3C1F2）
- `RESET = 0x0803C309`，以 0x08000000 为基址 → flash 偏移 **0x3C309 = 246,537**
- 落点比 cand 末尾多 **279 字节**
- 另一份 `GF_ST411SEC_APP_12609.bin` 正好 **246,537** 字节，CRC32 `0x6eb94141`

**即用于写入的镜像是残缺的，尾部 279 字节缺失，RESET 指向镜像之外。**

### 15.15 "APP 区 = 0x1F000" 的判断需要撤回

`0xf0 WRITE_FIRMWARE` 在 `0x1F000` 之后四种块长全部异常（256B 回 OK 但内容错、1024B 回 OK 但校验失败、2048B 直接被拒、4096B 把 USB 写崩），当时据此判定"APP 区只有 124KB"。

但 `RESET` 落点在 246,537，比 0x1F000 多 119,561 字节，**APP 区不可能只有 124KB**。更合理的解释是：`0xf0` 只适用于前段，后半段应走别的通道（`0x90 UPLOAD_CONFIG_MCU` 或尚未识别的命令），用错命令才出现"回 OK 但内容错"。此条待设备恢复后重验。

### 15.16 设备现状与恢复路径

**现状**：MCU 卡在错位代码里，USB 只拉得起 D+、不响应 SETUP。

```
usb 3-3: new full-speed USB device number 87 using xhci_hcd
usb 3-3: device descriptor read/64, error -110
usb 3-3: device not accepting address 87, error -71
```

**软件层已穷尽，全部无效**：端口 `usb3-port3/disable` 反复置 1/0、内核自动 `attempt power cycle`、xHCI 控制器 `0000:00:14.0` unbind/bind、整机彻底断电重启、`usbcore.old_scheme_first=Y` 配合 `initial_descriptor_timeout=10000`、上电瞬间微秒级轮询总线抢 IAP 窗口。

**根因**：VBUS 每次恢复，MCU 重新上电都会再跳一次同一段坏代码，停不在 IAP。

**唯一可行路径**：拆机接入 SWD（ST-Link）擦除 flash 或重写正确镜像。指纹模块位于侧边电源键位置，需寻找 `SWDIO / SWCLK / BOOT0` 测试点。

**教训**：改写固件前应先用小范围（如 4KB）验证能否正常跳转，确认可用后再全量写入。本次全量擦写覆盖掉了唯一可恢复的状态。

### 15.17 USB 层抓包、PCI 级断电重启与卡死根因坐实（2026-12-21 补测）

设备卡死后用 `usbmon`（`/sys/kernel/debug/usb/usbmon/3u`）抓 Bus 3 的 URB，配合端口 `disable/0` 与 xHCI 控制器 PCI 层 `remove/rescan` 做了两轮实测。

**一、USB 事务层实况**

抓包只捕获到地址 0 上的枚举尝试，且 URB 被取消、零字节返回：

```
ffff8a258e611a80 C Ci:3:000:0 -2 0
ffff8a258e611a80 S Ci:3:000:0 s 80 06 0100 0000 0040 64
```

`s 80 06 0100 0000 0040 64` = `GET_DESCRIPTOR(DEVICE)`，请求 64 字节；`-2` = `-ENOENT`，即 URB 被取消，`Ci` 行没有任何 `= xx` 数据段。**设备在地址 0 上连设备描述符都不返回。**

dmesg 里两种错误交替出现，把设备状态分成了两层：

- `device descriptor read/64, error -110` — 控制传输完全无响应（超时）
- `device not accepting address N, error -71` — `-EPROTO`，设备 ACK 了 SETUP 却对 `SET_ADDRESS` 回 STALL

**结论**：USB 物理层（D+ 1.5k 上拉、SIE 能 ACK SETUP）仍在工作，固件侧完全不处理标准请求。这不是"线断了"，是 CPU 跑飞。

**二、PCI 层 remove/rescan：让端口 VBUS 真正断一次电**

此前只试过 `xhci_hcd` 驱动层 `unbind/bind`，这次直接拔 PCI 设备：

```bash
echo 1 > /sys/bus/pci/devices/0000:00:14.0/remove
sleep 6
echo 1 > /sys/bus/pci/rescan
```

结果：

- xHCI 重新 probe 成功，HID `12d1:10b8`（键盘/触控板/手写笔）与蓝牙 `8087:0026` 全部恢复
- 指纹设备**确实重新上电枚举了一次**，设备号从 114 重置为 **3**
- 但仍然立刻失败：`new full-speed USB device number 3` → `Timeout while waiting for setup device command` → `Device not responding to setup address` → `error -71`

**三、连续 8 次断电重启：无启动失败计数**

在同一会话内做 8 轮 `remove/rescan`，每轮等待 5 秒后检查 `lsusb | grep 27c6`：

```
第 1...8 次：末条均为 usb 3-3: new full-speed USB device number 3
收尾 lsusb：无 27c6:5105
```

**8 次全部失败，`27c6:5105` 一次都没出现过。** 说明 bootloader **没有"连续启动失败 N 次就停在 IAP"的计数器**，或者它的跳转发生得比 USB 枚举还快，根本不给主机留窗口。这一条同时证伪了"多关几次机也许能回来"的猜测。

**四、卡死根因坐实：写进去的镜像只有一半**

把三个数字对齐就能看清：

| 项 | 值 |
|---|---|
| 实际写入范围 | `0x00000 .. 0x1F000` = 126,976 字节（124 KB） |
| 镜像头里的 RESET 向量 | `0x0803C309` → flash 偏移 **0x3C309 = 246,537** |
| 完整镜像长度 | 246,537 字节（`GF_ST411SEC_APP_12609.bin`） |

**RESET 落在 0x3C309，而只写到 0x1F000。** 跳转目标是一段从未写入的空白 flash，读出 `0xFFFFFFFF`，Thumb 解码为未定义指令，立刻 HardFault。

这也解释了当时那个"反常"现象：`0xf4 CHECK_FIRMWARE(0, 0x1f000)` 返回通过。**它只校验了前 124 KB，而那 124 KB 确实是自洽的**。CRC 对得上不代表镜像完整。

**所以真正的问题不是"22 字节头错位"，而是"只写了前一半"。** 头部格式（15.12）和缺 279 字节（15.14）是两个独立缺陷，但直接致死的是这一个：镜像不完整。

**五、恢复时必须满足的条件**

1. 必须写满 **246,537 字节**（`0x00000..0x3C309`），不是 124 KB
2. 后半段（`0x1F000` 之后）不能用 `0xf0`，需另找通道（`0x90 UPLOAD_CONFIG_MCU` 或未识别命令）
3. 写入前先用 4 KB 试跳验证，通过后再全量
4. 当前设备已无法进入 IAP，上述写入只能在**恢复 IAP 之后**执行

**六、当前唯一可行路径**

拆机接 SWD（ST-Link V2）擦除 flash 或直接写入完整镜像。指纹模块在侧边电源键位置，需定位 `SWDIO / SWCLK / BOOT0 / GND / 3V3` 测试点。

**至此 host 侧软件手段已穷尽**：端口 disable/rewake、xHCI unbind/bind、PCI remove/rescan（含 8 次连续）、ACPI `_PS3`、整机冷启动、`old_scheme_first`、微秒级抢 IAP 窗口，全部无效。根因是镜像不完整导致每次上电必跳空白区，任何"重启类"操作只会重复这一流程。

### 15.18 GPIO / EC / 芯片文档三路探查与 SWD 刷写环境准备（2026-12-21）

设备卡死后，从"主机能否控制 MCU 复位/供电"和"芯片有无强制下载入口"两个方向各做了一轮排查，结论均为否定，同时把硬件刷写环境备齐。

**一、PCH GPIO：指纹不在公开线里**

`gpiochip0` 为 Intel PCH 控制器（`platform/INT34C5:00`，360 条线）。全量枚举已占用的只有 4 条：

```
 gpio-23  ( |avdd        ) out lo
 gpio-144 ( |avdd        ) out lo
 gpio-268 ( |privacy-led ) out lo
 gpio-357 ( |privacy-led ) out lo
```

`avdd` 与 `privacy-led` 都是摄像头用途，另有一整套 `INT3472:00`~`INT3472:0c`（13 个相机电源/复位控制器）。**没有一条线连到指纹的 RESET / BOOT0。**

**二、EC：能读 RAM，不能安全操作 GPIO**

`ec_sys` 加载成功，`/sys/kernel/debug/ec/ec0/io` 可读，256 字节 RAM 已完整 dump（0xB0 附近可见 "LION" 电池标识与电压/温度字段）。但 `ec_sys` **只暴露 RAM，不暴露 EC 的 GPIO 控制通道**；华为 EC 的寄存器映射无公开文档。盲写 EC RAM 存在整机变砖风险，**判定为不可动**。

**三、芯片文档：ST411SEC 无公开资料**

Goodix 官网开放的 DFU 文档全部属于 GR551x / GR533x 等 BLE 芯片。`ST411SEC` 作为安全 MCU 没有对外 datasheet，**拿不到"强制下载模式"的引脚定义与进入时序**。没有文档就无法构造软件侧的 DFU 触发。

**三条路均否定，软件侧确认到顶。**

**四、MCU 型号推断（从镜像头反推）**

- `SP = 0x20020000` → RAM 128 KB
- `RESET = 0x0803C309` → flash 至少 256 KB（偏移 0x3C309 已超 256KB 边界）

符合 **STM32F4 系**（如 F405/F407 量级）的特征。据此选定 `target/stm32f4x.cfg` 作为刷写配置。

**五、刷写环境（已就绪）**

| 主机 | 工具 | 状态 |
|---|---|---|
| 笔记本 Qin-PC（deepin） | openocd 0.12.0、st-flash 1.8.0 | 已装，`stm32f4x.cfg` / `stlink.cfg` 均在 |
| 主力机（Windows） | pyocd 0.47.0 | 已装，仅用于连通性探测 |

注意：pyocd 内置 STM32F4 target 只有 F412/F429/F439，**不含 F405/F407**，`cortex_m` 通用 target 无 flash 算法，因此**擦写走笔记本的 openocd，Windows 侧只做探测**。

**六、镜像与脚本**

- `/root/fp-build/fw/GF_ST411SEC_APP_12609.bin` = **246,537 字节**，MD5 `efb7cff7e5c4c159d30c75d117928c8e`（已同步至主力机 `%TEMP%\fpfix\`）
- `/tmp/fp_swd.cfg`：`interface/stlink.cfg` + `hla_swd` + `reset_config srst_only srst_nogate connect_assert_srst` + `target/stm32f4x.cfg` + `adapter speed 480`
- `flash_fp.sh`：init → reset halt → `flash write_image erase` @ `0x08000000` → verify → reset run
- `detect_fp.bat`：Windows 侧 `pyocd list` + `status` + `read32 0x08000000`，用于确认接线

**七、拆机参考**

iFixit《Huawei MateBook E 2022 SSD Upgrade》给出完整开壳路径：微波加热 iOpener 30 秒 → 加热底边 90 秒 → iSclack 开口 → 撬片沿四周切胶 → 抬屏（右侧，注意排线）→ 拆 2 颗 PH1 卸排线支架 → 拆 46 颗银色 PH1 + 4 颗黑色 PH1 → 取下中框。指纹模组位于左侧边框内侧，需再拆一层。

**下一步卡点**：SWD 测试点（`SWDIO / SWCLK / GND / 3V3`，可能还有 `NRST`）的具体位置需拆到模组级才能确认，公开资料没有 MateBook E 该模组的测试点图。
