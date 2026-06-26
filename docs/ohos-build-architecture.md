# OHOS (HarmonyOS) Bun 原生编译架构

## 概述

Bun on OHOS 采用三层自底向上的编译体系，通过 Homebrew formula 管理依赖链：

```
bun-webkit (JSC静态库) ──→ bun (主formula, 编译bun源码)
bun-bootstrap (预编译bun) ──→ bun (提供bun命令执行scripts/build.ts)
```

---

## 第1层：bun-webkit — JSC/WTF/bmalloc 静态库

**公式**：`Formula/b/bun-webkit.rb`

从 [oven-sh/WebKit](https://github.com/oven-sh/WebKit) 指定 commit (`6d586e293f`) 交叉编译出 Bun 所需的三个静态库。

### 依赖

| 依赖 | 用途 |
|------|------|
| `llvm@21` | OHOS 交叉编译器 clang/lld |
| `cmake`, `ninja` | 构建系统 |
| `gperf`, `perl`, `ruby`, `python@3.14` | WebKit 代码生成工具 |
| `ohos-sdk` | OHOS sysroot, 头文件 |
| `icu4c@78` | ICU 库 (libicudata.a 等) |
| `libxml2`, `zlib` | lld 运行时依赖 (需注入 LD_LIBRARY_PATH) |

### 编译流程

1. **cmake 配置**
   ```
   cmake -G Ninja \
     -DCMAKE_BUILD_TYPE=Release \
     -DCMAKE_C_COMPILER=llvm@21/bin/clang \
     -DCMAKE_CXX_COMPILER=llvm@21/bin/clang++ \
     -DCMAKE_C_FLAGS="--target=aarch64-linux-ohos --sysroot=<ohos-sdk>/native/sysroot -D__MUSL__ -mbranch-protection=none -mno-outline-atomics" \
     -DCMAKE_CXX_FLAGS="--target=aarch64-linux-ohos --sysroot=<ohos-sdk>/native/sysroot -D__MUSL__ -nostdinc++ -I<llvm@21>/include/aarch64-linux-ohos/c++/v1 -std=gnu++23" \
     -DCMAKE_EXE_LINKER_FLAGS="-L<llvm@21>/lib/aarch64-linux-ohos -Wl,--code-sign" \
     -DPORT=JSCOnly \
     -DENABLE_STATIC_JSC=ON \
     -DUSE_THIN_ARCHIVES=OFF \
     -DENABLE_FTL_JIT=ON \
     -DUSE_BUN_JSC_ADDITIONS=ON \
     -DUSE_BUN_EVENT_LOOP=ON \
     -DENABLE_BUN_SKIP_FAILING_ASSERTIONS=ON \
     -DALLOW_LINE_AND_COLUMN_NUMBER_IN_BUILTINS=ON \
     -DENABLE_REMOTE_INSPECTOR=ON \
     -DCMAKE_SYSTEM_NAME=Linux \
     -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
     -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
     -DCMAKE_FIND_ROOT_PATH=<ohos-sdk>/native/sysroot;<icu4c@78> \
     -DICU_ROOT=<icu4c@78>
   ```

2. **编译**
   ```
   ninja -j<N> JavaScriptCore WTF bmalloc
   ```

3. **产物**
   - `lib/libJavaScriptCore.a`、`lib/libWTF.a`、`lib/libbmalloc.a`
   - `include/webkit/`：头文件（JavaScriptCore、WTF、bmalloc）+ `cmakeconfig.h`
   - JSC runtime headers 从 `Source/JavaScriptCore/` + `build/JavaScriptCore/DerivedSources/` 平铺到 `include/webkit/JavaScriptCore/`
   - WTF platform 子目录从 `Source/WTF/wtf/` 复制到 `include/webkit/wtf/`（排除 glib/）

### 关键点

- JSCOnly 模式，只编译 JavaScriptCore/WTF/bmalloc，不编译 WebCore 等
- `-Wl,--code-sign` 在链接时嵌入 `.codesign` section（LLD 特性）
- 产物仅被第3层(bun formula)消费，keg-only
- 版本必须与 Bun 源码中 `WEBKIT_VERSION` 对齐

---

## 第2层：bun-bootstrap — 自举用预编译 Bun

**公式**：`Formula/b/bun-bootstrap.rb`

提供一个已签名的预编译 bun 二进制，用于第3层中执行 `bun scripts/build.ts`。

### 依赖

| 依赖 | 用途 |
|------|------|
| `ohos-sdk` | binary-sign-tool (签名工具) |

### 安装流程

1. **下载**：从 GitHub Releases 下载 `bun-ohos-aarch64-1.4.0-a4cd4d2.tar.gz`
2. **去除 LLD 签名**：`llvm-objcopy --remove-section=.codesign bun`
3. **OHOS 签名**：`binary-sign-tool sign -selfSign 1 -inFile bun -outFile bun.signed`
4. **安装**：`bin/bun` → 符号链接指向签名的 `bun.signed`

### 关键点

- LLD 嵌入的 `.codesign` section 和 OHOS `binary-sign-tool` 签名是两个独立层次，后者是 OHOS 内核执行 ELF 的强制要求
- keg-only，不直接暴露给用户
- 版本与第3层同步

---

## 第3层：bun — 主公式

**公式**：`Formula/b/bun.rb`

从 Bun 源码编译出最终 `bun` 二进制。

### 依赖

| 依赖 | 用途 |
|------|------|
| `bun-bootstrap` | 提供 bun 命令执行 scripts/build.ts |
| `bun-webkit` | JSC/WTF/bmalloc 静态库 + 头文件 |
| `llvm@21` | 交叉编译器 clang/lld，libc++ 头文件 |
| `cmake`, `ninja` | WebKit 编译 (bun 构建内部触发) |
| `gperf`, `perl`, `ruby`, `python@3.14`, `node` | 代码生成/构建工具 |
| `ohos-sdk` | sysroot + binary-sign-tool (编译期和运行时) |
| `icu4c@78` | ICU 库 |
| `openssl@3` | cargo 链接 libssl/libcrypto |
| `rust-nightly` | aarch64-unknown-linux-ohos 工具链 (resource) |

### 编译流程

#### 阶段1：环境准备

1. **vendor patches**：复制 crate-type.patch (lolhtml)、ohos-qsort-r.patch (zstd) 到 `patches/` 目录
2. **platform 修复**: `inreplace scripts/build/config.ts`，让 `"openharmony"` 被当作 `"linux"` 处理
3. **WebKit 缓存预填充**
   - 在 `~/.bun/build-cache/webkit-<hash>-ohos-arm64/` 写 `.identity` 文件（版本标记）
   - 软链 `bun-webkit` 的 `libJavaScriptCore.a`、`libWTF.a`、`libbmalloc.a`
   - 软链 `bun-webkit` 的 include 头文件
   - 软链 `icu4c@78` 的 `libicudata.a`、`libicui18n.a`、`libicuuc.a`

4. **ICU 布局**
   - `build/ohos-icu/target/` 软链 icu4c@78 的 include 和 lib
   - `build/ohos-icu/host/bin/` 软链 ICU 工具 (genrb, genccode, gencmn, pkgdata)

5. **bun install**：在源码目录更新 lockfile

6. **Rust nightly 安装**
   - 解压 `rust-nightly-aarch64-unknown-linux-ohos` 到 `rust-nightly/`
   - 解压 `rust-src-nightly` 到同一目录
   - 用 `binary-sign-tool` 签名所有 ELF 文件

#### 阶段2：构建工具链包装

| 组件 | 实现 |
|------|------|
| **clang-sign** | shell 包装脚本：调 clang 链接 → 自动 `binary-sign-tool sign` + `chmod +x`；编译模式(-c/-E等)跳过 |
| **clang++-sign** | 同上，替换为 clang++ |
| **cc** | 软链 → clang-sign |
| **c++** | 软链 → clang++-sign |
| **strip** | 软链 → llvm-strip |
| **ohos-cross-libs** | `build/ohos-cross-libs/{libcxx,libcxxabi,libunwind}/{include,lib}` 软链 llvm@21 的头文件和静态库 |

#### 阶段3：环境变量

```
PATH:       <bun-bootstrap>/bin : <llvm@21>/bin : <rust-nightly>/bin : <buildpath>/.bin
CC:         <buildpath>/.bin/clang-sign
CXX:        <buildpath>/.bin/clang++-sign
CARGO_HOME: <rust-nightly>/cargo
RUSTUP_HOME: <rust-nightly>
RUSTUP_TOOLCHAIN: nightly-2026-05-06
OHOS_LLVM_PREFIX:  <llvm@21>
OHOS_WEBKIT_ROOT:  <bun-webkit>
OHOS_BUN_SIGNING_LINKER: <buildpath>/.bin/clang++-sign
LD_LIBRARY_PATH: <libxml2>/lib : <zlib>/lib : <openssl@3>/lib
SSL_CERT_FILE:  <HOMEBREW_PREFIX>/etc/ca-certificates/cert.pem
CURL_CA_BUNDLE: <HOMEBREW_PREFIX>/etc/ca-certificates/cert.pem
```

#### 阶段4：执行编译

```
bun scripts/build.ts \
  --profile=release \
  --os=ohos \
  --arch=aarch64 \
  --canary=off \
  --ohos-sdk-root=<ohos-sdk> \
  --ohos-sysroot=<ohos-sdk>/native/sysroot
```

- `--os=ohos` 触发 Bun 源码中的 OHOS 编译路径
- Rust 部分通过 `-Zbuild-std` 从源码构建标准库
- cc/cargo 链接产物自动经 `clang-sign` 签名
- 输出：`build/release/bun`（stripped, ~105MB）

#### 阶段5：签名与安装

```
binary-sign-tool sign -selfSign 1 -inFile bun -outFile bun
chmod 0755 bun
bin.install "bun"
```

---

## OHOS 签名机制

OHOS 内核要求所有可执行 ELF 必须经过签名，否则拒绝执行。签名分为两层：

### 第1层：LLD 嵌入签名 (`.codesign` section)

在链接时通过 `-Wl,--code-sign` 由 LLD 嵌入 `.codesign` section。此签名由第1层(bun-webkit)在编译 JSC 时使用。

### 第2层：`binary-sign-tool` 签名

由 OHOS SDK 提供的签名工具，在以下场景调用：

| 场景 | 第几层 |
|------|--------|
| rustc/cargo 自身 ELF | 第3层 |
| cargo build-script 产物 | 第3层 (通过 CC/CXX 包装器) |
| cc/cargo 链接的最终二进制 | 第3层 (通过 clang-sign) |
| bun 最终产物 | 第3层 |
| bun-bootstrap 预编译二进制 | 第2层 |

---

## 关键设计决策

1. **`-Zbuild-std`**：OHOS 是 Rust Tier 3 目标，无预编译标准库，必须从 rust-src 构建
2. **clang-sign 包装器**：确保所有 cc/cargo 链接产物自动获得签名，避免漏签导致运行时报 EACCES
3. **WebKit 缓存**：绕过 bun 构建脚本的 WebKit 下载步骤，直接注入预编译好的静态库
4. **icu4c 布局**：将 Homebrew 安装的 icu4c@78 伪装成 bun 构建脚本期望的 `build/ohos-icu/` 目录结构
5. **bun-bootstrap**：避免鸡生蛋问题，用一个已存在的 bun 来编译新版 bun
