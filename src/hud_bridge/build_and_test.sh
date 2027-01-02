#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/build}"
SKIP_TESTS="${SKIP_TESTS:-0}"
BUILD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/dh_hud_bridge_build.XXXXXX")"
trap 'rm -rf "$BUILD_TMP"' EXIT

mkdir -p "$OUT_DIR"

echo "=== 1. Build libdl.so.2 versioned link stub ==="
gcc -m32 -shared -fPIC -nostdlib \
    -Wl,-soname,libdl.so.2 -Wl,--version-script="$SCRIPT_DIR/libdl.map" \
    -o "$BUILD_TMP/libdl.so.2" "$SCRIPT_DIR/libdl_stub.c"

echo "=== 2. Compile libaa_hud_bridge.so (-nostdlib -fPIC -march=i686) ==="
gcc -m32 -march=i686 -shared -fPIC -nostdlib -fno-stack-protector -fno-asynchronous-unwind-tables \
    -fno-builtin -fno-tree-loop-distribute-patterns -O2 \
    -Wl,--hash-style=both -Wl,-soname,libaa_hud_bridge.so \
    -L"$BUILD_TMP" -Wl,-rpath,'$ORIGIN' -o "$BUILD_TMP/libaa_hud_bridge.so" \
    "$SCRIPT_DIR/aa_hud_bridge.c" -l:libdl.so.2

echo "=== 3. Compile libnavi_tbt_guard.so (-nostdlib -fPIC -march=i686) ==="
gcc -m32 -march=i686 -shared -fPIC -nostdlib -fno-stack-protector -fno-asynchronous-unwind-tables \
    -fno-builtin -fno-tree-loop-distribute-patterns -O2 \
    -Wl,--hash-style=both -Wl,-soname,libnavi_tbt_guard.so \
    -L"$BUILD_TMP" -Wl,-rpath,'$ORIGIN' -o "$BUILD_TMP/libnavi_tbt_guard.so" \
    "$SCRIPT_DIR/navi_tbt_guard.c" -l:libdl.so.2

echo "=== 4. Strict ABI Gate (BOTH .so files) ==="
for so in libaa_hud_bridge.so libnavi_tbt_guard.so; do
    path="$BUILD_TMP/$so"
    echo "--- Checking $so ---"
    FILE_INFO=$(file "$path")
    echo "$FILE_INFO"
    echo "$FILE_INFO" | grep -qE "ELF 32-bit LSB shared object, Intel (i386|80386)"
    NEEDED_CNT=$(readelf -d "$path" | grep -c NEEDED)
    echo "NEEDED_CNT=$NEEDED_CNT"
    readelf -d "$path" | grep NEEDED
    if [ "$NEEDED_CNT" != "1" ]; then
        echo "FAIL: $so expected exactly 1 NEEDED (libdl.so.2)"
        exit 1
    fi
    readelf -d "$path" | grep -q "libdl.so.2"
    echo "UND symbols:"
    UND=$(readelf -sW --dyn-syms "$path" | grep " UND " || true)
    echo "$UND"
    BAD=$(echo "$UND" | grep -vE "dlsym@GLIBC_2\.0|dlopen@GLIBC_2\.1|NOTYPE[[:space:]]+LOCAL[[:space:]]+DEFAULT[[:space:]]+UND[[:space:]]*$|^$" || true)
    if [ -n "$BAD" ]; then
        echo "FAIL: unexpected UND symbols in $so: $BAD"
        exit 1
    fi
done

if [ "$SKIP_TESTS" != "1" ]; then
    echo "=== 5. Unit Test: libaa_hud_bridge.so ==="
    gcc -m32 -shared -fPIC -O2 -Wl,-soname,libfake_receiver.so -o "$BUILD_TMP/libfake_receiver.so" "$SCRIPT_DIR/fake_receiver.c"
    gcc -m32 -shared -fPIC -O2 -Wl,-soname,libmock_dbus.so -o "$BUILD_TMP/libmock_dbus.so" "$SCRIPT_DIR/mock_dbus.c"
    gcc -m32 -O2 -L"$BUILD_TMP" -Wl,-rpath,"$BUILD_TMP" -Wl,--no-as-needed \
        -o "$BUILD_TMP/test_bridge_harness" "$SCRIPT_DIR/test_bridge_harness.c" \
        -lfake_receiver -lmock_dbus -lpthread
    rm -f /tmp/aa_hud_bridge.log /tmp/aa_nav_active /tmp/aa_session_active /tmp/oem_compass /tmp/oem_searching
    LD_PRELOAD="$BUILD_TMP/libaa_hud_bridge.so" "$BUILD_TMP/test_bridge_harness"

    echo "=== 6. Unit Test: libnavi_tbt_guard.so (mock env) ==="
    gcc -m32 -shared -fPIC -O2 -Wl,-soname,libmock_guard_env.so -o "$BUILD_TMP/libmock_guard_env.so" "$SCRIPT_DIR/mock_guard_env.c"
    gcc -m32 -O2 -rdynamic -L"$BUILD_TMP" -Wl,-rpath,"$BUILD_TMP" -Wl,--no-as-needed \
        -o "$BUILD_TMP/test_guard_harness" "$SCRIPT_DIR/test_guard_harness.c" -lmock_guard_env
    rm -f /tmp/navi_tbt_guard.log /tmp/aa_nav_active /tmp/aa_session_active /tmp/oem_compass /tmp/oem_searching
    LD_PRELOAD="$BUILD_TMP/libnavi_tbt_guard.so" "$BUILD_TMP/test_guard_harness"

    echo "=== 6b. Unit Test: AA session OEM TTS mute state machine (test-hook build) ==="
    gcc -m32 -march=i686 -shared -fPIC -nostdlib -fno-stack-protector -fno-asynchronous-unwind-tables \
        -fno-builtin -fno-tree-loop-distribute-patterns -O2 -DNAVI_GUARD_TEST_HOOK \
        -Wl,--hash-style=both -Wl,-soname,libnavi_tbt_guard_test.so \
        -L"$BUILD_TMP" -Wl,-rpath,'$ORIGIN' -o "$BUILD_TMP/libnavi_tbt_guard_test.so" \
        "$SCRIPT_DIR/navi_tbt_guard.c" -l:libdl.so.2
    rm -f /tmp/navi_tbt_guard.log /tmp/aa_nav_active /tmp/aa_session_active /tmp/oem_compass /tmp/oem_searching
    LD_PRELOAD="$BUILD_TMP/libnavi_tbt_guard_test.so" "$BUILD_TMP/test_guard_harness" | tee "$BUILD_TMP/mute_test.log"
    grep -q "AA_SESSION_MUTE_UNIT_TEST_PASS" "$BUILD_TMP/mute_test.log"

    DBUS32="/usr/lib/i386-linux-gnu/libdbus-1.so.3"
    if [ -f "$DBUS32" ]; then
        echo "=== 7. REAL 32-bit libdbus-1.so.3 Test (DBUS_FATAL_WARNINGS=1) ==="
        gcc -m32 -O2 -Wl,--no-as-needed -o "$BUILD_TMP/test_guard_real_dbus" "$SCRIPT_DIR/test_guard_real_dbus.c" "$DBUS32"
        rm -f /tmp/navi_tbt_guard.log /tmp/aa_nav_active /tmp/aa_session_active
        DBUS_FATAL_WARNINGS=1 LD_PRELOAD="$BUILD_TMP/libnavi_tbt_guard.so" "$BUILD_TMP/test_guard_real_dbus"

        echo "=== 8. REAL libdbus-1.so.3 0x49B DROP vs 0x483 PASS Test ==="
        gcc -m32 -shared -fPIC -O2 -Wl,-soname,libmock_block_only.so -o "$BUILD_TMP/libmock_block_only.so" "$SCRIPT_DIR/mock_block_only.c" "$DBUS32"
        gcc -m32 -O2 -DUSE_MOCK_BLOCK_SHIM -L"$BUILD_TMP" -Wl,-rpath,"$BUILD_TMP" -Wl,--no-as-needed \
            -o "$BUILD_TMP/test_guard_real_dbus_filter" "$SCRIPT_DIR/test_guard_real_dbus.c" -lmock_block_only "$DBUS32"
        rm -f /tmp/navi_tbt_guard.log /tmp/aa_nav_active /tmp/aa_session_active
        DBUS_FATAL_WARNINGS=1 LD_PRELOAD="$BUILD_TMP/libnavi_tbt_guard.so" "$BUILD_TMP/test_guard_real_dbus_filter"

        echo "=== 8b. REAL libdbus-1.so.3 BRIDGE 0x490 INTERCEPT vs 0x485 PASS Test ==="
        gcc -m32 -O2 -L"$BUILD_TMP" -Wl,-rpath,"$BUILD_TMP" -Wl,--no-as-needed \
            -o "$BUILD_TMP/test_bridge_real_dbus" "$SCRIPT_DIR/test_bridge_real_dbus.c" -lmock_block_only "$DBUS32"
        rm -f /tmp/aa_hud_bridge.log /tmp/aa_nav_active /tmp/aa_session_active /tmp/oem_compass /tmp/oem_searching
        DBUS_FATAL_WARNINGS=1 LD_PRELOAD="$BUILD_TMP/libaa_hud_bridge.so" "$BUILD_TMP/test_bridge_real_dbus"
    else
        echo "SKIP: $DBUS32 not found (install libdbus-1-3:i386 to run real D-Bus tests)."
    fi

    rm -f /tmp/aa_hud_bridge.log /tmp/navi_tbt_guard.log /tmp/aa_nav_active /tmp/aa_session_active /tmp/oem_compass /tmp/oem_searching
fi

cp -f "$BUILD_TMP/libaa_hud_bridge.so" "$OUT_DIR/libaa_hud_bridge.so"
cp -f "$BUILD_TMP/libnavi_tbt_guard.so" "$OUT_DIR/libnavi_tbt_guard.so"
chmod 755 "$OUT_DIR/libaa_hud_bridge.so" "$OUT_DIR/libnavi_tbt_guard.so"

echo "=== 9. Size & MD5 ==="
ls -lh "$OUT_DIR/libaa_hud_bridge.so" "$OUT_DIR/libnavi_tbt_guard.so"
md5sum "$OUT_DIR/libaa_hud_bridge.so" "$OUT_DIR/libnavi_tbt_guard.so"
echo "HUD_BRIDGE_BUILD_OK"
