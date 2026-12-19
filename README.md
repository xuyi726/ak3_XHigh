<div align="center">

# GKI KernelSU SUSFS

**Automated GKI Kernel Builds | SukiSU-Nova / BakaSU / FinaSU + SUSFS Integration**

[![Release](https://img.shields.io/github/v/release/LingLuo17/AnyKernel3?label=Release&style=flat-square&logo=github&logoColor=white&color=2ea44f)](https://github.com/LingLuo17/AnyKernel3/releases)
[![Coolapk](https://img.shields.io/badge/Follow-Coolapk-3DDC84?style=flat-square&logo=android&logoColor=white)](http://www.coolapk.com/u/38407386)
[<img src="https://img.shields.io/badge/Join-QQ%20Group-blue?style=flat-square&logo=github&logoColor=white">](https://qm.qq.com/q/PZIFvlcbqU)
[![SukiSU-Nova](https://img.shields.io/badge/SukiSU_Nova-Supported-5AA300?style=flat-square)](https://git.nya.shirkneko.top:20003/shirkneko/SukiSU)
[![BakaSU](https://img.shields.io/badge/BakaSU-Supported-5AA300?style=flat-square)](https://bakasu.org/)
[![FinaSU](https://img.shields.io/badge/FinaSU-Supported-5AA300?style=flat-square)](https://github.com/LyraVoid/FinaSU)
[![SUSFS](https://img.shields.io/badge/SUSFS-Integrated-E67E22?style=flat-square)](https://gitlab.com/simonpunk/susfs4ksu)

**English** | [简体中文](#chinese)

</div>

## Introduction

Built upon [AnyKernel3](https://github.com/osm0sis/AnyKernel3), this repository uses GitHub Actions to automatically compile Android GKI kernels. It integrates multiple KernelSU variants and SUSFS kernel-level spoofing solutions Add practical patches such as ZRAM and BBG.

- The build workflows are adapted from [zzh20188/GKI_KernelSU_SUSFS](https://github.com/zzh20188/GKI_KernelSU_SUSFS) and [Wild Kernels](https://github.com/WildKernels/GKI_KernelSU_SUSFS)
- 6.12.69 GKI 工作流（[`fastbuild_6.12.69_gki.yml`](.github/workflows/fastbuild_6.12.69_gki.yml)）：拉取 `cctv18/android_gki_kernel_common` 内核源码与 `cctv18/oneplus_sm8650_toolchain`（LLVM/Clang 19 + Rust）工具链快速构建
- 6.6 米系快速构建工作流（[`fastbuild_6.6.118_mi.yml`](.github/workflows/fastbuild_6.6.118_mi.yml)）：拉取 AOSP `android15-6.6` 内核源码与 LLVM/Clang 18 工具链，默认 6.6.118、可选 6.6.144，支持内置 DTB、hybrid UFS 与原厂环境对齐；6.6.118 的内核后缀填版本号之后的部分，6.6.144 的内核后缀填完整 uname（例如 `6.6.144-xxxx`，不再自动拼接 `6.6.144-`）
- Flashing rule: ***It can be flashed as long as the kernel version matches.***

## Supported Kernel Versions

| Android | Kernel Version | Manual Workflow |
|:---:|:---:|:---:|
| 12 | 5.10 | `kernel-a12-5-10.yml` |
| 13 | 5.15 | `kernel-a13-5-15.yml` |
| 14 | 6.1 | `kernel-a14-6-1.yml` |
| 15 | 6.6 | `kernel-a15-6-6.yml` |
| Custom | Any | `kernel-custom.yml` |

## Features

| Feature | Description |
|:---|:---|
|  KernelSU Variants | Supports SukiSU-Nova / BakaSU / FinaSU variants, selectable at build time |
|  Build Channel | Release: latest **stable** upstream Release (tag commit + same-version manager), falls back to the newest official default-branch build when the upstream only ships pre-releases; Latest: pins the default-branch HEAD and picks the newest manager build matching that version, and pins the selected build's commit instead when no build matches HEAD |
|  SUSFS | Kernel-level hiding working with KSU to complete environment spoofing |
|  ZRAM LZ4 | ZRAM Compression Algorithm Patch |
|  BBG (Baseband Guard) | BBG patch to protect the baseband partitions from accidental wipe |
|  Network enhancement | Optional network stack upgrade: BBRv3 backport where available (defaults to BBR v1 otherwise), full IPSet types up to 65534 sets, fq/fq_codel/cake qdisc, connmark, IPv6 NAT/masquerade, TTL/HopLimit match, WireGuard, CIFS |
|  KPM | Optional KPM feature / build-time patching |
|  Re-Kernel | Optional Re-Kernel driver integration |
|  CVE-2026-43499 | Optional automatic application of the rtmutex fix |
|  Droidspaces | Optional container support with NTSync kernel compatibility patch |

## 🚀 Usage

1. **Fork this repository** (or use it directly)
2. Go to the **Actions** page and pick the workflow for your kernel version
3. Click **Run workflow** and fill in the parameters as needed:
   - `android_version` / `kernel_version` / `sub_level` / `os_patch_level`
   - `ksu_variant`: KernelSU variant (SukiSU-Nova / BakaSU / FinaSU)
   - `build_channel`: build channel
     - `正式 (Release)`: manager APK taken from the latest **stable** upstream Release (`prerelease=false`) and the kernel pinned to that release tag commit, so manager and kernel come from the same source tree; when the upstream only ships rc/pre-releases (e.g. BakaSU), the newest official default-branch build is used and pinned instead
     - `最新 (HEAD)`: BakaSU / FinaSU pick the newest official `build-manager.yml` CI build and pin the kernel to that build's commit so kernel and manager come from the same source tree. For SukiSU-Nova, sources come from the official Forgejo host (`git.nya.shirkneko.top:20003/shirkneko/SukiSU`, `builtin` for SUSFS builds) and manager APKs (both stable releases and the rolling `manager-ci` release) are published at `codeberg.org/zako_nya/SukiSU`, pinned to the commit recorded in that Release; if unreachable, the channel falls back to the newest stable Release
     - Both channels print the selected channel, pinned commit and manager version in the logs and the run summary
     - No token is needed for SukiSU-Nova manager downloads: the rolling `manager-ci` Release on Codeberg is public. The former cnb.cool mirror (`cnb.cool/sukisu-nova/Release`) has been frozen by its host, so `CNB_TOKEN` is no longer read
   - Feature switches: `enable_susfs`, `use_zram`, `use_bbg`, `use_net_enhance`, `use_kpm`, etc.
4. Once the build finishes, download the **Artifacts** from the run page:
   - `AnyKernel3.zip` — flashable zip (recommended; flash via custom Recovery or KSU)
   - `boot.img` / `boot-gz.img` / `boot-lz4.img` — boot images for each compression format

> 💡 Artifacts are uploaded as Actions Artifacts by default and are not auto-published as Releases. Failed runs additionally upload build logs (`Build-Logs`) and patch conflict records (`Rejects`) for troubleshooting.

## 🔧 Custom Commit Configuration

The [`config/config`](config/config) file lets you pin specific commits for SUSFS and SukiSU-Nova.

**What is a commit?**

A commit is a hash string representing the state of a repository at a certain point in time. For example, setting SukiSU-Nova to `4b8644515fe6d87a109129e590ccd9d33a855dca` means the kernel will be built with the SukiSU-Nova version from January 30.

**Why pin a commit?**

- Roll back to a stable version when upstream updates introduce bugs or compatibility issues
- Manually specify a compatible version when SUSFS and SukiSU-Nova are out of sync and the build fails

**How to get a commit hash?**

- SUSFS: [susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu) (GitLab → Repository → Commits)
- SukiSU-Nova: [SukiSU-Nova](https://git.nya.shirkneko.top:20003/shirkneko/SukiSU/commits/branch/main)（官方源码提交历史；管理器发行物见 [codeberg.org/zako_nya/SukiSU](https://codeberg.org/zako_nya/SukiSU/releases)）

## 🛠️ Recommended After Installation
### 🔧 Xposed Modules
| Module | Description |
|:---:|:---|
| **FuseFixer** | [Unicode zero-width character fix module](https://github.com/5ec1cff/FuseFixer) |

## 🙏 Acknowledgments

- [osm0sis/AnyKernel3](https://github.com/osm0sis/AnyKernel3)
- [zzh20188/GKI_KernelSU_SUSFS](https://github.com/zzh20188/GKI_KernelSU_SUSFS) / [WildKernels/GKI_KernelSU_SUSFS](https://github.com/WildKernels/GKI_KernelSU_SUSFS) / [LingLuo17/Anykernel3](https://github.com/LingLuo17/Anykernel3)
- [SukiSU-Nova](https://git.nya.shirkneko.top:20003/shirkneko/SukiSU) / [BakaSU](https://bakasu.org/) / [FinaSU](https://github.com/LyraVoid/FinaSU)
- [SUSFS](https://gitlab.com/simonpunk/susfs4ksu)
- [cctv18/oppo_oplus_realme_sm8850](https://github.com/cctv18/oppo_oplus_realme_sm8850)

<div align="center">

## ⚠️ Disclaimer

</div>

- Flashing this kernel will not void your warranty, but there is always a risk of bricking your device. Please make sure to:
- 💾 Back up your data
- 🧠 Understand the risks before proceeding

- Please make sure to back up the original boot image of this system in advance.

- If flashing AnyKernel3 causes your device to enter an infinite boot loop or fail to boot, enter BootLoader and flash the original boot image back.

- I take no responsibility for any issues caused by flashing this kernel.

<div align="center">
  
# **🚨 Proceed at your own risk!**

</div>

---

<div align="center">

<a id="chinese"></a>
