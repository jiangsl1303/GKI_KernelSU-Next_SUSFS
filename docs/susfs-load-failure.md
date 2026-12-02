# SUSFS 加载失败排查（能开机，但 SUSFS 没生效）

## 结论先行

**内核和 SUSFS 模块的构建完全正常**。5 个版本的 CI 全部 `success`，`Pin SUSFS commit`
取到 `dev` 最新提交 `86be765e`（SUSFS v2.3.0 / LKM `2.3.0-gki`），
`Building SUSFS LKM` 步骤产出 `susfs_guard_lkm.ko`（`SUSFS_BUILD_OK: true`），
BTF 生成成功（`BTFIDS vmlinux`、`BTF [M] susfs_guard_lkm.ko`），
所有 AnyKernel3 包内都含该 `.ko`，且它的 vermagic
`6.6.111-KSUN-SUSFS-ge148935a1d48 SMP preempt mod_unload modversions aarch64`
与内核 Image 逐字节一致。

所以问题不在编译，在**设备端运行时加载**。

## 根因：这版 SUSFS LKM 必须由匹配版本的 ksud 做「符号绝对化」

KernelSU-Next `dev@86be765e` 的 SUSFS 是一个**强符号依赖的 LKM**：
它从内核导入约 124 个符号，其中很多是**未导出的**（`saved_boot_config`、`init_mm`、
`__set_fixmap`、`copy_to_kernel_nofault`、`task_work_add`、`param_ops_*` ……）。

模块镜像里这些符号是 `SHN_UNDEF`（地址为 0），必须在 `init_module()` 之前由加载器
按**当前设备 `/proc/kallsyms`** 逐个改写成 `SHN_ABS` + 真实内核地址——这一步叫
**absolutization**。官方 `imports_guard.c` 明确写道：

> `ksud insmod` 和配套的 `susfs_insmod` 会做这个改写；普通 `insmod` 会留下 8/95
> 未解析符号。若地址仍为 0，`susfs_imports_guard()` 直接返回 `-EINVAL` 拒绝加载：
> "this image was not absolutized before init_module(). Load it with `ksud insmod`
> or the bundled `susfs_insmod`"。

因此失败链路是：

```
刷机成功 → 能开机（vendor 模块 KMI 修复生效）
        → SUSFS 需要额外一步 insmod
        → 若 ksud 版本过旧（不支持 absolutization）或用的是普通 insmod
        → susfs_imports_guard 拒绝加载 → /proc/susfs_kstat 不存在 → "SUSFS 打入失败"
```

次要因素：旧版刷机脚本只把 `.ko` 拷到 `/data/adb/ksu/`，**没有安装开机自动加载**，
而 `susfs-load.sh --install` 又把钩子写到 `/data/adb/ksu/susfs-autoload.sh`——
该目录是 KernelSU 数据目录，**不会被当脚本执行**（标准是 `service.d` /
`post-fs-data.d`）。所以即使刷完机，SUSFS 也不会自己加载。

## 本次修复（3 处）

1. `anykernel/susfs-load.sh`
   - 重写为「诊断 + 加载 + 自启」三合一，强制用 `ksud insmod`。
   - `--status` 打印内核版本、ksud 版本、模块 vermagic 与匹配性、`/proc/kallsyms`
     可读性、钩子状态。
   - 加载失败时自动抓 `dmesg | grep susfs|vermagic|disagree|unknown symbol|absolutiz`。
   - `--install` 把自启钩子写到标准目录 `/data/adb/service.d/`，并清理旧错误路径。
2. `scripts/package.sh`
   - 刷机时**直接安装** `service.d/susfs-autoload.sh`（用 `ksud insmod`），
     并把诊断脚本放到 `/data/adb/ksu/susfs-load.sh`。刷完重启即自动加载。
3. `scripts/susfs.sh`
   - 构建期新增 vermagic 断言：KO 与内核 `utsrelease.h` 不一致时告警
     （标记 `SUSFS_VERMAGIC_MATCH=false`），杜绝「编译过了但永远加载不了」的静默故障。

## 设备上验证（按顺序）

```bash
adb shell su -c 'sh /data/adb/ksu/susfs-load.sh --status'
adb shell su -c 'sh /data/adb/ksu/susfs-load.sh'          # 立即加载并诊断
adb shell su -c 'ls -l /proc/susfs_kstat'                  # 存在即成功
adb shell su -c 'dmesg | grep -i susfs | tail -30'         # 失败原因在这里
```

看 `--status` 里的关键行：

- `vermagic match : NO` → 刷错了内核版本包（Android/内核版本不匹配）。
- `ksud : NOT FOUND` → 没装 KernelSU-Next Manager，先装。
- `ksud` 存在但加载报 `not absolutized` / `unknown symbol` → **ksud 版本过旧**，
  升级 KernelSU-Next Manager 到与 `dev@86be765e` 同期的版本后重试。
- `vermagic match : YES` 且 `ksud insmod` 无报错但无 `/proc/susfs_kstat` →
  抓 `dmesg | grep -iE 'susfs|refusing|lsm_hook|perm hook'`，通常是
  `sus_path: perm hook failed ... refusing to load`（BTF 偏移解析失败），
  需要内核 `CONFIG_DEBUG_INFO_BTF=y`（本构建已开启）。

## 自动加载（新包已内置）

新刷机包在 recovery 阶段就装好 `/data/adb/service.d/susfs-autoload.sh`，
重启后由 KernelSU 在 late-start 执行 `ksud insmod`。若你用的是旧包，可手动装：

```bash
adb shell su -c 'cp /sdcard/susfs-load.sh /data/adb/ksu/susfs-load.sh'
adb shell su -c 'sh /data/adb/ksu/susfs-load.sh --install'
```
