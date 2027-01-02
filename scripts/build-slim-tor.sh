#!/usr/bin/env bash
# Reproducibly builds a size-optimized, client-only static XCFramework
# (Packages/TorSlim/tor-slim.xcframework) from pinned upstream release tarballs
# of Tor 0.4.9.18, OpenSSL 4.1.1, and libevent 2.1.13-stable for:
#   - iOS (arm64)
#   - iOS Simulator (arm64 + x86_64)
#   - macOS (arm64 + x86_64)
#
# No autoconf/automake/glibtool required — uses upstream release tarballs with
# pre-generated configure scripts and mandatory SHA-256 verification.
#
# Upstream attribution & pinned SHA-256 checksums:
#   Tor 0.4.9.18 (3-Clause BSD):
#     https://dist.torproject.org/tor-0.4.9.18.tar.gz
#     sha256: d40321e3b9fadd8783e2c9d1606586592f2c65184b1c6e81d1fbe3fd586cdc59
#   OpenSSL 4.1.1 (Apache-2.0):
#     https://github.com/openssl/openssl/releases/download/openssl-4.1.1/openssl-4.1.1.tar.gz
#     sha256: cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62
#   libevent 2.1.13-stable (3-Clause BSD):
#     https://github.com/libevent/libevent/releases/download/release-2.1.13-stable/libevent-2.1.13-stable.tar.gz
#     sha256: f7e9383b8c0baa81b687e5b5eecc01beefaf1b19b64151d95ed61647fe7a315c
#
# Optional environment variables:
#   TOR_SLIM_TARBALL_CACHE  Directory to reuse/cache verified upstream tarballs.
#
# Usage:
#   ./scripts/build-slim-tor.sh [work_dir]
set -euo pipefail

for cmd in curl tar patch perl make python3 libtool lipo xcrun xcodebuild shasum rsync; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: required tool '$cmd' not found in PATH." >&2
        exit 1
    fi
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$REPO_ROOT/Packages/TorSlim"
PATCH_FILE="$PKG_DIR/Patches/mmap-cache.patch"
JOBS="$(sysctl -n hw.logicalcpu_max)"

if [ ! -f "$PATCH_FILE" ]; then
    echo "Error: required patch not found at $PATCH_FILE." >&2
    exit 1
fi

OPENSSL_VERSION="4.1.1"
OPENSSL_TARBALL="openssl-${OPENSSL_VERSION}.tar.gz"
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/${OPENSSL_TARBALL}"
OPENSSL_SHA256="cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62"

LIBEVENT_VERSION="2.1.13-stable"
LIBEVENT_TARBALL="libevent-${LIBEVENT_VERSION}.tar.gz"
LIBEVENT_URL="https://github.com/libevent/libevent/releases/download/release-${LIBEVENT_VERSION}/${LIBEVENT_TARBALL}"
LIBEVENT_SHA256="f7e9383b8c0baa81b687e5b5eecc01beefaf1b19b64151d95ed61647fe7a315c"

TOR_VERSION="0.4.9.18"
TOR_TARBALL="tor-${TOR_VERSION}.tar.gz"
TOR_URL="https://dist.torproject.org/${TOR_TARBALL}"
TOR_SHA256="d40321e3b9fadd8783e2c9d1606586592f2c65184b1c6e81d1fbe3fd586cdc59"

IOS_MIN="16.0"
MACOS_MIN="13.0"

CLEANUP_WORK_DIR=0
if [ $# -ge 1 ] && [ -n "$1" ]; then
    WORK_DIR="$1"
    mkdir -p "$WORK_DIR"
else
    WORK_DIR="$(mktemp -d)"
    CLEANUP_WORK_DIR=1
fi
REAL_WORK_DIR="$(cd "$WORK_DIR" && pwd -P)"

cleanup() {
    if [ "$CLEANUP_WORK_DIR" -eq 1 ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

TARBALL_DIR="${TOR_SLIM_TARBALL_CACHE:-$REAL_WORK_DIR/tarballs}"
mkdir -p "$TARBALL_DIR"

fetch_and_verify() {
    local filename="$1"
    local url="$2"
    local expected_sha="$3"
    local dest="$TARBALL_DIR/$filename"

    if [ ! -f "$dest" ]; then
        echo "==> Downloading $filename"
        curl -fSL --retry 3 -o "$dest.tmp" "$url"
        mv "$dest.tmp" "$dest"
    fi

    local actual_sha
    actual_sha="$(shasum -a 256 "$dest" | awk '{print $1}')"
    if [ "$actual_sha" != "$expected_sha" ]; then
        echo "Error: SHA-256 mismatch for $dest" >&2
        echo "  expected: $expected_sha" >&2
        echo "  actual:   $actual_sha" >&2
        exit 1
    fi
    echo "    Verified $filename ($actual_sha)"
}

echo "Working in: $REAL_WORK_DIR (jobs=$JOBS)"
fetch_and_verify "$OPENSSL_TARBALL" "$OPENSSL_URL" "$OPENSSL_SHA256"
fetch_and_verify "$LIBEVENT_TARBALL" "$LIBEVENT_URL" "$LIBEVENT_SHA256"
fetch_and_verify "$TOR_TARBALL" "$TOR_URL" "$TOR_SHA256"

SRC_DIR="$REAL_WORK_DIR/src"
rm -rf "$SRC_DIR"
mkdir -p "$SRC_DIR"
echo "==> Extracting verified source tarballs"
tar -xzf "$TARBALL_DIR/$OPENSSL_TARBALL" -C "$SRC_DIR"
tar -xzf "$TARBALL_DIR/$LIBEVENT_TARBALL" -C "$SRC_DIR"
tar -xzf "$TARBALL_DIR/$TOR_TARBALL" -C "$SRC_DIR"

# Apply iOS/macOS mmap microdesc journal patch (tpo/core/tor#40832) once to the extracted Tor tree.
patch -d "$SRC_DIR/tor-${TOR_VERSION}" -p1 < "$PATCH_FILE" >/dev/null
echo "    Applied Patches/mmap-cache.patch to tor-${TOR_VERSION}"

min_version_flag() {
    local sdk="$1"
    local min="$2"
    case "$sdk" in
        iphoneos)        printf '%s' "-miphoneos-version-min=${min}" ;;
        iphonesimulator) printf '%s' "-mios-simulator-version-min=${min}" ;;
        macosx)          printf '%s' "-mmacosx-version-min=${min}" ;;
        *) echo "Error: unsupported SDK '$sdk'" >&2; exit 1 ;;
    esac
}

openssl_target() {
    local sdk="$1"
    local arch="$2"
    case "${sdk}:${arch}" in
        iphoneos:arm64)         printf '%s' "ios64-xcrun" ;;
        iphonesimulator:arm64)  printf '%s' "iossimulator-arm64-xcrun" ;;
        iphonesimulator:x86_64) printf '%s' "iossimulator-x86_64-xcrun" ;;
        macosx:arm64)           printf '%s' "darwin64-arm64-cc" ;;
        macosx:x86_64)          printf '%s' "darwin64-x86_64-cc" ;;
        *) echo "Error: unsupported OpenSSL target '${sdk}:${arch}'" >&2; exit 1 ;;
    esac
}

autoconf_host() {
    local arch="$1"
    case "$arch" in
        arm64)  printf '%s' "aarch64-apple-darwin" ;;
        x86_64) printf '%s' "x86_64-apple-darwin" ;;
        *) echo "Error: unsupported arch '$arch'" >&2; exit 1 ;;
    esac
}

# Rewrites #include directives inside a staged XCFramework Headers/ tree to
# relative paths (equivalent to iCepa/Tor.framework's fix_includes.pl) so
# consumers need no extra HEADER_SEARCH_PATHS.
rewrite_headers() {
    local hdr_dir="$1"
    perl - "$hdr_dir" <<'PL'
use strict;
use warnings;
use File::Find;
use Cwd 'abs_path';
use File::Basename 'dirname';

my $root_dir = abs_path($ARGV[0]);

find(sub {
    return unless /\.h$/;
    my $current_file = abs_path($File::Find::name);
    my $current_dir  = dirname($current_file);

    open(my $fh, '<', $current_file) or die "Cannot read $current_file: $!";
    my $orig = do { local $/; <$fh> };
    close($fh);

    my $mod = $orig;
    $mod =~ s/#include\s+([<"])([^>"]+)([>"])/
        rewrite_inc($current_dir, $root_dir, $1, $2, $3)
    /ge;

    if ($orig ne $mod) {
        open(my $out, '>', $current_file) or die "Cannot write $current_file: $!";
        print $out $mod;
        close($out);
    }
}, $root_dir);

sub rewrite_inc {
    my ($current_dir, $root_dir, $open, $inc, $close) = @_;
    if ($inc =~ m{^\.\.?/}) {
        return qq(#include $open$inc$close);
    }
    if ($inc eq 'ht.h' && !(-e "$root_dir/$inc")) {
        $inc = 'ext/ht.h';
    }
    my $target = "$root_dir/$inc";
    if (-e $target) {
        my @from = split('/', abs_path($current_dir));
        my @to   = split('/', abs_path($target));
        while (@from && @to && $from[0] eq $to[0]) {
            shift @from;
            shift @to;
        }
        my $rel = ('../' x scalar(@from)) . join('/', @to);
        return qq(#include "$rel");
    }
    return qq(#include $open$inc$close);
}
PL
}

build_slice() {
    local sdk="$1"
    local arch="$2"
    local min="$3"

    local sdk_path clang min_flag host ossl_cfg arm_flags base_cflags prefix_map
    sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
    clang="$(xcrun -f --sdk "$sdk" clang)"
    min_flag="$(min_version_flag "$sdk" "$min")"
    host="$(autoconf_host "$arch")"
    ossl_cfg="$(openssl_target "$sdk" "$arch")"

    arm_flags=""
    if [ "$arch" = "arm64" ]; then
        arm_flags="-mbranch-protection=standard"
    fi

    base_cflags="-Oz -fno-asynchronous-unwind-tables -fno-unwind-tables -fvisibility=hidden -fstack-protector-strong ${arm_flags}"
    prefix_map="-ffile-prefix-map=${REAL_WORK_DIR}=/src -ffile-prefix-map=${HOME}=/build"

    local slice_dir="$REAL_WORK_DIR/out/${sdk}-${arch}"
    local log_dir="$slice_dir/logs"
    rm -rf "$slice_dir"
    mkdir -p "$log_dir"

    echo "==> Building OpenSSL ${OPENSSL_VERSION} for ${sdk}/${arch} (${ossl_cfg})"
    (
        cd "$SRC_DIR/openssl-${OPENSSL_VERSION}"
        [ -f Makefile ] && make distclean >/dev/null 2>&1 || true
        # Note: OpenSSL embeds CFLAGS in crypto/buildinf.h, so we intentionally omit
        # absolute-path -ffile-prefix-map here; `no-filenames` already strips __FILE__.
        ./Configure \
            no-shared no-module no-dso no-autoload-config no-legacy \
            no-apps no-docs no-tests no-demos no-ui-console no-async no-comp no-zlib no-zstd no-brotli \
            no-ktls no-tls1 no-tls1_1 no-dtls no-dgram no-quic no-ech no-http no-srtp no-sctp \
            no-cms no-cmp no-ocsp no-ts no-srp no-ct no-psk no-nextprotoneg no-ssl-trace no-sslkeylog no-trace \
            no-gost no-aria no-bf no-blake2 no-camellia no-cast no-des no-dsa no-idea no-md2 no-md4 no-mdc2 \
            no-rc2 no-rc4 no-rc5 no-rmd160 no-seed no-sm2 no-sm3 no-sm4 no-whirlpool \
            no-argon2 no-scrypt no-siphash no-ocb no-siv no-cmac no-integrity-only-ciphers \
            no-ml-kem no-ml-dsa no-slh-dsa no-lms \
            no-kbkdf no-krb5kdf no-ikev2kdf no-pvkkdf no-snmpkdf no-srtpkdf no-sshkdf no-sskdf no-x942kdf no-x963kdf no-hmac-drbg-kdf \
            no-ec2m no-ec_explicit_curves no-ec_nistp_64_gcc_128 no-tls-deprecated-ec no-rfc3779 \
            no-err no-filenames no-multiblock no-default-thread-pool no-fips no-fips-securitychecks no-fips-post no-fips-jitter no-jitter \
            no-weak-ssl-ciphers no-asm \
            --prefix=/usr --openssldir=/etc/ssl \
            "$ossl_cfg" \
            CC="$clang -isysroot $sdk_path -arch $arch $min_flag $base_cflags" \
            CFLAGS="$base_cflags" \
            >"$log_dir/openssl.log" 2>&1
        make -j"$JOBS" build_libs >>"$log_dir/openssl.log" 2>&1
        make DESTDIR="$slice_dir/openssl-root" install_dev >>"$log_dir/openssl.log" 2>&1
    )

    echo "==> Building libevent ${LIBEVENT_VERSION} for ${sdk}/${arch}"
    (
        cd "$SRC_DIR/libevent-${LIBEVENT_VERSION}"
        [ -f Makefile ] && make distclean >/dev/null 2>&1 || true
        ./configure \
            --host="$host" \
            --disable-shared \
            --enable-static \
            --disable-openssl \
            --disable-libevent-regress \
            --disable-samples \
            --disable-doxygen-html \
            --disable-debug-mode \
            --prefix=/usr \
            CC="$clang -arch $arch" \
            CPP="$clang -E -arch $arch" \
            CFLAGS="-isysroot $sdk_path $min_flag $base_cflags $prefix_map" \
            LDFLAGS="-isysroot $sdk_path" \
            cross_compiling=yes \
            ac_cv_func_clock_gettime=no \
            ac_cv_func_pipe2=no \
            >"$log_dir/libevent.log" 2>&1
        make -j"$JOBS" >>"$log_dir/libevent.log" 2>&1
        make DESTDIR="$slice_dir/libevent-root" install >>"$log_dir/libevent.log" 2>&1
    )

    echo "==> Building Tor ${TOR_VERSION} for ${sdk}/${arch}"
    (
        cd "$SRC_DIR/tor-${TOR_VERSION}"
        [ -f Makefile ] && make distclean >/dev/null 2>&1 || true
        ./configure \
            --host="$host" \
            --enable-silent-rules \
            --enable-pic \
            --disable-module-relay \
            --disable-module-dirauth \
            --disable-module-pow \
            --disable-tool-name-check \
            --disable-unittests \
            --enable-static-openssl \
            --enable-static-libevent \
            --disable-asciidoc \
            --disable-system-torrc \
            --disable-gcc-hardening \
            --disable-linker-hardening \
            --disable-dependency-tracking \
            --disable-manpage \
            --disable-html-manual \
            --disable-gcc-warnings-advisory \
            --disable-lzma \
            --disable-zstd \
            --disable-seccomp \
            --disable-libscrypt \
            --with-libevent-dir="$slice_dir/libevent-root/usr" \
            --with-openssl-dir="$slice_dir/openssl-root/usr" \
            --prefix=/usr \
            CC="$clang -arch $arch -isysroot $sdk_path" \
            CPP="$clang -E -arch $arch -isysroot $sdk_path" \
            CFLAGS="$min_flag $base_cflags $prefix_map -fno-strict-aliasing" \
            CPPFLAGS="-Isrc/core -I$slice_dir/openssl-root/usr/include -I$slice_dir/libevent-root/usr/include $min_flag" \
            LDFLAGS="-lz" \
            cross_compiling=yes \
            ac_cv_func__NSGetEnviron=no \
            ac_cv_func_clock_gettime=no \
            ac_cv_func_getentropy=no \
            ac_cv_func_pipe2=no \
            >"$log_dir/tor.log" 2>&1

        # 1. Remove -fasynchronous-unwind-tables unconditionally appended by Tor's configure
        #    so libtor.a emits zero DWARF __eh_frame tables.
        # 2. Sanitize CONFIG_FLAGS in orconfig.h so no local paths are embedded.
        python3 - <<'PY'
import re
m = open("Makefile", encoding="utf-8").read()
m = m.replace(" -fasynchronous-unwind-tables", "")
open("Makefile", "w", encoding="utf-8").write(m)

h = open("orconfig.h", encoding="utf-8").read()
h = re.sub(r'#define CONFIG_FLAGS ".*"', '#define CONFIG_FLAGS "slim-client"', h)
open("orconfig.h", "w", encoding="utf-8").write(h)
PY
        rm -f src/lib/cc/orconfig.h
        cp orconfig.h src/lib/cc/

        make -j"$JOBS" libtor.a >>"$log_dir/tor.log" 2>&1

        mkdir -p "$slice_dir/tor-root/usr/lib" "$slice_dir/tor-root/usr/include"
        mv libtor.a "$slice_dir/tor-root/usr/lib/libtor.a"
        rsync --archive --include='*.h' -f 'hide,! */' --prune-empty-dirs src/* "$slice_dir/tor-root/usr/include/"
        cp orconfig.h "$slice_dir/tor-root/usr/include/"
    )

    # Combine slice archives into a single static library for this sdk/arch.
    libtool -static -no_warning_for_no_symbols -o "$slice_dir/tor-slim.a" \
        "$slice_dir/openssl-root/usr/lib/libssl.a" \
        "$slice_dir/openssl-root/usr/lib/libcrypto.a" \
        "$slice_dir/libevent-root/usr/lib/libevent.a" \
        "$slice_dir/tor-root/usr/lib/libtor.a"

    # Security audit: ensure zero developer home or /Users/ paths leaked into this slice.
    local leaked
    leaked="$(strings "$slice_dir/tor-slim.a" | grep -cE "($HOME|/Users/)" || true)"
    if [ "$leaked" -ne 0 ]; then
        echo "Error: found $leaked leaked local path string(s) in ${sdk}/${arch}/tor-slim.a:" >&2
        strings "$slice_dir/tor-slim.a" | grep -E "($HOME|/Users/)" | head -n 10 >&2
        exit 1
    fi
    echo "    Built ${sdk}/${arch}/tor-slim.a ($(du -h "$slice_dir/tor-slim.a" | awk '{print $1}'), 0 leaked paths)"
}

stage_platform() {
    local sdk="$1"
    local is_fat="$2"
    local stage_dir="$REAL_WORK_DIR/stage/${sdk}"
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir/Headers"

    if [ "$is_fat" = "fat" ]; then
        lipo -create \
            "$REAL_WORK_DIR/out/${sdk}-arm64/tor-slim.a" \
            "$REAL_WORK_DIR/out/${sdk}-x86_64/tor-slim.a" \
            -output "$stage_dir/tor-slim.a"
    else
        cp "$REAL_WORK_DIR/out/${sdk}-arm64/tor-slim.a" "$stage_dir/tor-slim.a"
    fi

    # Stage headers from the arm64 slice (identical 64-bit ABI layout to x86_64 on Apple platforms).
    cp -R "$REAL_WORK_DIR/out/${sdk}-arm64/openssl-root/usr/include/"* "$stage_dir/Headers/"
    cp -R "$REAL_WORK_DIR/out/${sdk}-arm64/libevent-root/usr/include/"* "$stage_dir/Headers/"
    cp -R "$REAL_WORK_DIR/out/${sdk}-arm64/tor-root/usr/include/"* "$stage_dir/Headers/"
    rewrite_headers "$stage_dir/Headers"
}

# Build all 5 Apple architecture slices.
build_slice iphoneos        arm64  "$IOS_MIN"
build_slice iphonesimulator arm64  "$IOS_MIN"
build_slice iphonesimulator x86_64 "$IOS_MIN"
build_slice macosx          arm64  "$MACOS_MIN"
build_slice macosx          x86_64 "$MACOS_MIN"

stage_platform iphoneos        thin
stage_platform iphonesimulator fat
stage_platform macosx          fat

echo "==> Creating Packages/TorSlim/tor-slim.xcframework"
rm -rf "$PKG_DIR/tor-slim.xcframework"
xcodebuild -create-xcframework \
    -library "$REAL_WORK_DIR/stage/iphoneos/tor-slim.a"        -headers "$REAL_WORK_DIR/stage/iphoneos/Headers" \
    -library "$REAL_WORK_DIR/stage/iphonesimulator/tor-slim.a" -headers "$REAL_WORK_DIR/stage/iphonesimulator/Headers" \
    -library "$REAL_WORK_DIR/stage/macosx/tor-slim.a"          -headers "$REAL_WORK_DIR/stage/macosx/Headers" \
    -output "$PKG_DIR/tor-slim.xcframework"

echo "==> Built $PKG_DIR/tor-slim.xcframework successfully:"
ls -lh "$PKG_DIR/tor-slim.xcframework"/*/tor-slim.a
