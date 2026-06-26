#!/usr/bin/env bash
#===============================================================================
# build-local.sh — 本地编译 Bun for OHOS aarch64
#
# 基于当前环境检测到的路径自动配置编译参数。
# 参考 harmonybrew/homebrew-core 的 bun.rb 公式逻辑适配本地环境。
#
# 用法:
#   ./scripts/ohos/build-local.sh                    # 完整编译
#   ./scripts/ohos/build-local.sh --configure-only   # 仅生成 build.ninja
#
# 环境变量（可覆盖自动检测）:
#   BUN_REPO_DIR         Bun 源码目录 (默认当前目录)
#   BUN_BOOTSTRAP        Bootstrap bun 路径 (默认 ~/.bun/bun)
#   WEBKIT_CACHE_DIR     WebKit 缓存目录 (默认 ~/.bun/build-cache)
#   LLVM_PREFIX          LLVM 21 路径 (自动检测)
#   OHOS_SDK_ROOT        OHOS SDK 路径 (自动检测)
#   OHOS_SYSROOT         OHOS sysroot 路径 (自动检测)
#   ICU_PREFIX           ICU 路径 (默认使用 WebKit 缓存中的 ICU)
#   SKIP_BUN_INSTALL     跳过 bun install (默认 false)
#   NINJA_JOBS           ninja 并行数 (默认 nproc)
#===============================================================================

set -euo pipefail

# ─── 路径配置 ────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
BUN="${BUN:-/storage/Users/currentUser/.bun/bun}"
WEBKIT_CACHE_DIR="${WEBKIT_CACHE_DIR:-/storage/Users/currentUser/.bun/build-cache}"

# 自动检测 LLVM 21
LLVM_PREFIX="${LLVM_PREFIX:-}"
if [ -z "$LLVM_PREFIX" ]; then
  for p in /storage/Users/currentUser/usr/local/llvm-21* /opt/llvm-21* /usr/local/llvm-21*; do
    if [ -f "$p/bin/clang" ]; then
      LLVM_PREFIX="$p"
      break
    fi
  done
fi

# 自动检测 OHOS SDK
OHOS_SDK_ROOT="${OHOS_SDK_ROOT:-}"
if [ -z "$OHOS_SDK_ROOT" ]; then
  for p in /storage/Users/currentUser/.harmonybrew/opt/ohos-sdk /opt/ohos-sdk ~/ohos-sdk ~/setup-ohos-sdk; do
    if [ -d "$p/native/sysroot" ]; then
      OHOS_SDK_ROOT="$p"
      break
    fi
  done
fi
OHOS_SYSROOT="${OHOS_SYSROOT:-${OHOS_SDK_ROOT}/native/sysroot}"

# WebKit 版本来自源码
WEBKIT_VERSION=$(grep "WEBKIT_VERSION" "$REPO_DIR/scripts/build/deps/webkit.ts" | sed 's/.*"\([a-f0-9]\{40\}\)".*/\1/')
WEBKIT_HASH16="${WEBKIT_VERSION:0:16}"

NINJA_JOBS="${NINJA_JOBS:-$(nproc 2>/dev/null || echo 4)}"

# ─── 色彩 ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; }

# ─── 阶段1: 环境检查 ──────────────────────────────────────────────────────
phase_check() {
  info "=== 阶段1: 环境检查 ==="
  local fail=0

  # Bootstrap bun
  if [ ! -x "$BUN" ]; then
    err "bootstrap bun 不存在: $BUN"
    fail=1
  else
    ok "bootstrap bun: $($BUN --version 2>/dev/null)"
  fi

  # LLVM
  if [ -z "$LLVM_PREFIX" ] || [ ! -f "$LLVM_PREFIX/bin/clang" ]; then
    err "LLVM 21 未找到"
    fail=1
  else
    ok "LLVM: $LLVM_PREFIX"
    ok "clang: $($LLVM_PREFIX/bin/clang --version 2>&1 | head -1)"
  fi

  # OHOS SDK
  if [ ! -d "$OHOS_SYSROOT" ]; then
    err "OHOS sysroot 未找到: $OHOS_SYSROOT"
    fail=1
  else
    ok "OHOS SDK: $OHOS_SDK_ROOT"
    ok "sysroot: $OHOS_SYSROOT"
  fi

  # binary-sign-tool
  if ! command -v binary-sign-tool &>/dev/null; then
    err "binary-sign-tool 不在 PATH 中"
    fail=1
  else
    ok "binary-sign-tool: $(command -v binary-sign-tool)"
  fi

  # Rust
  if ! command -v rustc &>/dev/null; then
    err "rustc 不在 PATH 中"
    fail=1
  else
    ok "rustc: $(rustc --version 2>&1)"
  fi

  if [ ! -d "$(rustc --print sysroot 2>/dev/null)/lib/rustlib/src/rust/library" ]; then
    warn "rust-src 未安装（-Zbuild-std 需要）"
  else
    ok "rust-src: 已安装"
  fi

  # 构建工具
  for cmd in cmake ninja node python3 gperf; do
    if ! command -v "$cmd" &>/dev/null; then
      err "缺少: $cmd"
      fail=1
    fi
  done
  ok "cmake: $(cmake --version 2>&1 | head -1 | awk '{print $3}')"
  ok "ninja: $(ninja --version 2>&1)"
  ok "node: $(node --version 2>&1)"

  # ICU libs
  for lib in libicudata.a libicui18n.a libicuuc.a; do
    if [ ! -f "$WEBKIT_CACHE_DIR/webkit-${WEBKIT_HASH16}-arm64/lib/$lib" ] && \
       [ ! -f "$WEBKIT_CACHE_DIR/webkit-${WEBKIT_HASH16}-arm64-lto/lib/$lib" ]; then
      warn "ICU $lib 未在缓存中找到，可能需要下载 WebKit"
    fi
  done

  if [ "$fail" -ne 0 ]; then
    err "环境检查失败，退出"
    exit 1
  fi
  ok "环境检查通过"
}

# ─── 阶段2: 准备 WebKit 缓存 ────────────────────────────────────────────
phase_webkit() {
  info "=== 阶段2: 准备 WebKit 缓存 ==="

  # 计算构建系统期望的 WebKit 缓存路径
  # 构建系统使用: webkit-<hash16><osKey><archKey><suffix>
  # OHOS 下: osKey="" (无匹配), archKey="-arm64", suffix="" (无 -lto 等)
  local expected_dir="webkit-${WEBKIT_HASH16}-arm64"
  local expected_path="$WEBKIT_CACHE_DIR/$expected_dir"

  # 先检查完全匹配
  if [ -f "$expected_path/.identity" ]; then
    ok "WebKit 缓存命中: $expected_dir"
    return
  fi

  # 查找已有缓存（允许不同版本）
  local existing=""
  for d in "$WEBKIT_CACHE_DIR"/webkit-*-arm64/; do
    if [ -f "$d/.identity" ]; then
      existing="$d"
      break
    fi
  done

  if [ -n "$existing" ]; then
    local existing_ver
    existing_ver=$(cat "$existing/.identity" 2>/dev/null | head -1)
    warn "WebKit 版本不匹配"
    warn "  期望: $WEBKIT_VERSION (${WEBKIT_HASH16})"
    warn "  缓存: $existing_ver"
    warn ""
    warn "正在创建符号链接: $expected_dir → $(basename "$existing")"
    warn "注意: 版本不匹配可能导致 ABI 不兼容。如果编译失败，请获取正确的 WebKit。"
    ln -sfn "$(realpath "$existing")" "$expected_path"
    ok "WebKit 缓存已适配"
  else
    warn "未找到任何 WebKit 缓存"
    warn "尝试从预构建下载..."
    # 构建系统会自动处理下载
  fi
}

# ─── 阶段3: 准备 ICU 布局 ──────────────────────────────────────────────
phase_icu() {
  info "=== 阶段3: 准备 ICU 布局 ==="

  local webkit_dir="$WEBKIT_CACHE_DIR/webkit-${WEBKIT_HASH16}-arm64"
  if [ ! -d "$webkit_dir" ]; then
    # 尝试查找实际路径（可能通过符号链接）
    webkit_dir=$(readlink -f "$webkit_dir" 2>/dev/null || echo "$webkit_dir")
  fi

  if [ ! -d "$webkit_dir" ]; then
    warn "WebKit 缓存不可用，跳过 ICU 布局"
    return
  fi

  local icu_target="$REPO_DIR/build/ohos-icu/target"
  local icu_host="$REPO_DIR/build/ohos-icu/host"

  # target: ICU 头文件和静态库
  if [ ! -d "$icu_target" ]; then
    mkdir -p "$icu_target/include"
    mkdir -p "$icu_target/lib"

    if [ -d "$webkit_dir/include/unicode" ]; then
      ln -sfn "$(realpath "$webkit_dir/include/unicode")" "$icu_target/include/unicode"
      ok "ICU target headers: $webkit_dir/include/unicode"
    fi

    for lib in libicudata.a libicui18n.a libicuuc.a; do
      if [ -f "$webkit_dir/lib/$lib" ]; then
        ln -sfn "$(realpath "$webkit_dir/lib/$lib")" "$icu_target/lib/$lib"
      fi
    done
    ok "ICU target libs: $webkit_dir/lib"
  else
    ok "ICU target 布局已存在"
  fi

  # host: ICU 工具 (genrb, genccode 等)
  if [ ! -d "$icu_host" ]; then
    mkdir -p "$icu_host/bin"

    # 查找系统上可用的 ICU 工具
    for tool in genrb genccode gencmn pkgdata; do
      local found
      found=$(command -v "$tool" 2>/dev/null || true)
      if [ -n "$found" ]; then
        ln -sfn "$found" "$icu_host/bin/$tool"
      fi
    done
    ok "ICU host tools: 已扫描 PATH"
  else
    ok "ICU host 布局已存在"
  fi
}

# ─── 阶段4: 准备 Clang 签名包装器 ───────────────────────────────────────
phase_clang_sign() {
  info "=== 阶段4: 准备 Clang 签名包装器 ==="

  local bin_dir="$REPO_DIR/.bin"
  mkdir -p "$bin_dir"

  local clang_path="$LLVM_PREFIX/bin/clang"
  local clangxx_path="$LLVM_PREFIX/bin/clang++"
  local sign_tool
  sign_tool=$(command -v binary-sign-tool 2>/dev/null || echo "/storage/Users/currentUser/.harmonybrew/opt/ohos-sdk/bin/binary-sign-tool")

  # strip → llvm-strip
  if [ ! -f "$bin_dir/strip" ]; then
    ln -sfn "$LLVM_PREFIX/bin/llvm-strip" "$bin_dir/strip"
  fi

  # cc → clang-sign
  if [ ! -f "$bin_dir/clang-sign" ]; then
    cat > "$bin_dir/clang-sign" <<-'CLANG_SCRIPT'
#!/bin/sh
set -e
clang_path="CLANG_PATH_PLACEHOLDER"
sign_tool="SIGN_TOOL_PLACEHOLDER"
orig_out=""
has_link=1
prev=""
for arg in "$@"; do
  [ "$prev" = "-o" ] && orig_out="$arg"
  prev="$arg"
  case "$arg" in -c|-E|-S|-M|-MM) has_link=0 ;; esac
done
if [ "$has_link" = "1" ] && [ -n "$orig_out" ]; then
  tmpout="${orig_out}.tmp.$$"
  filtered=""
  skip_next=0
  for arg in "$@"; do
    if [ "$skip_next" = "1" ]; then
      filtered="$filtered -o $tmpout"
      skip_next=0
    elif [ "$arg" = "-o" ]; then
      skip_next=1
    else
      filtered="$filtered $arg"
    fi
  done
  [ "$skip_next" = "1" ] && filtered="$filtered -o $tmpout"
  eval "$clang_path $filtered"
  rc=$?
  [ $rc -ne 0 ] && rm -f "$tmpout" && exit $rc
  if [ -f "$tmpout" ]; then
    magic=$(od -An -N4 -tx1 "$tmpout" 2>/dev/null | tr -d ' \n')
    if [ "$magic" = "7f454c46" ]; then
      has_codesign=$(readelf -S "$tmpout" 2>/dev/null | grep -c codesign || true)
      if [ "$has_codesign" = "0" ]; then
        signed="${tmpout}.signed"
        if "$sign_tool" sign -selfSign 1 -inFile "$tmpout" -outFile "$signed" >/dev/null 2>&1; then
          chmod +x "$signed"
          mv -f "$signed" "$orig_out"
          rm -f "$tmpout"
        else
          mv -f "$tmpout" "$orig_out"
        fi
      else
        mv -f "$tmpout" "$orig_out"
      fi
    else
      mv -f "$tmpout" "$orig_out"
    fi
  fi
else
  exec "$clang_path" "$@"
fi
exit 0
CLANG_SCRIPT
    sed -i "s|CLANG_PATH_PLACEHOLDER|$clang_path|g; s|SIGN_TOOL_PLACEHOLDER|$sign_tool|g" "$bin_dir/clang-sign"
    chmod 0755 "$bin_dir/clang-sign"
  fi

  if [ ! -f "$bin_dir/clang++-sign" ]; then
    sed 's|/clang"|/clang++"|g' "$bin_dir/clang-sign" > "$bin_dir/clang++-sign"
    chmod 0755 "$bin_dir/clang++-sign"
  fi

  if [ ! -f "$bin_dir/cc" ]; then
    ln -sfn clang-sign "$bin_dir/cc"
    ln -sfn clang++-sign "$bin_dir/c++"
  fi

  # 创建 ohos-cross-libs 布局（libcxx/libcxxabi/libunwind 头文件和库）
  local cross_libs="$REPO_DIR/build/ohos-cross-libs"
  if [ ! -d "$cross_libs" ]; then
    mkdir -p "$cross_libs/libcxx/include"
    mkdir -p "$cross_libs/libcxxabi/include"
    mkdir -p "$cross_libs/libunwind/include"
    mkdir -p "$cross_libs/libcxx/lib"
    mkdir -p "$cross_libs/libcxxabi/lib"
    mkdir -p "$cross_libs/libunwind/lib"

    # Headers: llvm-21 自带 aarch64-linux-ohos libc++ 头文件
    if [ -d "$LLVM_PREFIX/include/aarch64-linux-ohos/c++/v1" ]; then
      ln -sfn "$(realpath "$LLVM_PREFIX/include/aarch64-linux-ohos/c++/v1")" "$cross_libs/libcxx/include/v1"
      ln -sfn "$(realpath "$LLVM_PREFIX/include/aarch64-linux-ohos/c++/v1")" "$cross_libs/libcxxabi/include"
      ok "libc++ headers: $LLVM_PREFIX/include/aarch64-linux-ohos/c++/v1"
    fi

    # Libs: llvm-21 自带 OHOS 静态库
    if [ -d "$LLVM_PREFIX/lib/aarch64-linux-ohos" ]; then
      for f in "$LLVM_PREFIX/lib/aarch64-linux-ohos/"*.a; do
        name=$(basename "$f")
        for d in libcxx libcxxabi libunwind; do
          ln -sfn "$(realpath "$f")" "$cross_libs/$d/lib/$name"
        done
      done
      ok "cross libs: $LLVM_PREFIX/lib/aarch64-linux-ohos"
    fi
  else
    ok "ohos-cross-libs 已存在"
  fi

  ok "Clang 签名包装器已就绪"
}

# ─── 阶段5: bun install ─────────────────────────────────────────────────
phase_bun_install() {
  info "=== 阶段5: bun install ==="

  if [ "${SKIP_BUN_INSTALL:-false}" = "true" ]; then
    ok "已跳过 bun install"
    return
  fi

  cd "$REPO_DIR"
  # 检查是否需要重新 install
  if [ -d "node_modules" ] && [ -f "bun.lock" ]; then
    ok "node_modules 已存在，跳过 bun install"
    return
  fi

  $BUN install --ignore-scripts
  ok "bun install 完成"
}

# ─── 阶段6: 编译 ─────────────────────────────────────────────────────────
phase_build() {
  info "=== 阶段6: 编译 Bun ==="

  cd "$REPO_DIR"

    # 构建环境变量
  export CC="$REPO_DIR/.bin/cc"
  export CXX="$REPO_DIR/.bin/c++"
  export PATH="$REPO_DIR/.bin:$LLVM_PREFIX/bin:$PATH"

  # patch_ninja_file: 针对 OHOS 环境额外修改生成的 build.ninja
  # 因为 dep_host_cc 生成的 host ELF 需要签名，esbuild 二进制需通过 bun 运行
  patch_ninja_file() {
    local nf="$REPO_DIR/build/release/build.ninja"
    [ -f "$nf" ] || return 0

      # 使用 Python 做所有替换（避免 sed 多行问题）
    python3 << 'PYEOF' 2>/dev/null || true
import re
nf = "$REPO_DIR/build/release/build.ninja"
with open(nf, 'r') as f:
    c = f.read()
c = c.replace('  command = /storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang $flags -o $out $in',
              '  command = /storage/Users/currentUser/springsources/bun/.bin/clang-sign $flags -o $out $in')
c = c.replace('  command = cd $cwd && /storage/Users/currentUser/springsources/bun/node_modules/.bin/esbuild $args',
              '  command = cd $cwd && /storage/Users/currentUser/.bun/bun /storage/Users/currentUser/springsources/bun/node_modules/.bun/esbuild@0.21.5/node_modules/esbuild/lib/main.js $args')
c = c.replace('--env=CC=/storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang',
              '--env=CC=/storage/Users/currentUser/springsources/bun/.bin/clang-sign')
c = c.replace('--env=CXX=/storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang++',
              '--env=CXX=/storage/Users/currentUser/springsources/bun/.bin/clang++-sign')
c = c.replace(' -Zbuild-std=core,alloc,std,proc_macro,panic_abort', '')
c = c.replace('\x1f-Aambiguous_inline_attributes', '')
with open(nf, 'w') as f:
    f.write(c)
PYEOF

    # 4. 等 ninja 构建完成后，签名所有生成的 ELF 二进制（避免 cargo 编译 build-script 时的竞态）
    info "添加 post-build 签名步骤..."
    echo '#!/bin/sh
set -e
cd "$REPO_DIR/build/release"
find rust-target -type f -exec file {} \; 2>/dev/null | grep "ELF" | cut -d: -f1 | while read f; do
  if ! readelf -S "$f" 2>/dev/null | grep -q codesign; then
    binary-sign-tool sign -selfSign 1 -inFile "$f" -outFile "$f" 2>/dev/null && chmod 755 "$f" || true
  fi
done
for lib in lib lib64; do
  find . -path "*/$lib/*.so" -o -path "*/$lib/*.a" 2>/dev/null | while read f; do
    if file "$f" 2>/dev/null | grep -q ELF && ! readelf -S "$f" 2>/dev/null | grep -q codesign; then
      binary-sign-tool sign -selfSign 1 -inFile "$f" -outFile "$f" 2>/dev/null && chmod 755 "$f" || true
    fi
  done
done
echo "Post-build signing complete"
' > /tmp/sign-build-artifacts.sh
chmod +x ~/tmp/sign-build-artifacts.sh
  }
    f.write(c)
PYEOF
  }
  export OHOS_LLVM_PREFIX="$LLVM_PREFIX"
  export OHOS_BUN_SIGNING_LINKER="$REPO_DIR/.bin/clang++-sign"
  export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}"
  [ -n "$(command -v libxml2 2>/dev/null)" ] && LD_LIBRARY_PATH="$LD_LIBRARY_PATH:$(brew --prefix libxml2 2>/dev/null)/lib"
  [ -n "$(command -v zlib 2>/dev/null)" ] && LD_LIBRARY_PATH="$LD_LIBRARY_PATH:$(brew --prefix zlib 2>/dev/null)/lib"
  [ -d "/storage/Users/currentUser/.harmonybrew/opt/openssl@3/lib" ] && \
    LD_LIBRARY_PATH="$LD_LIBRARY_PATH:/storage/Users/currentUser/.harmonybrew/opt/openssl@3/lib"

  # CA bundle for cargo
  if [ -f "/storage/Users/currentUser/.harmonybrew/etc/ca-certificates/cert.pem" ]; then
    export SSL_CERT_FILE="/storage/Users/currentUser/.harmonybrew/etc/ca-certificates/cert.pem"
    export CURL_CA_BUNDLE="$SSL_CERT_FILE"
  fi

  info "CC: $CC → $(readlink -f "$CC" 2>/dev/null || echo "$CC")"
  info "CXX: $CXX → $(readlink -f "$CXX" 2>/dev/null || echo "$CXX")"
  info "OHOS_LLVM_PREFIX: $OHOS_LLVM_PREFIX"
  info "OHOS_SYSROOT: $OHOS_SYSROOT"
  info "NINJA_JOBS: $NINJA_JOBS"
  echo ""

  # 运行构建系统
  # --os=ohos 触发 OHOS 编译路径
  # --arch=aarch64 目标架构
  # --canary=off 正式版本
  local configure_only=""
  if [ "${1:-}" = "--configure-only" ]; then
    configure_only="--configure-only"
    info "仅配置，不编译"
  fi

  $BUN scripts/build.ts \
    --profile=release \
    --os=ohos \
    --arch=aarch64 \
    --canary=off \
    --ohos-sdk-root="$OHOS_SDK_ROOT" \
    --ohos-sysroot="$OHOS_SYSROOT" \
    -j"$NINJA_JOBS" \
    $configure_only 2>&1 | tee ~/tmp/bun-configure.log

  patch_ninja_file

  if [ -z "$configure_only" ]; then
    local binary="$REPO_DIR/build/release/bun"
    if [ -f "$binary" ]; then
      ok "编译成功"
      ls -lh "$binary"

      # 签名最终产物
      if ! readelf -S "$binary" 2>/dev/null | grep -q '\.codesign'; then
        info "签名编译产物..."
        local sign_tool
        sign_tool=$(command -v binary-sign-tool 2>/dev/null || echo "/storage/Users/currentUser/.harmonybrew/opt/ohos-sdk/bin/binary-sign-tool")
        local tmp_bin="${binary}.unsigned"
        mv "$binary" "$tmp_bin"
        $sign_tool sign -selfSign 1 -inFile "$tmp_bin" -outFile "$binary"
        chmod 0755 "$binary"
        rm -f "$tmp_bin"
        ok "产物已签名"
      else
        ok "产物已有 .codesign 签名"
      fi
    else
      warn "产物不在预期位置: $binary"
      warn "可能配置了不同的 build 目录或 --configure-only"
    fi
  fi
}

# ─── 帮助 ────────────────────────────────────────────────────────────────────
print_help() {
  echo "用法: $0 [--configure-only]"
  echo ""
  echo "  默认         环境检查 → 准备 → 编译 → 签名产物"
  echo "  --configure-only   仅生成 build.ninja，不运行 ninja"
  echo ""
  echo "关键环境变量:"
  echo "  BUN_BOOTSTRAP      Bootstrap bun 路径 (默认 $BUN)"
  echo "  LLVM_PREFIX        LLVM 路径 (自动检测)"
  echo "  OHOS_SDK_ROOT      OHOS SDK 路径 (自动检测)"
  echo "  SKIP_BUN_INSTALL   跳过 bun install (默认 false)"
  echo "  NINJA_JOBS         ninja 并行数 (默认 nproc)"
}

# ─── 主流程 ──────────────────────────────────────────────────────────────────
main() {
  local mode="${1:-full}"

  case "$mode" in
    --configure-only|-c)
      phase_check
      phase_webkit
      phase_icu
      phase_clang_sign
      phase_bun_install
      phase_build "--configure-only"
      ;;
    full|"")
      phase_check
      phase_webkit
      phase_icu
      phase_clang_sign
      phase_bun_install
      phase_build
      ;;
    --help|-h)
      print_help
      exit 0
      ;;
    *)
      err "未知参数: $mode"
      print_help
      exit 1
      ;;
  esac
}

main "$@"
