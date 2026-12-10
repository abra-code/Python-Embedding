#!/bin/bash
# platform/darwin.sh - the macOS side of the platform layer (sourced by platform/platform.sh).
#
# Universal (x86_64 + arm64) Mach-O builds: lipo merges, install names relative to
# @executable_path, the macOS deployment target and Rosetta. The bodies are the ones
# build-embedded-python.sh had inline before the layer existed; the output must stay identical.
#
# Globals read: ARCH, MAJOR_MINOR, INSTALL_DIR, OPENSSL_INSTALL, OPENSSL_BUILD, OPENSSL_SRC,
# XZ_SRC, BUILD_ROOT, FINAL_DIR, RED, GREEN, RESET. Helpers called: run_checked, fail.

# This layer's folder (platform.sh unsets its own variable once loaded): the delocate patch
# (darwin_delocate_lipo_patch.py) and the run path reader (darwin_lc_rpaths.awk) are read from here
PLAT_FILES_DIR="$_plat_dir"

# The macOS release the distribution runs on, at least
MACOSX_DEPLOYMENT_TARGET="11.0"

# False: --glibc-floor is Linux's; macOS ignores it, and its replay steps are not handed it, so
# the option does not change their cache identity
plat_uses_glibc_floor() {
    return 1
}

# False: the macOS build installs certifi (and universalPip for universal builds) from PyPI
plat_supports_offline() {
    return 1
}
plat_offline_limitation() {
    echo "the macOS build installs certifi and universalPip from PyPI"
}

# --- architectures ----------------------------------------------------------

plat_default_arch() {
    echo "universal"
}

# The architecture of a finished distribution, as --arch names it (verify_distribution.sh):
# universal when its interpreter holds both, else the one it holds; nothing when it has none
plat_distribution_arch() { # <python folder>
    local archs="$(/usr/bin/lipo -archs "$1/bin/python3" 2>/dev/null)"
    # Each name matched on its own: "x86_64 arm64" shares one space between the two, so a single
    # pattern of " x86_64 " then " arm64 " never matches it
    local has_arm64=false has_x86_64=false
    case " $archs " in *" arm64 "*) has_arm64=true ;; esac
    case " $archs " in *" x86_64 "*) has_x86_64=true ;; esac
    if $has_arm64 && $has_x86_64; then
        echo "universal"
    elif $has_arm64; then
        echo "arm64"
    elif $has_x86_64; then
        echo "x86_64"
    fi
}

# The tools the checks of verify_lib.sh rely on (verify_distribution.sh): without the command line
# tools /usr/bin/otool is a stub that prints nothing, and every dependency check passes
plat_check_verify_tools() {
    /usr/bin/otool -h /usr/bin/true > /dev/null 2>&1
    local status=$?
    if [ "$status" -ne 0 ]; then
        fail "/usr/bin/otool does not run (install the Xcode command line tools); the checks need it"
    fi
}

plat_validate_arch() { # <arch>
    case "$1" in
        universal|arm64|x86_64) ;;
        *) echo "Invalid ARCH: $1 (must be universal, arm64, or x86_64)"; exit 1 ;;
    esac
}

# The architectures a dependency is built for, one per line, in merge order
plat_target_archs() { # <arch>
    if [ "$1" = "universal" ]; then
        echo "x86_64"
        echo "arm64"
    elif [ "$1" = "arm64" ]; then
        echo "arm64"
    else
        echo "x86_64"
    fi
}

# --- file names -------------------------------------------------------------

# A shared library's file name in the finished distribution: libssl, libcrypto
plat_shared_lib_file() { # <base name>
    echo "${1}.dylib"
}

plat_libpython_file() { # <major.minor>
    echo "libpython${1}.dylib"
}

# The config folder deployment_cleanup removes
plat_config_dir_name() { # <major.minor>
    echo "config-${1}-darwin"
}

# --- small operations ---------------------------------------------------------

plat_sed_in_place() { # <sed expression> <file>
    /usr/bin/sed -i '' "$1" "$2"
}

# Copies a tree, cloning it where the file system can (APFS), else a full copy
plat_clone_tree() { # <source> <destination>
    if /bin/cp -Rc "$1" "$2" 2>/dev/null; then
        echo "  Cloned $1 -> $2 (copy-on-write)"
    else
        # Not APFS, or a filesystem that cannot clone: fall back to a deep copy.
        # ditto is used rather than cp -R because it carries symlinks, modes and
        # extended attributes across without further flags.
        echo "  Clone unavailable - performing a full copy"
        run_checked /usr/bin/ditto "$1" "$2"
    fi
}

# The dependency lines of a binary (its install name and the libraries it loads)
plat_binary_deps() { # <file>
    /usr/bin/otool -L "$1"
}

# The compiler files a toolchain upgrade changes, for replay's inputs, one per line
plat_toolchain_inputs() {
    # The real compiler behind /usr/bin/clang, which is only a stub that does
    # not change when Xcode does. Declaring it makes a toolchain upgrade
    # invalidate everything compiled with the previous one.
    local clang_path=$(/usr/bin/xcrun --find clang 2>/dev/null)
    if [ -n "$clang_path" ] && [ -f "$clang_path" ]; then
        echo "$clang_path"
    fi
}

# The replay engine runs this build on macOS
plat_replay_supported() {
    return 0
}

# No tools to fetch: the Xcode command line tools have them all
plat_prepare_tools() {
    return 0
}

# --- dependency builds --------------------------------------------------------

# zlib, bzip2, libffi and SQLite come from the SDK on macOS
plat_build_extra_dependencies() {
    return 0
}

# Nothing built by plat_build_extra_dependencies, so no replay step for it
plat_extra_dependency_outputs() {
    return 0
}

# OpenSSL's make targets that install it (its configuration folder is inside the build tree)
plat_openssl_install_targets() {
    echo "install_sw install_ssldirs"
}

# The environment every dependency build compiles in
plat_dependency_build_environment() {
    export MACOSX_DEPLOYMENT_TARGET
}

# Configures OpenSSL for one architecture, in the current folder
plat_configure_openssl() { # <architecture> <install folder>
    local config_target
    if [ "$1" = "arm64" ]; then
        config_target="darwin64-arm64-cc"
    else
        config_target="darwin64-x86_64-cc"
    fi

    echo "Configuring OpenSSL for $1 (shared)..."
    run_checked "$OPENSSL_SRC/Configure" $config_target shared no-asm \
        --prefix="$2" --openssldir="$2/ssl"
}

# Merges the per-architecture OpenSSL libraries into $OPENSSL_INSTALL (universal only)
plat_merge_openssl() { # <first arch install> <second arch install>
    if [ "$ARCH" = "universal" ]; then
        echo "Creating universal dylibs via lipo..."
        run_checked /usr/bin/lipo -create \
            "${1}/lib/libssl.dylib" \
            "${2}/lib/libssl.dylib" \
            -output "$OPENSSL_INSTALL/lib/libssl.dylib"

        run_checked /usr/bin/lipo -create \
            "${1}/lib/libcrypto.dylib" \
            "${2}/lib/libcrypto.dylib" \
            -output "$OPENSSL_INSTALL/lib/libcrypto.dylib"
    fi
}

# Configures xz (liblzma, static only) for one architecture, in the current folder
plat_configure_xz() { # <architecture> <install folder>
    echo "Configuring xz for $1 (static only)..."
    CC="/usr/bin/clang -arch $1" \
    run_checked "$XZ_SRC/configure" \
        --prefix="$2" \
        --disable-shared \
        --enable-static \
        --with-pic \
        --disable-xz \
        --disable-xzdec \
        --disable-lzmadec \
        --disable-lzmainfo \
        --disable-scripts \
        --disable-doc \
        --host="$1-apple-darwin"
}

# Merges the per-architecture static library into <output> (universal only)
plat_merge_static_lib() { # <output> <first> <second>
    if [ "$ARCH" = "universal" ]; then
        echo "Creating universal static library via lipo..."
        /usr/bin/lipo -create "$2" "$3" -output "$1"
    fi
}

# Builds zstd's static library for one architecture, in its lib folder (a copy of the source per
# architecture: zstd builds inside its tree). The "-mt" target: zstd's static library is otherwise
# single-threaded, and compression.zstd then refuses nb_workers above 0.
plat_build_zstd_lib() { # <architecture> <zstd lib folder>
    echo "Building libzstd.a for $1..."
    # BUILD_DIR is set here because Xcode exports BUILD_DIR to script phases, and zstd's makefile
    # uses it as its object folder: every architecture then shared one folder outside the source tree.
    run_checked /usr/bin/make -C "$2" -j"$BUILD_JOBS" libzstd.a-mt BUILD_DIR=obj/embedded \
        CC="/usr/bin/clang -arch $1" CFLAGS="-O3 -fPIC -mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}"
}

# --- Python configure ---------------------------------------------------------

# Python's configure flags that differ by system, each printed by its own function so the caller
# keeps them where they always were in the argument list (configure records the list in the
# distribution's sysconfig data). The architecture flags go in PLAT_PYTHON_CONFIGURE_FLAGS (bash
# 3.2 has no array references, so the caller copies them from there).
plat_python_openssl_rpath_flag() {
    echo "--with-openssl-rpath=auto"
}

plat_python_environment_flag() {
    echo "MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET}"
}

# PGO always: a macOS build runs on a machine that runs both of its architectures
plat_python_pgo_flag() {
    echo "--enable-optimizations"
}

# The built interpreter always runs here (a universal one natively or under Rosetta)
plat_runs_built_python() {
    return 0
}

# No extra library search folders on macOS: zlib, bzip2, libffi and SQLite come from the SDK
plat_python_ldflags() {
    return 0
}

PLAT_PYTHON_CONFIGURE_FLAGS=()
plat_python_configure_arch_flags() {
    PLAT_PYTHON_CONFIGURE_FLAGS=()
    if [ "$ARCH" = "universal" ]; then
        PLAT_PYTHON_CONFIGURE_FLAGS+=(--enable-universalsdk --with-universal-archs=universal2)
        echo "Configuring Python for universal2"
    else
        # Detect the build machine architecture
        local build_arch=$(/usr/bin/uname -m)

        if [ "$build_arch" != "$ARCH" ]; then
            echo "Building single $ARCH architecture on $build_arch machine is not supported. Build 'universal' instead"
        fi
    fi
}

# --- post-processing ------------------------------------------------------------

# Gives libpython an install name relative to the interpreter, and the interpreter the matching
# load command
plat_relocate_libpython() {
    local lib_name="libpython${MAJOR_MINOR}.dylib"
    local lib_path="lib/${lib_name}"
    local exe="bin/python${MAJOR_MINOR}"

    echo "  Setting ID on $lib_path"
    run_checked /usr/bin/install_name_tool -id "@executable_path/../lib/${lib_name}" "$INSTALL_DIR/$lib_path"

    echo "  Fixing load command in executable $INSTALL_DIR/$exe"
    run_checked /usr/bin/install_name_tool -change "$INSTALL_DIR/lib/${lib_name}" \
                               "@executable_path/../lib/${lib_name}" \
                               "$INSTALL_DIR/$exe"
}

# Copies the bundled OpenSSL libraries into the distribution, stripped, with relative install names
plat_install_openssl_libs() {
    /bin/mkdir -pv "$INSTALL_DIR/lib"
    echo "  Copying libssl.dylib and libcrypto.dylib"
    run_checked /bin/cp -v "$OPENSSL_INSTALL/lib/libssl.dylib" "$OPENSSL_INSTALL/lib/libcrypto.dylib" "$INSTALL_DIR/lib/"

    cd "$INSTALL_DIR/lib" || fail "cannot enter $INSTALL_DIR/lib"
    echo "  Stripping debug symbols from dylibs"
    /usr/bin/strip -x -v libssl.dylib libcrypto.dylib

    # An install name that did not get rewritten is the difference between a
    # relocatable distribution and one that only works on this machine, so these
    # are fatal rather than best-effort.
    echo "  Setting relative install names"
    run_checked /usr/bin/install_name_tool -id "@executable_path/../lib/libssl.dylib" libssl.dylib
    run_checked /usr/bin/install_name_tool -id "@executable_path/../lib/libcrypto.dylib" libcrypto.dylib

    echo "  Fixing all libcrypto references in libssl.dylib"
    local crypto_refs=$( /usr/bin/otool -L libssl.dylib | /usr/bin/awk '/libcrypto/ {print $1}' )

    if [ -n "$crypto_refs" ]; then
        local crypto_ref
        while IFS= read -r crypto_ref; do
            [ -z "$crypto_ref" ] && continue
            echo "    Changing: $crypto_ref -> @executable_path/../lib/libcrypto.dylib"
            /usr/bin/install_name_tool -change "$crypto_ref" "@executable_path/../lib/libcrypto.dylib" libssl.dylib
        done <<< "$crypto_refs"
    fi
}

# Points _ssl and _hashlib at the bundled OpenSSL libraries
plat_relocate_ssl_extensions() {
    local dynload_dir="$INSTALL_DIR/lib/python${MAJOR_MINOR}/lib-dynload"
    cd "$dynload_dir" || fail "cannot enter $dynload_dir"

    # Find all potential old OpenSSL paths from the build
    local old_ssl_paths=$( /usr/bin/find "$OPENSSL_BUILD" -name 'libssl*.dylib' 2>/dev/null | /usr/bin/sort -u )

    local old_crypto_paths=$( /usr/bin/find "$OPENSSL_BUILD" -name 'libcrypto*.dylib' 2>/dev/null | /usr/bin/sort -u )

    if [ -z "$old_ssl_paths" ] && [ -z "$old_crypto_paths" ]; then
        echo "  No build-time OpenSSL dylibs found - nothing to relocate"
        return 0
    fi

    local ext
    local old_path
    for ext in _ssl*.so _hashlib*.so; do
        [ -f "$ext" ] || continue

        echo "  Processing extension: $ext"

        # Fix all libssl references
        if [ -n "$old_ssl_paths" ]; then
            while IFS= read -r old_path; do
                [ -z "$old_path" ] && continue
                local has_ref=$( /usr/bin/otool -L "$ext" | /usr/bin/grep -F "$old_path" || echo "" )

                if [ -n "$has_ref" ]; then
                    echo "    Changing libssl: $old_path -> @executable_path/../lib/libssl.dylib"
                    /usr/bin/install_name_tool -change "$old_path" "@executable_path/../lib/libssl.dylib" "$ext"
                fi
            done <<< "$old_ssl_paths"
        fi

        # Fix all libcrypto references
        if [ -n "$old_crypto_paths" ]; then
            while IFS= read -r old_path; do
                [ -z "$old_path" ] && continue
                local has_ref=$( /usr/bin/otool -L "$ext" | /usr/bin/grep -F "$old_path" || echo "" )

                if [ -n "$has_ref" ]; then
                    echo "    Changing libcrypto: $old_path -> @executable_path/../lib/libcrypto.dylib"
                    /usr/bin/install_name_tool -change "$old_path" "@executable_path/../lib/libcrypto.dylib" "$ext"
                fi
            done <<< "$old_crypto_paths"
        fi
    done
}

# Removes the run-time search paths (LC_RPATH) that point into the build tree
plat_strip_build_search_paths() {
    local binary rpath paths removed=0
    local candidates=$(/usr/bin/find "$INSTALL_DIR" -type f \( -name '*.dylib' -o -name '*.so' -o -perm -u+x \))

    while IFS= read -r binary; do
        [ -z "$binary" ] && continue
        /usr/bin/file "$binary" 2>/dev/null | /usr/bin/grep -q 'Mach-O' || continue

        # Each LC_RPATH prints as "path <value> (offset N)" below the command.
        paths=$(/usr/bin/otool -l "$binary" 2>/dev/null \
            | /usr/bin/grep -A2 'cmd LC_RPATH' \
            | /usr/bin/sed -n 's|^ *path \(.*\) (offset [0-9]*)$|\1|p' \
            | /usr/bin/sort -u)

        [ -z "$paths" ] && continue

        while IFS= read -r rpath; do
            [ -z "$rpath" ] && continue
            case "$rpath" in
                "$BUILD_ROOT"*)
                    echo "  $(/usr/bin/basename "$binary"): removing $rpath"
                    run_checked /usr/bin/install_name_tool -delete_rpath "$rpath" "$binary"
                    removed=$((removed + 1))
                    ;;
            esac
        done <<< "$paths"
    done <<< "$candidates"

    if [ "$removed" -eq 0 ]; then
        echo "  No build-tree rpaths found"
    else
        echo "  Removed $removed rpath entries"
    fi
}

# Modules installed into every distribution: certifi (macOS has no CA file OpenSSL can read), and
# universalPip for universal builds
plat_post_install_modules() {
    echo
    echo "==== Installing certifi for SSL certificate verification ===="
    echo

    # Fatal: shipping without certifi silently disables certificate verification
    # for anything that relies on it, and a transient PyPI failure would
    # otherwise be recorded by the cache as a completed post-processing step.
    # pip checks the servers' certificates on its own (through the system trust store), so it
    # needs no certifi to fetch certifi. Never pass --trusted-host here: it turns that check off
    # and lets anyone in the network path supply the modules that ship in the distribution.
    run_checked "${INSTALL_DIR}/bin/python${MAJOR_MINOR}" -m pip install --verbose certifi

	# For universal builds only: install universalPip to enable universal2 module installs later
     if [ "$ARCH" = "universal" ]; then
         echo ""
         echo "  universal build detected; installing universalPip (uPip) for universal2 pip installs"

         # Force regex to build universal2 before uPip (uPip depends on regex)
         echo "  Installing regex as universal2 first..."
         export ARCHFLAGS="-arch x86_64 -arch arm64"
         "${INSTALL_DIR}/bin/python${MAJOR_MINOR}" -m pip install --verbose --no-binary :all: --no-deps regex
         unset ARCHFLAGS

         "${INSTALL_DIR}/bin/python${MAJOR_MINOR}" -m pip install --verbose universalPip

        # Patch the broken uPip script (wrong import: uPip.cli instead of universalPip.cli)
        local upip_script="${INSTALL_DIR}/bin/uPip"
        if [ -f "$upip_script" ]; then
            echo "  Patching uPip script (fixing import from uPip.cli to universalPip.cli)"
            /usr/bin/sed -i '' 's/from uPip.cli/from universalPip.cli/' "$upip_script"
            # Optional: make it executable just in case
            /bin/chmod +x "$upip_script"
            echo "  Patch applied."
        else
            echo "  Warning: uPip script not found after install - skipping patch"
        fi
        plat_prepare_universal_installs "$INSTALL_DIR" "$MAJOR_MINOR" || fail "cannot patch delocate for Xcode 27's lipo"
    else
        echo "  Single-arch build, skipping universalPip installation"
    fi
}

plat_strip_debug_symbols() {
    echo "  From python${MAJOR_MINOR} tool"
    /usr/bin/strip -x -v "$INSTALL_DIR/bin/python${MAJOR_MINOR}"

    echo "  From all .dylib and .so files"
    /usr/bin/find "$INSTALL_DIR" -type f \( -name "*.dylib" -o -name "*.so" \) -exec echo "  Stripping {}" \; -exec /usr/bin/strip -x {} \;
}

# --- verification ---------------------------------------------------------------

# Every Mach-O file in the finished distribution carries both architectures (universal only)
plat_verify_binaries() {
    local target_dir="$FINAL_DIR"

    if [ "$ARCH" != "universal" ]; then
        echo
        echo "  Skipping universal binary verification for single-architecture build"
        echo
        return 0
    fi

    echo
    echo "==== Verifying all binaries are universal (arm64 + x86_64) ===="
    echo

    local failed=0
    local total=0
    local binary file_info

    local executable_files=$(/usr/bin/find "$target_dir" -type f \( -name '*.dylib' -o -name '*.so' -o -perm -u+x \))

    while IFS= read -r binary; do
        [ -z "$binary" ] && continue
        total=$((total + 1))

        file_info=$(/usr/bin/file "$binary" 2>/dev/null)

        is_mach_o=$(echo "$file_info" | /usr/bin/grep -c "Mach-O")
        if [ "$is_mach_o" -eq 0 ]; then
            continue
        fi

        is_universal=$(echo "$file_info" | /usr/bin/grep -c "Mach-O.*universal")
        if [ "$is_universal" -eq 0 ]; then
            echo "  ${RED}FAIL${RESET}: $binary - not universal"
            failed=$((failed + 1))
            continue
        fi

        has_arm64=$(echo "$file_info" | /usr/bin/grep -c "arm64")
        has_x86_64=$(echo "$file_info" | /usr/bin/grep -c "x86_64")
        if [ "$has_arm64" -eq 0 ] || [ "$has_x86_64" -eq 0 ]; then
            echo "  ${RED}FAIL${RESET}: $binary - missing architectures"
            failed=$((failed + 1))
        fi
    done <<< "$executable_files"

    echo
    if [ $failed -gt 0 ]; then
        echo "  ${RED}Verification FAILED: $failed universal binary issues found${RESET}"
        exit 1
    else
        echo "  ${GREEN}All Mach-O binaries verified as universal (arm64 + x86_64)${RESET}"
    fi
}

# Prints the load commands of <file> that name <build root>: dependencies and install names, then
# run-time search paths prefixed "    LC_RPATH ". Prints nothing for a file that is not Mach-O.
plat_build_tree_references() { # <file> <build root>
    /usr/bin/file "$1" 2>/dev/null | /usr/bin/grep -q 'Mach-O' || return 0

    local refs rpaths
    # Dependencies and install names. Only indented lines are examined:
    # otool prints an unindented header per architecture slice naming the
    # file itself, which would match whenever --output puts the finished
    # distribution underneath the build root.
    refs=$(/usr/bin/otool -L "$1" 2>/dev/null \
        | /usr/bin/grep -E '^[[:space:]]' | /usr/bin/grep -F "$2")

    # Runtime search paths. otool -L does not print LC_RPATH at all, so a
    # check built only on it would miss the one load command this build is
    # actually in the habit of leaving behind.
    rpaths=$(/usr/bin/otool -l "$1" 2>/dev/null \
        | /usr/bin/grep -A2 'cmd LC_RPATH' \
        | /usr/bin/sed -n 's|^ *path \(.*\) (offset [0-9]*)$|\1|p' \
        | /usr/bin/grep -F "$2")

    [ -n "$refs" ] && echo "$refs"
    [ -n "$rpaths" ] && echo "$rpaths" | /usr/bin/sed 's|^|    LC_RPATH |'
    return 0
}

# Prints the dependencies of <file> that are neither in the distribution (@executable_path,
# @loader_path, @rpath) nor the system's (/usr/lib, /System), one per line; nothing for a file that
# is not Mach-O, or one whose dependencies are all fine. The file's own install name (the first
# entry of a library) names itself and is skipped. An @rpath dependency is judged by the file's
# run paths: each one outside the distribution and the system is printed as "LC_RPATH <path>".
plat_external_dependencies() { # <file>
    /usr/bin/file "$1" 2>/dev/null | /usr/bin/grep -q 'Mach-O' || return 0
    local own_id=$(/usr/bin/otool -D "$1" 2>/dev/null | /usr/bin/sed -n '2p')
    local dependencies=$(/usr/bin/otool -L "$1" 2>/dev/null \
        | /usr/bin/grep -E '^[[:space:]]' \
        | /usr/bin/awk '{print $1}' \
        | /usr/bin/sort -u)
    local dependency
    local rpath_dependencies=0
    while IFS= read -r dependency; do
        [ -z "$dependency" ] && continue
        [ -n "$own_id" ] && [ "$dependency" = "$own_id" ] && continue
        case "$dependency" in
            @rpath/*) rpath_dependencies=$((rpath_dependencies + 1)) ;;
            @executable_path/*|@loader_path/*|/usr/lib/*|/System/*) ;;
            *) echo "$dependency" ;;
        esac
    done <<< "$dependencies"
    # An @rpath dependency is only as good as the run paths it is looked up in: an absolute one
    # outside the system (a build machine's /opt/homebrew/opt/zstd/lib) loads there and nowhere
    # else. Run paths relative to the file (@loader_path, @executable_path) stay inside the
    # distribution. Only for a file that has @rpath dependencies: a run path nothing is looked up
    # in is never used (Pillow's wheels carry their CI machine's, /Users/runner/work/...). Each
    # LC_RPATH's "path" line, in every architecture slice.
    if [ "$rpath_dependencies" -eq 0 ]; then
        return 0
    fi
    /usr/bin/otool -l "$1" 2>/dev/null \
        | /usr/bin/awk -f "$PLAT_FILES_DIR/darwin_lc_rpaths.awk" \
        | /usr/bin/sort -u \
        | while IFS= read -r run_path; do
            case "$run_path" in
                @executable_path|@executable_path/*|@loader_path|@loader_path/*|/usr/lib|/usr/lib/*|/System|/System/*) ;;
                *) echo "LC_RPATH $run_path" ;;
            esac
        done
    return 0
}

# Runs the test script again where the system can run the other architecture (Rosetta)
plat_run_tests_extra() { # <python> <test script>
    if [ "$ARCH" = "universal" ]; then
        local build_arch=$(/usr/bin/uname -m)

        if [ "$build_arch" = "arm64" ]; then
            local is_rosetta_available=$(/usr/bin/arch -x86_64 /usr/bin/uname -m)
            if [ "$is_rosetta_available" = "x86_64" ]; then
                echo "  Executing Intel code under Rosetta to verify universal binary:"
                echo "  arch --x86_64 $1 $2"
                /usr/bin/arch --x86_64 "$1" "$2"
                local rosetta_exit=$?
                if [ $rosetta_exit -ne 0 ]; then
                    echo
                    echo "  ${RED}FATAL: sanity tests failed under Rosetta - see output above${RESET}"
                    exit 1
                fi
            fi
        fi
    fi
}

# --- install_modules.sh -------------------------------------------------------

# True when the distribution's libpython (else its interpreter) is a universal (fat) Mach-O file
plat_is_universal_python() { # <python folder> <major.minor>
    local main_binary="$1/lib/libpython$2.dylib"
    if [ ! -f "$main_binary" ]; then
        main_binary="$1/bin/python$2"
    fi
    if [ ! -f "$main_binary" ]; then
        return 1
    fi
    local main_info=$(/usr/bin/lipo -info "$main_binary" 2>&1)
    if echo "$main_info" | /usr/bin/grep -q "Architectures in the fat file"; then
        return 0
    fi
    return 1
}

# Readies uPip's universal2 installs: delocate (a universalPip dependency) fuses the two
# single-architecture wheels with lipo, and since Xcode 27 every fuse failed on the files that are
# not Mach-O (platform/darwin_delocate_lipo_patch.py says why), so uPip fell back to a source
# build, which meson packages (numpy) refuse for two architectures. Appends the patch to
# delocate/fuse.py once; nothing to do without delocate. Called by the build after it installs
# universalPip, and by install_modules.sh for a distribution built before this patch.
plat_prepare_universal_installs() { # <python folder> <major.minor>
    local fuse_file="$1/lib/python$2/site-packages/delocate/fuse.py"
    if [ ! -f "$fuse_file" ]; then
        return 0
    fi
    local patch_file="$PLAT_FILES_DIR/darwin_delocate_lipo_patch.py"
    if [ ! -f "$patch_file" ]; then
        echo "  ${RED}The delocate patch is missing: $patch_file${RESET}" >&2
        return 1
    fi
    local patched="$(/usr/bin/grep -c -F 'Python-Embedding: darwin_delocate_lipo_patch' "$fuse_file")"
    if [ -n "$patched" ] && [ "$patched" != "0" ]; then
        return 0
    fi
    echo "  Patching delocate for the lipo of Xcode 27 ($fuse_file)"
    /bin/cat "$patch_file" >> "$fuse_file"
    local append_status=$?
    if [ "$append_status" -ne 0 ]; then
        echo "  ${RED}Cannot append the delocate patch to $fuse_file${RESET}" >&2
        return 1
    fi
    return 0
}

# Absolute references into the distribution in installed .so and .dylib files become
# @executable_path-relative, so the distribution stays relocatable
plat_relocate_installed_modules() { # <python folder>
    local python_dir="$1"
    echo ""
    echo "Fixing absolute references in .so and .dylib linkage (recursive, only internal deps)..."
    echo ""

    local lib_root="$python_dir/lib"
    local changed=0

    local found_libraries=$(/usr/bin/find "$lib_root" -type f \( -name "*.so" -o -name "*.dylib" \))

    if [ -z "$found_libraries" ]; then
        echo "  No .so or .dylib files found."
        return
    fi

    local file
    while IFS= read -r file; do
        # Skip empty lines (in case find adds trailing newline)
        [ -z "$file" ] && continue

        local rel_path="${file#$python_dir/}"
        local file_name="${file##*/}"

        /usr/bin/install_name_tool -id "@executable_path/../$rel_path" "$file" 2>/dev/null

        local dependencies=$(/usr/bin/otool -L "$file" | /usr/bin/awk '/^[ \t]+[\/@]/ {print $1}')

        local dep
        while IFS= read -r dep; do
            [ -z "$dep" ] && continue
            if [[ "$dep" == "$python_dir/"* ]]; then
                local dep_rel="${dep#$python_dir/}"
                echo "  In $file_name: changing $dep to @executable_path/../$dep_rel"
                /usr/bin/install_name_tool -change "$dep" "@executable_path/../$dep_rel" "$file"
                ((changed++))
            fi
        done <<< "$dependencies"
    done <<< "$found_libraries"

    if ((changed == 0)); then
        echo "  No internal absolute paths needed fixing."
    else
        echo "  Fixed $changed internal linkage reference(s)."
    fi
}

plat_strip_installed_modules() { # <python folder>
    echo "  From all .dylib and .so files"
    /usr/bin/find "$1" -type f \( -name "*.dylib" -o -name "*.so" \) -exec echo "  Stripping {}" \; -exec /usr/bin/strip -x {} \;
    plat_resign_broken_signatures "$1"
}

# Relocation (install_name_tool) and strip keep the linker's own signature valid, but not one
# made with codesign: the files of uPip's fused universal2 wheels (delocate signs them ad hoc)
# were left with invalid signatures, which arm64 refuses to load. A file with a signature that no
# longer verifies, in any of its architectures, is signed ad hoc again. Unsigned slices (the
# build's own x86_64 ones) are no reason to sign, and an applet's own signing replaces all of it
# later. Run after the last step that changes the files.
plat_resign_broken_signatures() { # <python folder>
    echo "  Signing again what has a broken signature"
    local candidates="$(/usr/bin/find "$1" -type f \( -name "*.dylib" -o -name "*.so" \))"
    local file archs arch has_signature verify_status sign_status broken
    local resigned=0
    while IFS= read -r file; do
        [ -z "$file" ] && continue
        archs="$(/usr/bin/lipo -archs "$file" 2>/dev/null)"
        broken=0
        for arch in $archs; do
            /usr/bin/codesign --display --arch "$arch" "$file" >/dev/null 2>&1
            has_signature=$?
            if [ "$has_signature" -ne 0 ]; then
                continue
            fi
            /usr/bin/codesign --verify --arch "$arch" "$file" >/dev/null 2>&1
            verify_status=$?
            if [ "$verify_status" -ne 0 ]; then
                broken=1
            fi
        done
        if [ "$broken" -eq 1 ]; then
            /usr/bin/codesign --force --sign - "$file"
            sign_status=$?
            if [ "$sign_status" -ne 0 ]; then
                fail "cannot sign $file again (codesign status $sign_status)"
            fi
            resigned=$((resigned + 1))
        fi
    done <<< "$candidates"
    echo "  Signed again ad hoc: $resigned file(s)"
}

# An installed module's dependencies outside the distribution and the system, one per line: the
# same rule as the build's own files (plat_external_dependencies). A wheel's own libraries are
# found through @loader_path (delocate's .dylibs folders) and pass; a module built from source
# against a library elsewhere (Homebrew's /opt/homebrew/lib) does not, as it would not load on a
# Mac without that library.
plat_installed_module_dependencies() { # <file>
    plat_external_dependencies "$1"
}

# OpenSSL's libraries as its own build installs them: the same names as in the distribution
plat_openssl_build_lib_file() { # <libssl or libcrypto>
    plat_shared_lib_file "$1"
}
