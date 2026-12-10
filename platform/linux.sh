#!/bin/bash
# platform/linux.sh - the Linux side of the platform layer (sourced by platform/platform.sh).
#
# One architecture per build (the build machine's: aarch64 or x86_64), glibc, ELF. Relocation is
# through run paths relative to each file ($ORIGIN), set with a pinned patchelf after install. The
# libraries a distribution varies on are built from source and linked statically (zlib, bzip2,
# libffi, SQLite, liblzma, zstd); OpenSSL is bundled as shared libraries renamed so they cannot be
# confused with the system's libssl.so.N. Plan: Private/linux_port_plan.md, sections 2 and 4.
#
# Globals read: ARCH, MAJOR_MINOR, OPENSSL_VERSION, INSTALL_DIR, OPENSSL_INSTALL, OPENSSL_BUILD, OPENSSL_SRC,
# XZ_SRC, BUILD_ROOT, BUILD_FLAVOR_DIR, DOWNLOAD_DIR, FINAL_DIR, BUILD_JOBS, RED, GREEN, RESET.
# Helpers called: run_checked, fail, download_to.

# This layer's folder (platform.sh unsets its own variable once loaded): the certificate hook
# (linux_pyembed_ca.py) is copied from here
PLAT_FILES_DIR="$_plat_dir"

# The newest glibc symbol version a binary may need: Debian 13, OMC's Linux floor. Only an
# unset value takes the default: an empty one (--glibc-floor with no value) fails validation
GLIBC_FLOOR="${GLIBC_FLOOR-2.41}"

# True: Linux binaries are checked against GLIBC_FLOOR (the replay steps are handed it)
plat_uses_glibc_floor() {
    return 0
}

# True: the Linux build fetches only tarballs (build/downloads), and installs nothing from PyPI
plat_supports_offline() {
    return 0
}
plat_offline_limitation() {
    echo ""
}

# The bundled OpenSSL is renamed (libssl-pyembed.so.N, libcrypto-pyembed.so.N, with matching shared
# object names), so a system libssl.so.N loaded first by anything in the process cannot take its
# place. N is the shared object version, OpenSSL's major version since 3.0 (libssl.so.3, libssl.so.4).

# Pinned downloads: version, file, SHA-256 (checked on every download)
PATCHELF_VERSION="0.19.3"
PATCHELF_SHA256_aarch64="2281dd071995b449b9ce7c53c71d6d56ec3a280ae1cc66b779442abf624f7c10"
PATCHELF_SHA256_x86_64="38861b171079e440b25ac86483284f690d0ee7921dba98b0c8fe04a9b0a11667"
ZLIB_VERSION="1.4"
ZLIB_SHA256="02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584"
BZIP2_VERSION="1.0.8"
BZIP2_SHA256="ab5a03176ee106d3f0fa90e381da478ddae405918153cca248e682cd0c4a2269"
LIBFFI_VERSION="3.8.0"
LIBFFI_SHA256="7da3e2d9a171eb0a038f592ecad3ff2bb2550f3496d87b3b29ad0cf4430c0db4"
SQLITE_YEAR="2026"
SQLITE_VERSION="3540100"
SQLITE_SHA256="926ef8d3eab93fbf6e06011901273eec076b25594a4e1cdadd50c987f4f6d64e"

# The system libraries a distribution may need (plan 2.4); anything else must be in it
PLAT_SYSTEM_LIBRARIES="libc.so.6 libm.so.6 libpthread.so.0 libdl.so.2 librt.so.1 libutil.so.1 libgcc_s.so.1 ld-linux-aarch64.so.1 ld-linux-x86-64.so.2 libuuid.so.1 libncursesw.so.6 libpanelw.so.6 libtinfo.so.6"

# --- architectures ----------------------------------------------------------

plat_machine_arch() {
    /usr/bin/uname -m
}

plat_default_arch() {
    plat_machine_arch
}

# The architecture a distribution is checked against (verify_distribution.sh): this machine's, as
# plat_verify_binaries compares every ELF file with it
plat_distribution_arch() { # <python folder>
    plat_machine_arch
}

# The tools and settings the checks of verify_lib.sh rely on (verify_distribution.sh; the build
# checks them in plat_prepare_tools): without file, readelf or objdump every ELF check skips every
# file and passes, and a floor that is not a version can sort above every glibc version
plat_check_verify_tools() {
    local tool
    for tool in /usr/bin/file /usr/bin/readelf /usr/bin/objdump; do
        [ -x "$tool" ] || fail "$tool is missing (packages file, binutils); the checks need it"
    done
    if ! [[ "$GLIBC_FLOOR" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        fail "GLIBC_FLOOR must be a version such as 2.41, not \"$GLIBC_FLOOR\""
    fi
}

# A cross build (x86_64 on an aarch64 machine): the GNU triple of the target, its tools'
# prefix; empty for a build for this machine. Set by plat_validate_arch.
PLAT_CROSS_TRIPLE=""

plat_validate_arch() { # <arch>
    local machine="$(plat_machine_arch)"
    case "$1" in
        "$machine") ;;
        arm64)
            if [ "$machine" != "aarch64" ]; then
                echo "Invalid ARCH: $1 (this machine is $machine; a Linux build is for the machine it runs on, or x86_64 from aarch64)"; exit 1
            fi
            ;;
        x86_64)
            # x86_64 from aarch64 with Debian's cross compiler (gcc-x86-64-linux-gnu, and the target's
            # libraries the build links through multiarch: uuid-dev:amd64, libncurses-dev:amd64)
            if [ "$machine" != "aarch64" ]; then
                echo "Invalid ARCH: $1 (this machine is $machine; a cross build is x86_64 from aarch64)"; exit 1
            fi
            local tool
            for tool in gcc g++ ar ranlib strip; do
                if [ ! -x "/usr/bin/x86_64-linux-gnu-$tool" ]; then
                    echo "Invalid ARCH: $1: a cross build needs /usr/bin/x86_64-linux-gnu-$tool (packages gcc-x86-64-linux-gnu, g++-x86-64-linux-gnu, binutils-x86-64-linux-gnu)"; exit 1
                fi
            done
            PLAT_CROSS_TRIPLE="x86_64-linux-gnu"
            ;;
        *) echo "Invalid ARCH: $1 (this machine is $machine; a Linux build is for the machine it runs on, or x86_64 from aarch64; no universal)"; exit 1 ;;
    esac
}

plat_target_archs() { # <arch>
    if [ -n "$PLAT_CROSS_TRIPLE" ]; then
        echo "${PLAT_CROSS_TRIPLE%%-*}"
    else
        plat_machine_arch
    fi
}

# Whether the built interpreter runs on this machine: not in a cross build, whose tests and module
# imports are then skipped, saying so (the owner's choice: the x86_64 tests run on an x86_64 machine)
plat_runs_built_python() {
    [ -z "$PLAT_CROSS_TRIPLE" ]
}

# The architecture the built binaries are for: the target's in a cross build
plat_built_arch() {
    if [ -n "$PLAT_CROSS_TRIPLE" ]; then
        echo "${PLAT_CROSS_TRIPLE%%-*}"
    else
        plat_machine_arch
    fi
}

# The strip that reads the built binaries
plat_strip_tool() {
    if [ -n "$PLAT_CROSS_TRIPLE" ]; then
        echo "/usr/bin/${PLAT_CROSS_TRIPLE}-strip"
    else
        echo "/usr/bin/strip"
    fi
}

# configure's --host for a dependency in a cross build; nothing otherwise
plat_configure_host_flag() {
    if [ -n "$PLAT_CROSS_TRIPLE" ]; then
        echo "--host=$PLAT_CROSS_TRIPLE"
    fi
}

# PGO runs the new interpreter to profile it, which a cross build cannot
plat_python_pgo_flag() {
    if [ -z "$PLAT_CROSS_TRIPLE" ]; then
        echo "--enable-optimizations"
    fi
}

# --- file names -------------------------------------------------------------

# A bundled shared library's file name in the finished distribution
plat_shared_lib_file() { # <base name>
    case "$1" in
        libssl|libcrypto) echo "$1-pyembed.so.$(plat_openssl_so_version)" ;;
        *) echo "${1}.so" ;;
    esac
}

plat_libpython_file() { # <major.minor>
    echo "libpython${1}.so.1.0"
}

plat_config_dir_name() { # <major.minor>
    echo "config-${1}-$(plat_built_arch)-linux-gnu"
}

# --- small operations ---------------------------------------------------------

plat_sed_in_place() { # <sed expression> <file>
    /usr/bin/sed -i "$1" "$2"
}

plat_clone_tree() { # <source> <destination>
    run_checked /bin/cp -a --reflink=auto "$1" "$2"
    echo "  Copied $1 -> $2"
}

# The NEEDED entries of an ELF file, one per line
plat_binary_deps() { # <file>
    /usr/bin/readelf -d "$1" 2>/dev/null | /usr/bin/sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'
}

plat_toolchain_inputs() {
    local cc_path="$(command -v cc 2>/dev/null)"
    if [ -n "$cc_path" ]; then
        /usr/bin/readlink -f "$cc_path"
    fi
    # A cross build's compiler too: it makes every target object; and the Python it runs, so a
    # cached configure does not survive another one
    if [ -n "$PLAT_CROSS_TRIPLE" ]; then
        /usr/bin/readlink -f "/usr/bin/${PLAT_CROSS_TRIPLE}-gcc"
        local build_python="$(plat_cross_build_python)"
        [ -n "$build_python" ] || exit 1
        /usr/bin/readlink -f "$build_python"
    fi
}

# The replay engine runs this build on Linux too (replay 3.0 builds there with Swift 6.2 or newer)
plat_replay_supported() {
    return 0
}

# --- tools ------------------------------------------------------------------------

# patchelf, from the pinned GitHub release, into build/tools/bin: the tarball is checked and
# unpacked on every run, so the binary used is always the pinned one (some patchelf versions
# damaged binaries; one on PATH could be any version). PYEMBED_PATCHELF=<path> uses another
# patchelf instead, deliberately.
# Also checks the tools and settings the post-processing and verification rely on: without file,
# readelf or objdump every ELF check skips every file and passes.
PATCHELF=""
plat_prepare_tools() {
    local tool
    for tool in /usr/bin/file /usr/bin/readelf /usr/bin/objdump /usr/bin/strip /usr/bin/sha256sum; do
        [ -x "$tool" ] || fail "$tool is missing (packages file, binutils, coreutils); the build needs it"
    done
    if ! [[ "$GLIBC_FLOOR" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        fail "GLIBC_FLOOR must be a version such as 2.41, not \"$GLIBC_FLOOR\""
    fi
    if [ -n "${PYEMBED_PATCHELF:-}" ]; then
        [ -x "$PYEMBED_PATCHELF" ] || fail "PYEMBED_PATCHELF is not an executable: $PYEMBED_PATCHELF"
        PATCHELF="$PYEMBED_PATCHELF"
        echo "  patchelf: $PATCHELF (PYEMBED_PATCHELF)"
        return 0
    fi
    local tools_bin="${BUILD_ROOT}/tools/bin"
    local machine="$(plat_machine_arch)"
    local expected_var="PATCHELF_SHA256_${machine}"
    local expected="${!expected_var:-}"
    [ -n "$expected" ] || fail "no pinned patchelf for $machine"
    local tarball="$DOWNLOAD_DIR/patchelf-${PATCHELF_VERSION}-${machine}.tar.gz"
    plat_fetch_verified "https://github.com/NixOS/patchelf/releases/download/${PATCHELF_VERSION}/patchelf-${PATCHELF_VERSION}-${machine}.tar.gz" "$tarball" "$expected"
    local unpack="${BUILD_ROOT}/tools/patchelf-${PATCHELF_VERSION}"
    /bin/rm -rf "$unpack"
    /bin/mkdir -p "$unpack" "$tools_bin" || fail "cannot make $tools_bin"
    run_checked /usr/bin/tar xzf "$tarball" -C "$unpack"
    run_checked /bin/cp "$unpack/bin/patchelf" "$tools_bin/patchelf"
    PATCHELF="$tools_bin/patchelf"
}

# Downloads <url> to <file> unless it is there, and checks its SHA-256 either way
plat_fetch_verified() { # <url> <file> <sha256>
    /bin/mkdir -p "$(/usr/bin/dirname "$2")"
    if [ ! -f "$2" ]; then
        download_to "$1" "$2" || fail "could not download $1"
    fi
    local actual="$(/usr/bin/sha256sum "$2" | /usr/bin/awk '{print $1}')"
    if [ "$actual" != "$3" ]; then
        /bin/rm -f "$2"
        fail "SHA-256 of $(/usr/bin/basename "$2") is $actual, expected $3 (the file was removed)"
    fi
    echo "  Verified $(/usr/bin/basename "$2")"
}

# --- dependency builds --------------------------------------------------------

plat_dependency_build_environment() {
    export CFLAGS="-O2 -fPIC"
    if [ -n "$PLAT_CROSS_TRIPLE" ]; then
        # Every dependency's build takes its compiler and archiver from these (OpenSSL's Configure,
        # autoconf, zstd's make); zlib's configure also names its tools by CHOST
        export CC="/usr/bin/${PLAT_CROSS_TRIPLE}-gcc" CXX="/usr/bin/${PLAT_CROSS_TRIPLE}-g++"
        export AR="/usr/bin/${PLAT_CROSS_TRIPLE}-ar" RANLIB="/usr/bin/${PLAT_CROSS_TRIPLE}-ranlib"
        export STRIP="/usr/bin/${PLAT_CROSS_TRIPLE}-strip" CHOST="$PLAT_CROSS_TRIPLE"
    fi
}

plat_configure_openssl() { # <architecture> <install folder>
    echo "Configuring OpenSSL for linux-$1 (shared)..."
    run_checked "$OPENSSL_SRC/Configure" "linux-$1" shared --libdir=lib \
        --prefix="$2" --openssldir=/etc/ssl
}

# Not install_ssldirs: --openssldir is the system's /etc/ssl, which the build must not write
plat_openssl_install_targets() {
    echo "install_sw"
}

plat_merge_openssl() { # (one architecture: nothing to merge)
    return 0
}

plat_configure_xz() { # <architecture> <install folder>
    echo "Configuring xz for $1 (static only)..."
    run_checked "$XZ_SRC/configure" $(plat_configure_host_flag) \
        --prefix="$2" \
        --disable-shared \
        --enable-static \
        --with-pic \
        --disable-xz \
        --disable-xzdec \
        --disable-lzmadec \
        --disable-lzmainfo \
        --disable-scripts \
        --disable-doc
}

plat_merge_static_lib() { # (one architecture: nothing to merge)
    return 0
}

plat_build_zstd_lib() { # <architecture> <zstd lib folder>
    echo "Building libzstd.a for $1..."
    # BUILD_DIR is set here because zstd's makefile uses an inherited BUILD_DIR (a host build system
    # may export one) as its object folder, outside the source tree.
    run_checked /usr/bin/make -C "$2" -j"$BUILD_JOBS" libzstd.a-mt BUILD_DIR=obj/embedded CFLAGS="-O3 -fPIC"
}

# The files plat_build_extra_dependencies makes, one per line: a replay step's outputs, and inputs
# of configure_python
plat_extra_dependency_outputs() {
    local lib="${BUILD_FLAVOR_DIR}/deps-install/lib"
    # And their headers, which configure needs beside the libraries
    printf '%s\n' "$lib/libz.a" "$lib/libbz2.a" "$lib/libffi.a" "$lib/libsqlite3.a" "${BUILD_FLAVOR_DIR}/deps-install/include"
}

# zlib, bzip2, libffi and SQLite, static, into $LINUX_DEPS_INSTALL (macOS takes them from the SDK)
plat_build_extra_dependencies() {
    LINUX_DEPS_INSTALL="${BUILD_FLAVOR_DIR}/deps-install"
    local deps_src="${BUILD_FLAVOR_DIR}/deps-src"
    /bin/rm -rf "$LINUX_DEPS_INSTALL" "$deps_src"
    /bin/mkdir -p "$LINUX_DEPS_INSTALL/lib" "$LINUX_DEPS_INSTALL/include" "$deps_src" || fail "cannot make $LINUX_DEPS_INSTALL"

    echo
    echo "==== Building zlib, bzip2, libffi, SQLite as static libraries ===="
    echo

    local tarball

    tarball="$DOWNLOAD_DIR/zlib-${ZLIB_VERSION}.tar.gz"
    plat_fetch_verified "https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/zlib-${ZLIB_VERSION}.tar.gz" "$tarball" "$ZLIB_SHA256"
    /bin/mkdir -p "$deps_src/zlib" && run_checked /usr/bin/tar xzf "$tarball" -C "$deps_src/zlib" --strip-components=1
    (cd "$deps_src/zlib" && CFLAGS="-O2 -fPIC" run_checked ./configure --static --prefix="$LINUX_DEPS_INSTALL" \
        && run_checked /usr/bin/make -j"$BUILD_JOBS" && run_checked /usr/bin/make install) || fail "zlib build failed"

    tarball="$DOWNLOAD_DIR/bzip2-${BZIP2_VERSION}.tar.gz"
    plat_fetch_verified "https://sourceware.org/pub/bzip2/bzip2-${BZIP2_VERSION}.tar.gz" "$tarball" "$BZIP2_SHA256"
    /bin/mkdir -p "$deps_src/bzip2" && run_checked /usr/bin/tar xzf "$tarball" -C "$deps_src/bzip2" --strip-components=1
    # bzip2's Makefile names its own CC, AR and RANLIB: given on the command line, they win
    (cd "$deps_src/bzip2" && run_checked /usr/bin/make -j"$BUILD_JOBS" libbz2.a CFLAGS="-O2 -fPIC -D_FILE_OFFSET_BITS=64" \
        CC="${CC:-gcc}" AR="${AR:-ar}" RANLIB="${RANLIB:-ranlib}") || fail "bzip2 build failed"
    run_checked /bin/cp "$deps_src/bzip2/libbz2.a" "$LINUX_DEPS_INSTALL/lib/"
    run_checked /bin/cp "$deps_src/bzip2/bzlib.h" "$LINUX_DEPS_INSTALL/include/"

    tarball="$DOWNLOAD_DIR/libffi-${LIBFFI_VERSION}.tar.gz"
    plat_fetch_verified "https://github.com/libffi/libffi/releases/download/v${LIBFFI_VERSION}/libffi-${LIBFFI_VERSION}.tar.gz" "$tarball" "$LIBFFI_SHA256"
    /bin/mkdir -p "$deps_src/libffi" && run_checked /usr/bin/tar xzf "$tarball" -C "$deps_src/libffi" --strip-components=1
    (cd "$deps_src/libffi" && run_checked ./configure $(plat_configure_host_flag) --prefix="$LINUX_DEPS_INSTALL" --libdir="$LINUX_DEPS_INSTALL/lib" \
        --disable-shared --enable-static --with-pic --disable-docs \
        && run_checked /usr/bin/make -j"$BUILD_JOBS" && run_checked /usr/bin/make install) || fail "libffi build failed"

    tarball="$DOWNLOAD_DIR/sqlite-autoconf-${SQLITE_VERSION}.tar.gz"
    plat_fetch_verified "https://www.sqlite.org/${SQLITE_YEAR}/sqlite-autoconf-${SQLITE_VERSION}.tar.gz" "$tarball" "$SQLITE_SHA256"
    /bin/mkdir -p "$deps_src/sqlite" && run_checked /usr/bin/tar xzf "$tarball" -C "$deps_src/sqlite" --strip-components=1
    (cd "$deps_src/sqlite" && CFLAGS="-O2 -fPIC -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_JSON1 -DSQLITE_ENABLE_RTREE" \
        run_checked ./configure $(plat_configure_host_flag) --prefix="$LINUX_DEPS_INSTALL" --disable-shared --enable-static \
        && run_checked /usr/bin/make -j"$BUILD_JOBS" && run_checked /usr/bin/make install) || fail "SQLite build failed"
}

# --- Python configure ---------------------------------------------------------

# The build's OpenSSL folder as _ssl's and _hashlib's run path while building: configure's import
# check of the two modules needs it (without it they found no OpenSSL 4, or the system's 3.x, and
# were dropped). Post-processing then gives them $ORIGIN/../.. and the renamed libraries, and
# plat_strip_build_search_paths removes what still points into the build tree.
plat_python_openssl_rpath_flag() {
    echo "--with-openssl-rpath=auto"
}

# No deployment-target equivalent on Linux
plat_python_environment_flag() {
    return 0
}

# Library search folders for Python's configure and build: the static dependencies' lib folder
# (only .a files there). Configure's SQLite feature checks link "-lsqlite3" besides
# LIBSQLITE3_LIBS; without this they found only a build machine's libsqlite3-dev, and on a machine
# without it every check failed and _sqlite3 was left out (an x86_64 build in a clean Debian 13
# container, 2026-11-12).
plat_python_ldflags() {
    echo "-L${BUILD_FLAVOR_DIR}/deps-install/lib"
}

PLAT_PYTHON_CONFIGURE_FLAGS=()
plat_python_configure_arch_flags() {
    local d="${BUILD_FLAVOR_DIR}/deps-install"
    PLAT_PYTHON_CONFIGURE_FLAGS=(
        ZLIB_CFLAGS="-I$d/include" ZLIB_LIBS="$d/lib/libz.a"
        BZIP2_CFLAGS="-I$d/include" BZIP2_LIBS="$d/lib/libbz2.a"
        LIBFFI_CFLAGS="-I$d/include" LIBFFI_LIBS="$d/lib/libffi.a"
        LIBSQLITE3_CFLAGS="-I$d/include" LIBSQLITE3_LIBS="$d/lib/libsqlite3.a -lm"
        # Never built (plan 2.4): GPL, or display libraries; whatever -dev packages the machine has
        py_cv_module__tkinter=n/a py_cv_module_readline=n/a py_cv_module__gdbm=n/a py_cv_module__dbm=n/a
    )
    if [ -n "$PLAT_CROSS_TRIPLE" ]; then
        # A cross build: CPython runs a Python of the same version for this machine wherever the
        # build runs Python (plat_cross_build_python), and is told what it cannot test on the
        # target: Linux has /dev/ptmx, not /dev/ptc, and a working getaddrinfo (CPython's
        # cross-compiling notes give the same answers)
        local build_python="$(plat_cross_build_python)"
        [ -n "$build_python" ] || exit 1
        PLAT_PYTHON_CONFIGURE_FLAGS+=(
            --build="$(plat_machine_arch)-linux-gnu" --host="$PLAT_CROSS_TRIPLE" --with-build-python="$build_python"
            ac_cv_file__dev_ptmx=yes ac_cv_file__dev_ptc=no ac_cv_buggy_getaddrinfo=no
        )
    fi
}

# The Python of this machine a cross build runs (configure's --with-build-python): PYEMBED_BUILD_PYTHON,
# else the native build's own, in its build tree after a replay build, else in its default output
# folder (a sequential build moves it there). Fails, saying where it looked, when there is none.
plat_cross_build_python() {
    local native_install="${BUILD_ROOT}/python-${VERSION}-$(plat_machine_arch)/install/bin/python${MAJOR_MINOR}"
    local native_output="${START_DIR}/Python-${VERSION}-$(plat_machine_arch)/bin/python${MAJOR_MINOR}"
    local build_python
    if [ -n "${PYEMBED_BUILD_PYTHON:-}" ]; then
        build_python="$PYEMBED_BUILD_PYTHON"
    elif [ -x "$native_install" ]; then
        build_python="$native_install"
    else
        build_python="$native_output"
    fi
    [ -x "$build_python" ] || fail "a cross build needs Python $VERSION for this machine at $native_install or $native_output (PYEMBED_BUILD_PYTHON: ${PYEMBED_BUILD_PYTHON:-not set}): build it first (--arch=$(plat_machine_arch), default --output) or set PYEMBED_BUILD_PYTHON"
    echo "$build_python"
}

# --- post-processing ------------------------------------------------------------

# The interpreter finds libpython beside it: DT_RPATH (not RUNPATH), which LD_LIBRARY_PATH cannot
# override, so another libpython of the same name cannot be loaded under it
plat_relocate_libpython() {
    local exe="$INSTALL_DIR/bin/python${MAJOR_MINOR}"
    echo "  Setting the run path of bin/python${MAJOR_MINOR}"
    run_checked "$PATCHELF" --force-rpath --set-rpath '$ORIGIN/../lib' "$exe"
}

# The shared object version of the OpenSSL being bundled: its major version since 3.0
plat_openssl_so_version() {
    local so_version="${OPENSSL_VERSION%%.*}"
    # A replay step is handed only the versions it reads: then the built library tells
    # (libssl.so -> libssl.so.4)
    if ! [[ "$so_version" =~ ^[0-9]+$ ]] && [ -L "${OPENSSL_INSTALL:-}/lib/libssl.so" ]; then
        local target="$(/usr/bin/readlink "$OPENSSL_INSTALL/lib/libssl.so")"
        so_version="${target##*.so.}"
    fi
    if ! [[ "$so_version" =~ ^[0-9]+$ ]]; then
        fail "no OpenSSL version to name its libraries by: \"$OPENSSL_VERSION\""
    fi
    echo "$so_version"
}

# Copies OpenSSL's libraries in under their renamed names, each naming the other by its new name
plat_install_openssl_libs() {
    /bin/mkdir -pv "$INSTALL_DIR/lib"
    local lib="$INSTALL_DIR/lib"
    local so_version
    so_version="$(plat_openssl_so_version)" || exit 1
    local ssl_file="$(plat_shared_lib_file libssl)"
    local crypto_file="$(plat_shared_lib_file libcrypto)"
    run_checked /bin/cp -v "$OPENSSL_INSTALL/lib/libssl.so.$so_version" "$lib/$ssl_file"
    run_checked /bin/cp -v "$OPENSSL_INSTALL/lib/libcrypto.so.$so_version" "$lib/$crypto_file"
    "$(plat_strip_tool)" --strip-unneeded "$lib/$ssl_file" "$lib/$crypto_file"
    run_checked "$PATCHELF" --set-soname "$ssl_file" "$lib/$ssl_file"
    run_checked "$PATCHELF" --set-soname "$crypto_file" "$lib/$crypto_file"
    run_checked "$PATCHELF" --replace-needed "libcrypto.so.$so_version" "$crypto_file" "$lib/$ssl_file"
    run_checked "$PATCHELF" --force-rpath --set-rpath '$ORIGIN' "$lib/$ssl_file"
    run_checked "$PATCHELF" --remove-rpath "$lib/$crypto_file"
}

# _ssl and _hashlib load the renamed libraries from lib/ (two folders up from lib-dynload)
plat_relocate_ssl_extensions() {
    local dynload_dir="$INSTALL_DIR/lib/python${MAJOR_MINOR}/lib-dynload"
    local so_version
    so_version="$(plat_openssl_so_version)" || exit 1
    local ssl_file="$(plat_shared_lib_file libssl)"
    local crypto_file="$(plat_shared_lib_file libcrypto)"
    local ext
    for ext in "$dynload_dir"/_ssl*.so "$dynload_dir"/_hashlib*.so; do
        [ -f "$ext" ] || continue
        echo "  Processing extension: $(/usr/bin/basename "$ext")"
        run_checked "$PATCHELF" --replace-needed "libssl.so.$so_version" "$ssl_file" "$ext"
        run_checked "$PATCHELF" --replace-needed "libcrypto.so.$so_version" "$crypto_file" "$ext"
        run_checked "$PATCHELF" --force-rpath --set-rpath '$ORIGIN/../..' "$ext"
    done
}

# Removes the run paths that point into the build tree from every ELF file
plat_strip_build_search_paths() {
    local removed=0
    local binary entry
    local candidates=$(/usr/bin/find "$INSTALL_DIR" -type f \( -name '*.so' -o -name '*.so.*' -o -perm -u+x \))
    while IFS= read -r binary; do
        [ -z "$binary" ] && continue
        /usr/bin/file -b "$binary" 2>/dev/null | /usr/bin/grep -q '^ELF' || continue
        local paths="$("$PATCHELF" --print-rpath "$binary" 2>/dev/null)"
        [ -z "$paths" ] && continue
        local kept=""
        # Split on ":" only (an unquoted $paths would also expand "*", "?" and "[" as file names)
        local -a entries
        IFS=':' read -r -a entries <<< "$paths"
        for entry in ${entries[@]+"${entries[@]}"}; do
            case "$entry" in
                "$BUILD_ROOT"*) removed=$((removed + 1)) ;;
                *) kept="${kept:+$kept:}$entry" ;;
            esac
        done
        if [ "$kept" != "$paths" ]; then
            echo "  $(/usr/bin/basename "$binary"): run path $paths -> ${kept:-(none)}"
            if [ -n "$kept" ]; then
                run_checked "$PATCHELF" --force-rpath --set-rpath "$kept" "$binary"
            else
                run_checked "$PATCHELF" --remove-rpath "$binary"
            fi
        fi
    done <<< "$candidates"
    echo "  Removed $removed build-tree run path entries"
}

# The certificate hook (plan 2.8): no certifi on Linux; OpenSSL's default store is /etc/ssl
# (--openssldir); where the system has no /etc/ssl/cert.pem (Debian, Fedora, RHEL) a start-up file
# points SSL_CERT_FILE at its bundle (platform/linux_pyembed_ca.py)
plat_post_install_modules() {
    echo
    echo "==== Installing the certificate location hook ===="
    echo
    local site="$INSTALL_DIR/lib/python${MAJOR_MINOR}/site-packages"
    /bin/mkdir -p "$site" || fail "cannot make $site"
    run_checked /bin/cp "$PLAT_FILES_DIR/linux_pyembed_ca.py" "$site/_pyembed_ca.py"
    # Both start-up files: Python before 3.15 runs the .pth import line; 3.15 and later run the
    # .start entry point and skip the .pth import line it matches (PEP 829, which deprecates .pth
    # import lines and ignores them from 3.18). The function is safe to call twice.
    printf 'import _pyembed_ca\n' > "$site/_pyembed_ca.pth" || fail "cannot write the certificate hook"
    printf '_pyembed_ca:_point_at_system_bundle\n' > "$site/_pyembed_ca.start" || fail "cannot write the certificate hook"
    echo "  Wrote _pyembed_ca.py, _pyembed_ca.pth and _pyembed_ca.start"
}

plat_strip_debug_symbols() {
    echo "  From python${MAJOR_MINOR} tool"
    "$(plat_strip_tool)" --strip-all "$INSTALL_DIR/bin/python${MAJOR_MINOR}"
    echo "  From all shared libraries"
    /usr/bin/find "$INSTALL_DIR" -type f \( -name "*.so" -o -name "*.so.*" \) -exec "$(plat_strip_tool)" --strip-unneeded {} \;
}

# --- verification ---------------------------------------------------------------

# Every ELF file is for the build's machine (the target's in a cross build) and needs no glibc
# newer than the floor
plat_verify_binaries() {
    echo
    echo "==== Verifying ELF machine and glibc floor ($GLIBC_FLOOR) ===="
    echo
    local machine="$(plat_built_arch)"
    local expect
    case "$machine" in
        aarch64) expect="AArch64" ;;
        x86_64) expect="X86-64" ;;
        *) expect="$machine" ;;
    esac
    local failed=0
    local newest_overall=""
    local binary
    local candidates=$(/usr/bin/find "$FINAL_DIR" -type f \( -name '*.so' -o -name '*.so.*' -o -perm -u+x \))
    while IFS= read -r binary; do
        [ -z "$binary" ] && continue
        /usr/bin/file -b "$binary" 2>/dev/null | /usr/bin/grep -q '^ELF' || continue
        local header=$(/usr/bin/readelf -h "$binary" 2>/dev/null | /usr/bin/sed -n 's/^ *Machine: *//p')
        case "$header" in
            *"$expect"*) ;;
            *) echo "  ${RED}FAIL${RESET}: ${binary#"$FINAL_DIR"/} is for $header"; failed=$((failed + 1)) ;;
        esac
        local highest=$(/usr/bin/objdump -T "$binary" 2>/dev/null | /usr/bin/grep -o 'GLIBC_[0-9.]*' | /usr/bin/sed 's/GLIBC_//' | /usr/bin/sort -uV | /usr/bin/tail -1)
        [ -z "$highest" ] && continue
        newest_overall=$(printf '%s\n%s\n' "$newest_overall" "$highest" | /usr/bin/sed '/^$/d' | /usr/bin/sort -V | /usr/bin/tail -1)
        if [ "$(printf '%s\n%s\n' "$GLIBC_FLOOR" "$highest" | /usr/bin/sort -V | /usr/bin/tail -1)" != "$GLIBC_FLOOR" ]; then
            echo "  ${RED}FAIL${RESET}: ${binary#"$FINAL_DIR"/} needs glibc $highest (floor $GLIBC_FLOOR)"
            failed=$((failed + 1))
        fi
    done <<< "$candidates"
    if [ "$failed" -gt 0 ]; then
        fail "$failed binary/binaries for another machine or above the glibc floor"
    fi
    echo "  ${GREEN}OK: every ELF file is $expect, the newest glibc needed is ${newest_overall:-none}${RESET}"
}

# The run paths and dependencies of <file> that name <build root>
plat_build_tree_references() { # <file> <build root>
    /usr/bin/file -b "$1" 2>/dev/null | /usr/bin/grep -q '^ELF' || return 0
    /usr/bin/readelf -d "$1" 2>/dev/null | /usr/bin/grep -E '\((NEEDED|RPATH|RUNPATH)\)' | /usr/bin/grep -F "$2"
    return 0
}

# The NEEDED entries of <file> that are neither in the distribution's lib/ (the bundled OpenSSL,
# libpython) nor on the system allowlist, one per line
plat_external_dependencies() { # <file>
    /usr/bin/file -b "$1" 2>/dev/null | /usr/bin/grep -q '^ELF' || return 0
    local dependency
    plat_binary_deps "$1" | while IFS= read -r dependency; do
        [ -z "$dependency" ] && continue
        case " $PLAT_SYSTEM_LIBRARIES " in
            *" $dependency "*) continue ;;
        esac
        case "$dependency" in
            libssl-pyembed.so.*|libcrypto-pyembed.so.*|libpython3*) continue ;;
        esac
        echo "$dependency"
    done
    return 0
}

plat_run_tests_extra() { # (one architecture: nothing more to run)
    return 0
}

# --- install_modules.sh -------------------------------------------------------

# One architecture per Linux build: never universal
plat_is_universal_python() { # <python folder> <major.minor>
    return 1
}

# No universal installs on Linux (no uPip, no delocate)
plat_prepare_universal_installs() { # <python folder> <major.minor>
    return 0
}

# Nothing to relocate: wheels' extension modules find their own libraries through $ORIGIN run
# paths (auditwheel's), and pip writes no absolute path into them
plat_relocate_installed_modules() { # <python folder>
    echo ""
    echo "Linux: installed modules keep their own \$ORIGIN run paths; nothing to relocate"
}

plat_strip_installed_modules() { # <python folder>
    echo "  From all .so files"
    /usr/bin/find "$1" -type f \( -name "*.so" -o -name "*.so.*" \) -exec echo "  Stripping {}" \; -exec "$(plat_strip_tool)" --strip-unneeded {} \;
}

# What a wheel may need from the system besides PLAT_SYSTEM_LIBRARIES: the manylinux policy's list
# (PEP 600; auditwheel does not bundle these), so pip's wheels pass
PLAT_WHEEL_SYSTEM_LIBRARIES="libstdc++.so.6 libz.so.1 libresolv.so.2 libnsl.so.1 libexpat.so.1"

# An installed module's NEEDED entries that are neither on the system allowlist, nor the
# distribution's own libraries, nor found through the file's own run path (a wheel's bundled
# libraries, as numpy.libs/ through $ORIGIN/../numpy.libs), one per line
plat_installed_module_dependencies() { # <file>
    # Without file or readelf every file would be skipped or show no NEEDED entry, and pass
    local tool
    for tool in /usr/bin/file /usr/bin/readelf; do
        if [ ! -x "$tool" ]; then
            echo "$tool(missing:-cannot-check;-install-the-file-and-binutils-packages)"
            return 0
        fi
    done
    /usr/bin/file -b "$1" 2>/dev/null | /usr/bin/grep -q '^ELF' || return 0
    local origin="${1%/*}"
    local run_path="$(/usr/bin/readelf -d "$1" 2>/dev/null | /usr/bin/sed -n 's/.*(\(RPATH\|RUNPATH\)).*\[\(.*\)\]/\2/p' | /usr/bin/head -n 1)"
    local -a folders=()
    if [ -n "$run_path" ]; then
        IFS=':' read -r -a folders <<< "$run_path"
    fi
    local dependency folder found
    plat_binary_deps "$1" | while IFS= read -r dependency; do
        [ -z "$dependency" ] && continue
        case " $PLAT_SYSTEM_LIBRARIES $PLAT_WHEEL_SYSTEM_LIBRARIES " in
            *" $dependency "*) continue ;;
        esac
        case "$dependency" in
            libssl-pyembed.so.*|libcrypto-pyembed.so.*|libpython3*) continue ;;
        esac
        found=0
        for folder in ${folders[@]+"${folders[@]}"}; do
            # Quoted replacement: bash 5.2 would put the matched text in place of an & in it
            folder="${folder//\$\{ORIGIN\}/"$origin"}"
            folder="${folder//\$ORIGIN/"$origin"}"
            if [ -e "$folder/$dependency" ]; then
                found=1
            fi
        done
        if [ "$found" -eq 0 ]; then
            echo "$dependency"
        fi
    done
    return 0
}

# OpenSSL's libraries as its own build installs them (libssl.so.N): build_openssl's outputs in
# the replay playlist (the renamed copies exist only after post-processing)
plat_openssl_build_lib_file() { # <libssl or libcrypto>
    echo "$1.so.$(plat_openssl_so_version)"
}
