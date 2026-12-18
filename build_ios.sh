#!/bin/bash
# Build libjnidispatch.dylib (JNA 5.19.1) for iOS arm64.
# Run on macOS with Xcode. Works whether the repo root is the JNA source
# (native/ at root) or contains the extracted jna-5.19.1/ folder.
set -euo pipefail

IOS_MIN="${IOS_MIN:-14.0}"
ARCH="arm64"

# ---- Locate JNA source root ----
ROOT="$(pwd)"
if [ -d "$ROOT/native" ] && [ -d "$ROOT/src/com/sun/jna" ]; then
  JNA="$ROOT"
elif [ -d "$ROOT/jna-5.19.1/native" ]; then
  JNA="$ROOT/jna-5.19.1"
else
  echo "Cannot find JNA source (native/ and src/)"; exit 1
fi
NATIVE="$JNA/native"
OUT="$ROOT/build_ios"
HDR="$OUT/headers"
CLS="$OUT/classes"
FFI_BUILD="$OUT/libffi"
mkdir -p "$HDR" "$CLS" "$FFI_BUILD"

# ---- Toolchain ----
export SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="$(xcrun --sdk iphoneos -f clang)"
COMMON="-arch $ARCH -isysroot $SDKROOT -miphoneos-version-min=$IOS_MIN"
echo "SDK: $SDKROOT"

# ---- JDK (only needed for javac -h and jni.h/jni_md.h) ----
if [ -z "${JAVA_HOME:-}" ] || [ ! -x "$JAVA_HOME/bin/javac" ]; then
  if [ -x /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home/bin/javac ]; then
    export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
  else
    export JAVA_HOME="$(/usr/libexec/java_home)"
  fi
fi
echo "JAVA_HOME: $JAVA_HOME"
"$JAVA_HOME/bin/javac" -version

# ---- 1. Generate JNI headers (replaces ant's javah step) ----
"$JAVA_HOME/bin/javac" -nowarn -h "$HDR" -d "$CLS" -sourcepath "$JNA/src" \
  "$JNA/src/com/sun/jna/Native.java" \
  "$JNA/src/com/sun/jna/Function.java"
ls "$HDR"

# ---- 2. Build static libffi for iOS arm64 ----
cd "$NATIVE/libffi"
if [ ! -f configure ]; then
  echo "Generating libffi configure"
  /bin/sh autogen.sh
fi
cd "$FFI_BUILD"
if [ ! -f Makefile ]; then
  # --build is forced to x86_64 so configure treats this as a cross-compile
  # (iOS binaries cannot run on the build machine).
  CC="$CLANG" \
  CFLAGS="$COMMON -O2 -fPIC -DFFI_STATIC_BUILD" \
  CPPFLAGS="-DFFI_STATIC_BUILD" \
  LDFLAGS="$COMMON" \
  "$NATIVE/libffi/configure" \
    --host=aarch64-apple-darwin \
    --build=x86_64-apple-darwin \
    --disable-shared --enable-static \
    --disable-docs --disable-multi-os-directory
fi
make -j"$(sysctl -n hw.ncpu)"
FFI_LIB="$FFI_BUILD/.libs/libffi.a"
test -f "$FFI_LIB"

# ---- 3. Compile jnidispatch ----
# NOTE: native/Makefile holds stale placeholders (5.1.0). The real values come from common.xml
# (the ant build injects them), and Java checks the native version at load time.
prop() { grep -E "name=\"$1\"" "$JNA/common.xml" | head -1 | sed -E 's/.*value="([^"]*)".*/\1/'; }
JNI_VER="$(prop jni.major).$(prop jni.minor).$(prop jni.revision)"
CHECKSUM="$(prop jni.md5)"
echo "JNA_JNI_VERSION=$JNI_VER CHECKSUM=$CHECKSUM"

# NOTE: FFI_MMAP_EXEC_WRIT is intentionally NOT defined: on iOS libffi uses
# its trampoline table (FFI_EXEC_TRAMPOLINE_TABLE) because PROT_EXEC is not allowed.
CFLAGS_JNA="$COMMON -O2 -fPIC -x objective-c -W -Wall -Wno-unused -Wno-parentheses \
  -DNO_JAWT -DTARGET_RT_MAC_CFM=0 -DFFI_STATIC_BUILD \
  -DJNA_JNI_VERSION=\"\\\"$JNI_VER\\\"\" -DCHECKSUM=\"\\\"$CHECKSUM\\\"\" \
  -I$JAVA_HOME/include -I$JAVA_HOME/include/darwin \
  -I$HDR -I$NATIVE -I$FFI_BUILD/include"

mkdir -p "$OUT/obj"
for f in dispatch callback; do
  eval "\"$CLANG\" $CFLAGS_JNA -c \"$NATIVE/$f.c\" -o \"$OUT/obj/$f.o\""
done

# ---- 4. Link dylib ----
MAJOR="${JNI_VER%%.*}"
"$CLANG" $COMMON -dynamiclib -o "$OUT/libjnidispatch.dylib" \
  "$OUT/obj/dispatch.o" "$OUT/obj/callback.o" "$FFI_LIB" \
  -framework Foundation \
  -compatibility_version "$MAJOR" -current_version "$JNI_VER" \
  -install_name @rpath/libjnidispatch.dylib

# JNA also looks for the .jnilib name on Darwin
cp "$OUT/libjnidispatch.dylib" "$OUT/libjnidispatch.jnilib"

echo "---- Result ----"
file "$OUT/libjnidispatch.dylib"
otool -l "$OUT/libjnidispatch.dylib" | grep -A4 LC_BUILD_VERSION || true
otool -L "$OUT/libjnidispatch.dylib"
nm -gU "$OUT/libjnidispatch.dylib" | grep -c Java_com_sun_jna || true
