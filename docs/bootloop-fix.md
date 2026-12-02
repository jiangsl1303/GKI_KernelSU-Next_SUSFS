# 通用 GKI 内核刷入后卡机 / 无限重启：原因与修复

## 现象

构建能正常完成、AnyKernel3 zip 能刷入，但设备卡在开机动画或反复重启；同一套脚本构建的 OnePlus 厂商内核却没有问题。

## 根因

GKI 2.0 内核加载 vendor 模块（WiFi / 显示 / 触控 / 音频 / 指纹等）时会校验模块里每个符号的 **CRC 版本号**。校验失败的内核代码在 `kernel/module.c`（5.10/5.15）或 `kernel/module/version.c`（6.1/6.6/6.12）：

```c
bad_version:
    pr_warn("%s: disagrees about version of symbol %s\n", info->name, symname);
    return 0;   // 拒绝加载这个模块
```

- **厂商内核**（如 OnePlus 源码）：和设备的 vendor 模块用同一套 KMI 构建，CRC 天然匹配，模块正常加载 → 能开机。
- **通用 GKI 内核**（本项目，来自 `aosp-mirror/kernel_common`）：再加上 KernelSU-Next / SUSFS 改动后，KMI 符号集合与设备上 vendor 模块的不一致 → CRC 校验失败 → 关键 vendor 驱动加载不了 → **卡机 / bootloop**。

这是 WildKernels GKI 项目专门列出的 "Device Boot Fix"（Pzqqt 的 commit `2476d262`），也是它们仓库里 `allow_version_mismatch` 开关所做的事。

## 修复

本仓库新增 `scripts/boot-compat.sh`，在编译前把 `bad_version:` 分支的 `return 0;` 改成 `return 1;`：

- 模块仍会加载，内核仍会在 dmesg 打印 `disagrees about version of symbol ...`（保留诊断信息，不静默吞掉问题）；
- 幂等：重复运行不会二次修改；
- 可回滚：改动前备份为 `*.pre-bootcompat`，用 `bash scripts/boot-compat.sh revert` 还原；
- 可关闭：workflow 里把 `allow_version_mismatch` 设为 `false`，或配置里设 `ALLOW_VERSION_MISMATCH=false`，适用于 KMI 本来就匹配的设备。

构建流程在两个 workflow 的 "Apply kernel patches" 之后新增一步 "Apply boot compatibility fix"，job summary 会记录 `Boot compat` 行的状态（applied / already-applied / disabled / target-not-found）。

## 验证是否生效

刷入并成功开机后：

```bash
adb shell su -c "dmesg | grep -i 'disagrees about version'"
```

- 如果看到带 `disagrees about version of symbol ...` 的警告但**系统正常启动**，说明补丁生效：模块被强制加载了。
- 这些警告本身无害；它们只是告诉你 vendor 模块和内核的 KMI 不完全一致。

## 如果仍然卡机

boot-compat 解决的是最常见的一类（符号版本校验）。若仍无法启动，按概率继续排查：

1. **页大小不匹配**：设备是 16K page size 却刷了 4K 内核（或反之）会直接卡死。确认设备页大小，选对应 defconfig。WildKernels 用 `validate-page-size` action 处理这一类。
2. **GKI 版本不匹配**：设备内核是 5.10 却刷了 6.6 的通用 Image。用 `config/` 下与设备 Android 版本 / 内核版本一致的配置。
3. **dtbo 不匹配**：`NEED_DTBO=true` 时打包的 dtbo 必须来自本机型，否则触控 / 显示异常。
4. **ramdisk**：通用 Image 依赖设备原有 ramdisk；KernelFlasher 刷入时会自动 repack stock boot，不要手动抹掉 ramdisk。
5. **取 dmesg**：能进 recovery 时挂载系统分区看 `dmesg`，或开机时用 `adb logcat -b all` 抓最后一段日志，定位具体卡在哪一步。

## 参考

- WildKernels GKI: https://github.com/WildKernels/GKI_KernelSU_SUSFS
- Device Boot Fix 原始 commit: https://github.com/Anything-at-25-00/android_kernel_common_android12-5.10/commit/2476d262b597fe8af82cfb7aaf96676f51c6b4ed
- WildKernels bypass-kernel action: `.github/actions/bypass-kernel/action.yml`
