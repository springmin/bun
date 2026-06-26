#!/usr/bin/env bash
#===============================================================================
# build-ohos-native.sh — OHOS aarch64 原生编译 Bun
#
# 从 oven-sh/WebKit 源码编译 WebKit，再用本地 WebKit 编译 bun。
# 产物: build/release/bun (完全静态链接, 0 个未定义符号)
#
# 前置条件:
#   - ohos-sdk (binary-sign-tool, sysroot)
#   - llvm@21 (交叉编译器)
#   - rust-nightly (aarch64-linux-ohos)
#   - cmake, ninja, node, perl, python3, ruby, gperf
#   - bun-bootstrap (~/.bun/bun)
#   - 网络 (克隆 oven-sh/WebKit)
#===============================================================================

set -euo pipefail

# ─── 色彩 ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; }

# ─── 路径 ─────────────────────────────────────────────────────────────────────
BUN_REPO="$(cd "$(dirname "$0")/../.." && pwd)"
BUN="${BUN:-/storage/Users/currentUser/.bun/bun}"
LLVM_PREFIX="/storage/Users/currentUser/usr/local/llvm-21.1.8"
OHOS_SDK="/storage/Users/currentUser/.harmonybrew/opt/ohos-sdk/"
SYSROOT="/storage/Users/currentUser/.harmonybrew/Cellar/ohos-sdk/26.0.0.18_1/native/sysroot"
WEBKIT_SRC="${WEBKIT_SRC:-/storage/Users/currentUser/springsources/WebKit}"
WEBKIT_COMMIT="cd821fecca0d39c8bac874c283d956868c7f0de0"
OUTDIR="$BUN_REPO/build/release"
ICU_SHIM="/storage/Users/currentUser/build-icu-target/lib/icu_shim.cpp.o"

export TMPDIR=/data/storage/el2/base/tmp
export SSL_CERT_FILE="/storage/Users/currentUser/.harmonybrew/etc/ca-certificates/cert.pem"
export CURL_CA_BUNDLE="$SSL_CERT_FILE"

# ─── 阶段1: 环境检查 ────────────────────────────────────────────────────────
phase_check() {
  info "=== 环境检查 ==="
  local fail=0
  for cmd in "$BUN" cmake ninja git perl; do
    command -v "$cmd" &>/dev/null || { err "缺少: $cmd"; fail=1; }
  done
  [ -f "$LLVM_PREFIX/bin/clang" ]   || { err "LLVM 未找到: $LLVM_PREFIX"; fail=1; }
  [ -d "$SYSROOT/usr/include" ]     || { err "sysroot 未找到: $SYSROOT"; fail=1; }
  command -v binary-sign-tool &>/dev/null || { err "binary-sign-tool 不在 PATH"; fail=1; }
  [ -f "$BUN" ]                     || { err "bootstrap bun 未找到: $BUN"; fail=1; }
  [ "$fail" = "0" ] || { err "环境检查失败"; exit 1; }
  ok "环境就绪"
}

# ─── 阶段2: 克隆 WebKit ─────────────────────────────────────────────────────
phase_webkit_clone() {
  info "=== 克隆 oven-sh/WebKit ==="
  if [ -d "$WEBKIT_SRC/.git" ]; then
    local current
    current=$(cd "$WEBKIT_SRC" && git rev-parse HEAD 2>/dev/null || true)
    if [ "$current" = "$WEBKIT_COMMIT" ]; then
      ok "WebKit 已是目标 commit ($WEBKIT_COMMIT)"
      return
    fi
    warn "WebKit 存在但不是目标 commit，重新克隆..."
    rm -rf "$WEBKIT_SRC"
  fi
  git clone --depth 1 https://github.com/oven-sh/WebKit.git "$WEBKIT_SRC"
  cd "$WEBKIT_SRC"
  git fetch --depth 1 origin "$WEBKIT_COMMIT"
  git checkout "$WEBKIT_COMMIT"
  # 修复 perl PATH 问题（OHOS 上 python subprocess 找不到 perl）
  sed -i 's|\["perl"|["/storage/Users/currentUser/.harmonybrew/bin/perl"|g' \
    Source/JavaScriptCore/inspector/scripts/generate-inspector-protocol-bindings.py
  ok "WebKit 已就绪 ($WEBKIT_COMMIT)"
}

# ─── 阶段3: 编译 ICU shim ────────────────────────────────────────────────────
phase_icu_shim() {
  info "=== 编译 ICU ABI 桥接层 ==="
  local shim_dir
  shim_dir=$(dirname "$ICU_SHIM")
  mkdir -p "$shim_dir"
  cat > "$shim_dir/icu_shim.cpp" << 'CPPEOF'
#include <condition_variable>
#include <new>
#include <mutex>
struct icu_condvar { void* _v[5]; };
extern "C" {
void _ZNSt18condition_variableC1Ev(icu_condvar* cv) {
    new (cv) std::__1::condition_variable();
}
void _ZNSt18condition_variableD1Ev(icu_condvar* cv) {
    reinterpret_cast<std::__1::condition_variable*>(cv)->~condition_variable();
}
void _ZNSt18condition_variable4waitERSt11unique_lockISt5mutexE(icu_condvar* cv, void* lock) {
    reinterpret_cast<std::__1::condition_variable*>(cv)->wait(
        *reinterpret_cast<std::__1::unique_lock<std::__1::mutex>*>(lock));
}
void _ZNSt18condition_variable10notify_allEv(icu_condvar* cv) {
    reinterpret_cast<std::__1::condition_variable*>(cv)->notify_all();
}
void _ZSt20__throw_system_errori(int err) {
    std::__1::__throw_system_error(err, "system error");
}
__thread void* _ZSt15__once_callable = nullptr;
__thread void (*_ZSt11__once_call)() = nullptr;
void __once_proxy() {}
long __timezone = 0;
}
CPPEOF
  $LLVM_PREFIX/bin/clang++ --target=aarch64-linux-ohos --sysroot="$SYSROOT" \
    -D__MUSL__ -fPIC -fno-emulated-tls -Oz \
    -nostdinc++ -I"$LLVM_PREFIX/include/aarch64-linux-ohos/c++/v1" \
    -c "$shim_dir/icu_shim.cpp" -o "$ICU_SHIM"
  ok "ICU shim 已编译"
}

# ─── 阶段4: 签名包装器 (clang-sign) ──────────────────────────────────────────
phase_clang_sign() {
  info "=== 创建 clang-sign 签名包装器 ==="
  local bin_dir="$BUN_REPO/.bin"
  mkdir -p "$bin_dir"
  local sign_tool
  sign_tool=$(command -v binary-sign-tool 2>/dev/null)
  cat > "$bin_dir/clang-sign" << 'CLANGSCRIPT'
#!/bin/sh
set -e
clang_path="/storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang"
sign_tool="/storage/Users/currentUser/.harmonybrew/bin/binary-sign-tool"
tmpdir="/data/storage/el2/base/tmp"
orig_out=""; has_link=1; prev=""
for arg in "$@"; do
  [ "$prev" = "-o" ] && orig_out="$arg"
  prev="$arg"
  case "$arg" in -c|-E|-S|-M|-MM) has_link=0 ;; esac
done
if [ "$has_link" = "1" ] && [ -n "$orig_out" ]; then
  tmpout="$tmpdir/ld.$$.out"; filtered=""; skip_next=0
  for arg in "$@"; do
    if [ "$skip_next" = "1" ]; then filtered="$filtered $tmpout"; skip_next=0
    elif [ "$arg" = "-o" ]; then skip_next=1
    else filtered="$filtered $arg"; fi
  done
  [ "$skip_next" = "1" ] && filtered="$filtered $tmpout"
  eval "$clang_path $filtered"; rc=$?
  [ $rc -ne 0 ] && rm -f "$tmpout" 2>/dev/null && exit $rc
  if [ -f "$tmpout" ]; then
    magic=$(od -An -N4 -tx1 "$tmpout" 2>/dev/null | tr -d ' \n')
    if [ "$magic" = "7f454c46" ]; then
      has_codesign=$(readelf -S "$tmpout" 2>/dev/null | grep -c codesign || true)
      if [ "$has_codesign" = "0" ]; then
        tgt="$tmpout.signed"
        "$sign_tool" sign -selfSign 1 -inFile "$tmpout" -outFile "$tgt" >/dev/null 2>&1 && {
          chmod +x "$tgt" 2>/dev/null || true
          cp -f "$tgt" "$orig_out"; rm -f "$tmpout" "$tgt" 2>/dev/null || true
        } || { cp -f "$tmpout" "$orig_out"; rm -f "$tmpout" 2>/dev/null || true; }
      else
        cp -f "$tmpout" "$orig_out"; rm -f "$tmpout" 2>/dev/null || true
      fi
    else
      cp -f "$tmpout" "$orig_out"; rm -f "$tmpout" 2>/dev/null || true
    fi
  fi
else
  exec "$clang_path" "$@"
fi
CLANGSCRIPT
  chmod 755 "$bin_dir/clang-sign"
  sed 's|/clang"|/clang++"|g' "$bin_dir/clang-sign" > "$bin_dir/clang++-sign"
  chmod 755 "$bin_dir/clang++-sign"
  ln -sf clang-sign "$bin_dir/cc" 2>/dev/null || true
  ln -sf clang++-sign "$bin_dir/c++" 2>/dev/null || true
  ln -sf "$LLVM_PREFIX/bin/llvm-strip" "$bin_dir/strip" 2>/dev/null || true
  ok "clang-sign 已就绪"
}

# ─── 阶段5: 构建配置 ───────────────────────────────────────────────────────
phase_configure() {
  info "=== 配置构建 ==="
  cd "$BUN_REPO"
  rm -rf build/release
  export CC="$BUN_REPO/.bin/cc"
  export CXX="$BUN_REPO/.bin/c++"
  export PATH="$BUN_REPO/.bin:$LLVM_PREFIX/bin:$PATH"
  export LD_LIBRARY_PATH="/storage/Users/currentUser/.harmonybrew/opt/openssl@3/lib"
  export BUN_WEBKIT_PATH="$WEBKIT_SRC"
  $BUN scripts/build.ts --configure-only --profile=release --os=ohos --arch=aarch64 \
    --canary=off --webkit=local \
    --ohos-sdk-root="$OHOS_SDK" \
    --ohos-sysroot="$SYSROOT" \
    -j1 2>&1 | tail -3
  ok "构建配置完成"
}

# ─── 阶段6: 补丁 build.ninja ──────────────────────────────────────────────
phase_patch_ninja() {
  info "=== 补丁 build.ninja ==="
  local nf="$OUTDIR/build.ninja"
  local lwk="$OUTDIR/deps/WebKit"
  python3 << PYEOF
nf = "$nf"
repo = "$BUN_REPO"
bun = "$BUN"
lwk = "$lwk"
shim = "$ICU_SHIM"
with open(nf, 'r') as f:
    c = f.read()
# dep_host_cc → clang-sign
c = c.replace('  command = $LLVM_PREFIX/bin/clang \$flags -o \$out \$in'.replace('\$LLVM_PREFIX', '$LLVM_PREFIX'),
              '  command = ' + repo + '/.bin/clang-sign \$flags -o \$out \$in')
# esbuild → bun build
c = c.replace('  command = cd \$cwd && ' + repo + '/node_modules/.bin/esbuild \$args',
              '  command = cd \$cwd && ' + bun + ' build \$args --target=bun --platform=bun --format=esm')
c = c.replace("--external:/bun:*", "--external /bun/*")
c = c.replace("'--define:process.env.NODE_ENV=\"production\"'", "'--define process.env.NODE_ENV=\"production\"'")
c = c.replace("--target=esnext ", "").replace("--platform=node ", "")
# cargo CC/CXX/LINKER → clang-sign
c = c.replace('--env=CC=/storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang', '--env=CC=' + repo + '/.bin/clang-sign')
c = c.replace('--env=CXX=/storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang++', '--env=CXX=' + repo + '/.bin/clang++-sign')
c = c.replace('--env=CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=/storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang++', '--env=CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=' + repo + '/.bin/clang++-sign')
# Remove -Zbuild-std
c = c.replace(' -Zbuild-std=core,alloc,std,proc_macro,panic_abort', '')
# Remove bad linker flags
c = c.replace('-Wl,--compress-debug-sections=zlib ', '')
c = c.replace(' -Wl,--gc-sections', '')
# WebKit target: skip jsc binary
c = c.replace('--target jsc', '--target WTF JavaScriptCore bmalloc')
# whole-archive with LOCAL WebKit + ICU shim, BEFORE @$out.rsp
old_link = '  command = /storage/Users/currentUser/.bun/bun /storage/Users/currentUser/springsources/bun/scripts/build/stream.ts link --console /storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang++ @$out.rsp \$ldflags -o \$out'
new_link = '  command = /storage/Users/currentUser/.bun/bun /storage/Users/currentUser/springsources/bun/scripts/build/stream.ts link --console /storage/Users/currentUser/usr/local/llvm-21.1.8/bin/clang++ -Wl,--whole-archive ' + lwk + '/lib/libWTF.a ' + lwk + '/lib/libJavaScriptCore.a ' + lwk + '/lib/libbmalloc.a -Wl,--no-whole-archive ' + shim + ' @$out.rsp \$ldflags -o \$out'
c = c.replace(old_link, new_link)
with open(nf, 'w') as f:
    f.write(c)
PYEOF
  ok "build.ninja 已补丁"
}

# ─── 阶段7: 编译 ─────────────────────────────────────────────────────────
phase_build() {
  info "=== 编译 (首次: cargo 可能因 Text file busy 失败, 自动重试) ==="
  cd "$BUN_REPO"
  export CC="$BUN_REPO/.bin/cc"
  export CXX="$BUN_REPO/.bin/c++"
  export PATH="$BUN_REPO/.bin:$LLVM_PREFIX/bin:$PATH"
  export LD_LIBRARY_PATH="/storage/Users/currentUser/.harmonybrew/opt/openssl@3/lib"
  export BUN_WEBKIT_PATH="$WEBKIT_SRC"
  # 尝试最多 3 次 (cargo build-script 偶发 Text file busy)
  for attempt in 1 2 3; do
    info "编译尝试 #$attempt"
    if ninja -C build/release -j1 bun 2>&1 | tee /data/storage/el2/base/tmp/build.log; then
      ok "编译成功!"
      return 0
    fi
    # 如果失败且是 Text file busy，sign 所有 build-script 并重试
    if grep -q "Text file busy\|Permission denied" /data/storage/el2/base/tmp/build.log; then
      warn "检测到 build-script 签名问题，修复后重试..."
      find build/release/rust-target -name "build-script-build" -type f 2>/dev/null | while read f; do
        if ! readelf -S "$f" 2>/dev/null | grep -q codesign; then
          T="/data/storage/el2/base/tmp/bs-$$-$(basename $f)"
          binary-sign-tool sign -selfSign 1 -inFile "$f" -outFile "$T" >/dev/null 2>&1 && cp -f "$T" "$f"
          chmod 755 "$f" 2>/dev/null || true; rm -f "$T" 2>/dev/null || true
        fi
      done
    else
      err "编译失败, 非签名问题"
      return 1
    fi
  done
  err "重试 3 次后仍失败"
  return 1
}

# ─── 阶段8: 签名 ─────────────────────────────────────────────────────────
phase_sign() {
  info "=== 签名最终产物 ==="
  local binary="$OUTDIR/bun"
  [ -f "$binary" ] || { err "产物不存在"; return 1; }
  chmod 755 "$binary"
  binary-sign-tool sign -selfSign 1 -inFile "$binary" -outFile "$binary"
  ok "签名完成"
  echo ""
  echo "  产物: $OUTDIR/bun"
  echo "  大小: $(ls -lh "$binary" | awk '{print $5}')"
  echo "  UNDEF: $(readelf --dyn-syms "$binary" 2>/dev/null | grep 'NOTYPE.*GLOBAL.*UND' | grep -v 'libc_start\|__register\|__cxa\|__deregister\|stderr\|vfprintf\|strlen\|memcpy\|abort\|_ZNSs\|_ZNKSs\|_ZNSs' | wc -l | xargs)"
}

# ─── 主流程 ───────────────────────────────────────────────────────────────────
main() {
  phase_check
  phase_webkit_clone
  phase_icu_shim
  phase_clang_sign
  phase_configure
  phase_patch_ninja
  phase_build
  phase_sign
  ok "全部完成! 运行: $OUTDIR/bun --version"
}

main "$@"
