# GKI KernelSU-Next + SUSFS 2.3 · 通用安卓内核编译

给**通用安卓设备**（GKI 内核可刷机设备）一键编译 **KernelSU-Next（dev）+ 最新 SUSFS** 的 GitHub Actions 仓库。

> SUSFS 版本跟随 KernelSU-Next `dev` 分支，每次构建都取该分支最新提交，版本号写进产物名
> （`AnyKernel3-GKI-KSUN-SUSFS-KernelSU-Next_dev-<sha>-SUSFS-v2.4.0-android16-6.12.zip`）。
> 当前实测：KSN `dev@448405a1`，SUSFS ABI `v2.4.0`，LKM `2.3.0-gki`。

- **内核源码**：AOSP `aosp-mirror/kernel_common` 官方 GKI 通用树（5.10 / 5.15 / 6.1 / 6.6 / 6.12 均有内置配置）
- **Root**：KernelSU-Next `dev` 分支（**内置 SUSFS**，源码在 `KernelSU-Next/kernel/susfs/`；版本号由 `susfs_core.h` / `susfs_abi.h` 探测后写进日志与产物名）
- **SUSFS 形态**：SUSFS 是 **LKM**（`susfs_guard_lkm.ko`），随内核一同编译，刷机后 `ksud insmod` 加载；
  LKM 编译失败只会降级（不打包 .ko），不会丢弃已编好的内核
- **产物**：AnyKernel3 可刷入 zip（Image + dtbo + susfs_guard_lkm.ko + 说明）+ 原始 Image + .ko
- **启动兼容**：默认放宽 vendor 模块的符号版本校验（`ALLOW_VERSION_MISMATCH=true`），避免通用 GKI 内核刷入后因 KMI 不匹配卡机 / bootloop；可用 workflow 输入 `allow_version_mismatch` 关闭，详见 [docs/bootloop-fix.md](docs/bootloop-fix.md)
- **适配**：新增设备 = 复制一份 `config/*.env`，改 `KERNEL_SOURCE` / `KERNEL_CONFIG` / `KERNEL_IMAGE_NAME` 即可（含非 GKI 厂商树模板，见 [docs/device-adaptation.md](docs/device-adaptation.md)）

## 快速开始

1. Fork 本仓库（或直接在你自己的仓库里启用 Actions）。
2. `Actions → Build Kernel → Run workflow`：
   - **Config file to build**：选 `config/android15-6.6.env`（默认）或你的 Android 版本对应文件
   - **ksu_ref**：留空 = 自动（≥5.10 用 `dev`，<5.10 用 `legacy`）
   - **susfs**：`true`（默认）会编译并打包 `susfs_guard_lkm.ko`
   - **publish_release**：勾选后自动发布 GitHub Release
   - **susfs_pin_mode**：`latest`（默认，见下节）
3. 构建完成后下载 `AnyKernel3-*.zip`。

> 本地构建：`bash scripts/config.sh && bash scripts/toolchain.sh && bash scripts/source.sh && bash scripts/kernelsu.sh && bash scripts/build.sh all && bash scripts/package.sh all`（需要 Linux + bash 4+；磁盘预留 ≥ 40G）。

## 内置配置（GKI）

| 配置文件 | Android | Linux | kernel_common 分支 | 备注 |
| --- | --- | --- | --- | --- |
| `config/android13-5.10.env` | 13 | 5.10 | `android13-5.10` | 老设备 / GSI |
| `config/android13-5.15.env` | 13 | 5.15 | `android13-5.15` | |
| `config/android14-6.1.env` | 14 | 6.1 | `android14-6.1` | Pixel 6/7/8 系 |
| `config/android15-6.6.env` | 15 | 6.6 | `android15-6.6` | **默认** |
| `config/android16-6.12.env` | 16 | 6.12 | `android16-6.12` | 最新 |

所有配置共用同一套构建脚本；改配置不需要改脚本。

## SUSFS 版本策略（`KSU_SUSFS_MODE`）

SUSFS 不是外挂补丁，而是 KernelSU-Next `dev` 分支里的 `kernel/susfs/` 源码
（LKM 形态）。所以"用最新 SUSFS"等价于"钉住 `dev` 的最新提交"——但 `dev`
一周动好几次，它的代码跟随维护者手上的 GKI 小版本，偶尔会跳到我们这棵树编不过的位置。

`KSU_SUSFS_MODE`（也叫 `susfs_pin_mode`）三档：

| 模式 | 行为 | 什么时候用 |
| --- | --- | --- |
| `latest`（默认） | 取 `dev` 最新；若它的 `kernel/susfs/` 在**当前内核树**编不过，往旧提交逐级回退，直到找到能编的。都不会编就保留原 ref，交由 LKM 环节报告 | 日常用，既要新又要能出活 |
| `compat` | 只接受"能编"的提交；一个都没有时**禁用 LKM**，只出内核 | 内核树明显落后于 KSN dev |
| `pin` | 完全按 `KSU_REF`，不探测 | 要完全可复现 |

回退窗口由 `SUSFS_MAX_TRIES`（默认 6）控制，约等于 dev 三周的提交量。

判据是**编译**而不是 `patch --dry-run`：这里没有补丁可打，源码就在树里。
探测用的是已经编好的 `out/`，每个候选只多花一次 ~130 个 LKM 目标文件的编译，
不是重编内核；探针与真实 LKM 构建共用 `susfs.sh` 里的同一份编译参数
（`susfs_extra_cflags()`），避免"探针过了、真编不过"。

结果写进三处：job summary 的 `SUSFS pin` 行、`KSU_COMMIT`、产物名里的
`KernelSU-Next_dev-<sha>-SUSFS-<abi>`；`SUSFS_PIN_SOURCE` 记录是 `newest`
（第一个就成）还是 `walked-back`（回退过）。

## 刷入与启用 SUSFS

**刷内核（AnyKernel3 zip）**

-  recovery：直接刷 `AnyKernel3-*.zip`；或
-  KernelFlasher：把 zip 拷到手机内部存储，App 内选择刷入（自动 repack 你机型的 stock boot）；
-  设备需处于"可接受第三方 GKI 内核"状态：已解锁 BL、boot 分区可写。

**SUSFS 默认不自动加载（opt-in）**：刷机包把 `susfs_guard_lkm.ko` 和 `susfs-load.sh`
暂存到 `/data/adb/ksu/`，**不安装开机自启钩子**。先手动加载确认稳定，再决定是否开机自启：

```bash
adb shell su -c "sh /data/adb/ksu/susfs-load.sh"       # 手动加载一次
adb shell su -c "ls -l /proc/susfs_kstat"              # 有输出且设备不重启 = 成功
adb shell su -c "sh /data/adb/ksu/susfs-load.sh --install"  # 稳定后再装开机自启（可选）
```

> **为什么默认不自启**：LKM 在 insmod 时会直接 hook 内核。若内核与设备 vendor 的 KMI
> 不匹配（如 6.12/Android 16 内核刷到 6.6/Android 15 设备），加载瞬间即可 kernel panic
> → bootloop，且 `service.d` 是启动后期才跑，来不及补救。务必刷**与设备 Android 版本匹配**
> 的内核包。万一 bootloop，进 recovery 删除 `/data/adb/service.d/susfs-autoload.sh` 即可恢复。

> 必须用 `ksud insmod`，不能用普通 `insmod`：这版 LKM 导入约 124 个内核符号，
> 其中很多未导出，加载时要由 ksud 按设备 `/proc/kallsyms` 做符号绝对化；
> 普通 insmod 会留下 0 地址导致模块 `refusing to load`。

**排查加载失败**（zip 内含诊断脚本，已装到 `/data/adb/ksu/susfs-load.sh`）：

```bash
adb shell su -c 'sh /data/adb/ksu/susfs-load.sh --status'  # 版本/vermagic/ksud 诊断
adb shell su -c 'sh /data/adb/ksu/susfs-load.sh'           # 立即加载并打印错误
adb shell su -c 'dmesg | grep -i susfs | tail -30'
```

常见原因与逐项排查见 [`docs/susfs-load-failure.md`](docs/susfs-load-failure.md)。
最常见的一条：**ksud 版本过旧**——内核用 `dev@86be765e` 的 LKM，需要同期版本的
KernelSU-Next Manager/ksud 才能完成符号绝对化；升级 Manager 后重试即可。

## 关键实现说明（为什么这么做）

- **为什么要 `dev` 分支**：新版 SUSFS 只存在于 KernelSU-Next `dev`（现代树）。`legacy` 分支是给 <5.10 老内核的，没有新版 SUSFS。仓库会对 `ksu_ref` 做存在性校验——KernelSU 系 `setup.sh` 遇到无效 ref 会**静默回落到默认分支**，不校验就会得到没有 SUSFS 的内核。
- **`CONFIG_KALLSYMS_ALL=y`**：SUSFS LKM 用 kallsyms 自行重定位未导出符号，缺这一项 `ksud insmod` 会失败。默认自动开启（`FORCE_KALLSYMS_ALL=true`）。
- **KSN dev 的 Kconfig 依赖 `KPROBES && EXT4_FS`**：defconfig 阶段自动补上。
- **`REMOVE_PROTECTED_EXPORTS=true`**：Android 14+ GKI 树里的 `android/abi_gki_protected_exports_*` 会让改动过的内核加载不了厂商模块（WiFi/音频）；自用刷机不需要 GKI ABI 校验，故默认删除。
- **`-dirty` 清理**：KSN 安装器改过内核文件后 kbuild 会追加 `-dirty`，默认去掉，版本字符串干净。

## 排错备忘（实测踩过的坑）

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `libbpf.c:NNNN: error: assigning to 'char *' from 'const char *'` → `kernel build failed` | 宿主工具 `resolve_btfids` 用 AOSP clang 编，AOSP clang 把这条升级成 error | 已由 `scripts/toolchain.sh` 的 `HOSTCFLAGS=-Wno-error ...` 处理；目标内核告警策略不受影响 |
| 日志里 `ccache smoke test failed` | `CCACHE_HARDLINK` 只接受布尔值，`"false"` 会让 ccache 直接拒绝启动 | 统一用 `CCACHE_NOHARDLINK=true` |
| 内核版本串没有 `-KSUN-SUSFS` 后缀 | 环境变量 `LOCALVERSION` 会覆盖 defconfig 里的 `CONFIG_LOCALVERSION` | `config.sh` 用 `NAME_SUFFIX` 只做产物命名，不再导出 `LOCALVERSION` |
| `Install build dependencies` 报 `exit code 100` | runner 侧 apt 镜像抖动 / dpkg 半配置 | 已内置 4 次重试 + `dpkg --configure -a` + 清锁 |
| SUSFS 版本显示为空 | KSN dev 把版本宏从 `susfs.h` 迁到 `susfs_core.h` / `susfs_abi.h` | 已改为双路径探测 |
| `/bin/sh: 1: Syntax error: Unterminated quoted string` → `scripts/basic/fixdep` | 把 `HOSTCFLAGS="a b"` 塞进 `$args` 字符串：`$args` 是不加引号展开的，引号在词分割时就没了，make 的子命令缺右引号 | `HOSTCFLAGS` 走独立数组元素（`make_env_args` → `HOST_ARGS`），绝不写进 `$args` |
| `gzip: stdin: unexpected end of file` / `tar: Unexpected EOF` | clang 预编译包（~200MB）下载被截断，`fetch` 原来只检查"非空" | `fetch` 现在对档做完整性校验（`gzip -t` 等）并重下 3 次；解压本身也会重试 |

## 目录结构

```
├── config.env                  # 默认 profile 指针
├── config/*.env                 # 每个内核版本一个 profile（复制即新增设备）
├── scripts/
│   ├── config.sh                # 加载 profile + workflow 覆盖 + 校验
│   ├── source.sh                # 浅克隆 kernel_common
│   ├── toolchain.sh             # AOSP clang（已验证组合 r547379）
│   ├── kernelsu.sh              # 安装 KernelSU-Next（ref 校验 + 落盘校验）
│   ├── boot-compat.sh           # 放宽 vendor 模块符号版本校验（修通用 GKI 卡机）
│   ├── build.sh                 # defconfig + make + modules_prepare
│   ├── susfs.sh                 # 编译 susfs_guard_lkm.ko（编译参数唯一来源）
│   ├── pick_susfs_commit.py     # 逐级回退，选第一个"能在本树编过"的 KSN 提交
│   └── package.sh               # AnyKernel3 打包 + .ko 入 zip
├── anykernel/susfs-load.sh     # 设备端 SUSFS 加载/自启脚本
├── patches/                     # 额外内核补丁放这里（NN_*.patch 会被自动应用）
├── docs/device-adaptation.md    # 新设备/新内核适配指南
└── docs/bootloop-fix.md         # 通用 GKI 刷入卡机/bootloop 的原因与修复
```

## 致谢与参考

- [KernelSU-Next](https://github.com/KernelSU-Next/KernelSU-Next)（SUSFS 内置）
- [xiaoleGun/KernelSU_Action](https://github.com/xiaoleGun/KernelSU_Action)（通用构建框架参考）
- [simonpunk/susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu)（SUSFS 上游）
- [AnyKernel3](https://github.com/osm0sis/AnyKernel3)
