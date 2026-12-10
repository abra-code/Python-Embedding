#!/bin/bash
# verify_lib.sh - the checks of a finished distribution, shared by build-embedded-python.sh (its
# verify step) and verify_distribution.sh (any copy, such as one inside an applet bundle).
#
# Sourced after platform/platform.sh. Globals read: FINAL_DIR (the distribution), ARCH, GLIBC_FLOOR
# (Linux), BUILD_ROOT (may be empty: the build-tree check is then skipped), VERIFY_REQUIRED_MODULES,
# RED, GREEN, RESET. Helper called: fail.

# This file's folder: test_custom_python.py is beside it
VERIFY_LIB_DIR="$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# The extension modules every distribution must have; _zstd is added by the caller when it was
# built (_lzma is required by default, since the build links liblzma unless --lzma-version=none)
VERIFY_BASE_MODULES="_ssl _hashlib _ctypes _sqlite3 _bz2 zlib _decimal pyexpat _elementtree _uuid"

verify_universal_binaries() {
    plat_verify_binaries
}

# Every binary depends only on the distribution itself and the system's own libraries
# (plat_external_dependencies says what is outside both). A dependency elsewhere loads on the
# build machine and nowhere else: _zstd linked Homebrew's libzstd that way, unnoticed, because
# verify_no_build_paths looks only for paths into the build tree.
verify_external_dependencies() {
    echo
    echo "==== Verifying binaries depend only on the distribution and the system ===="
    echo

    local offenders=0 binary outside
    local candidates=$(/usr/bin/find "$FINAL_DIR" -type f \( -name '*.dylib' -o -name '*.so' -o -name '*.so.*' -o -perm -u+x \))
    while IFS= read -r binary; do
        [ -z "$binary" ] && continue
        outside=$(plat_external_dependencies "$binary")
        if [ -n "$outside" ]; then
            echo "  ${RED}FAIL${RESET}: ${binary#"$FINAL_DIR"/} depends on:"
            echo "$outside" | /usr/bin/sed 's|^|    |'
            offenders=$((offenders + 1))
        fi
    done <<< "$candidates"

    if [ "$offenders" -gt 0 ]; then
        fail "$offenders binary/binaries depend on libraries outside the distribution and the system"
    fi
    echo "  ${GREEN}OK: every dependency is in the distribution or the system${RESET}"
}

# The extension modules a distribution must have: a module whose library configure did not find is
# left out with a single line in make's output (or falls back to pure Python, as _decimal did), so
# the build fails here instead. The modules are the caller's VERIFY_REQUIRED_MODULES (the base
# set, VERIFY_BASE_MODULES, plus the optional ones it built)
verify_required_modules() {
    echo
    echo "==== Verifying the required extension modules import ===="
    echo

    # A cross build's interpreter is for another machine: nothing of it can run here
    if ! plat_runs_built_python; then
        echo "  ${RED}SKIPPED${RESET}: a cross build ($(plat_built_arch) on $(plat_machine_arch)): the interpreter cannot run on this machine; run verify_distribution.sh on a machine of that architecture"
        return 0
    fi

    local modules="$VERIFY_REQUIRED_MODULES"
    # An empty list would pass with nothing checked
    if [ -z "$modules" ]; then
        fail "no required extension modules given (VERIFY_REQUIRED_MODULES is empty)"
    fi

    local python_bin="$FINAL_DIR/bin/python3"
    local missing="" module
    for module in $modules; do
        # -I: neither PYTHONPATH nor the current folder (a source tree's Modules/_decimal folder
        # imports as a namespace package) can stand in for a missing module
        "$python_bin" -I -c "import $module" > /dev/null 2>&1 || missing="$missing $module"
    done
    if [ -n "$missing" ]; then
        fail "required extension modules do not import:$missing"
    fi
    echo "  ${GREEN}OK:${RESET} $modules"
}

verify_python_symlinks() {
    echo
    echo "==== Verifying python3 symlink ===="
    echo

    local python3_link="$FINAL_DIR/bin/python3"

    if [ ! -e "$python3_link" ]; then
        echo "  ${RED}FATAL: python3 symlink not found at $python3_link${RESET}"
        echo "  Contents of $FINAL_DIR/bin/:"
        /bin/ls -la "$FINAL_DIR/bin/" 2>/dev/null || echo "  (bin/ directory not found)"
        exit 1
    fi

    if [ ! -x "$python3_link" ]; then
        echo "  ${RED}FATAL: $python3_link exists but is not executable${RESET}"
        exit 1
    fi

    echo "  ${GREEN}OK: python3 found at $python3_link${RESET}"
    /bin/ls -la "$python3_link"
}

# Nothing in the distribution may be writable by group or others, or setuid or setgid: it is
# copied into applets and installed for other accounts, and a file there that another account can
# write is code that account can change. Symbolic links are left out (their own mode is not used),
# and so are setuid and setgid on folders: on Linux a folder made inside a setgid folder is setgid
# too (it only passes the group on to new files), so a build under a shared group folder has them.
verify_file_modes() {
    echo
    echo "==== Verifying file permissions ===="
    echo

    local offenders
    offenders="$(/usr/bin/find "$FINAL_DIR" ! -type l \( -perm -020 -o -perm -002 -o \( ! -type d \( -perm -4000 -o -perm -2000 \) \) \) -print)"
    local find_status=$?
    if [ "$find_status" -ne 0 ]; then
        fail "cannot list the files of $FINAL_DIR to check their permissions (find exit $find_status)"
    fi
    if [ -n "$offenders" ]; then
        local count
        count="$(printf '%s\n' "$offenders" | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
        echo "  ${RED}FAIL${RESET}: writable by group or others, or setuid or setgid:"
        printf '%s\n' "$offenders" | /usr/bin/head -20 | while IFS= read -r path; do
            /bin/ls -ld "$path"
        done
        fail "$count file(s) in $FINAL_DIR are writable by other accounts or setuid/setgid (remove those bits: chmod -R go-w, and chmod ug-s on the setuid or setgid ones; a replay build restoring outputs cached under a looser umask: --replay-cache-refresh)"
    fi

    echo "  ${GREEN}OK: nothing is writable by group or others, nothing is setuid or setgid${RESET}"
}

run_tests() {
    echo
    echo "==== Running basic sanity tests on the built Python ===="
    echo

    # A cross build's interpreter is for another machine: nothing of it can run here
    if ! plat_runs_built_python; then
        echo "  ${RED}SKIPPED${RESET}: a cross build ($(plat_built_arch) on $(plat_machine_arch)): the interpreter cannot run on this machine; run verify_distribution.sh on a machine of that architecture"
        return 0
    fi

    local test_script="${VERIFY_LIB_DIR}/test_custom_python.py"
    local python_bin="$FINAL_DIR/bin/python3"

    if [ ! -f "$test_script" ]; then
        echo "Warning: Test script not found at $test_script - skipping tests"
        return 0
    fi

    # Tell the sanity test whether _lzma is expected: the build knows from its own
    # --lzma-version flag. A caller that does not know (verify_distribution.sh) leaves
    # LZMA_EXPECTED unset and the test assumes the default build, which links liblzma;
    # it may still override with LZMA_EXPECTED=0 for a --lzma-version=none distribution.
    : "${LZMA_EXPECTED:=$([ "${XZ_VERSION:-auto}" = "none" ] && echo 0 || echo 1)}"
    export LZMA_EXPECTED

    echo "  Executing: $python_bin $test_script"
    "$python_bin" "$test_script"
    local test_exit=$?
    if [ $test_exit -ne 0 ]; then
        echo
        echo "  ${RED}FATAL: sanity tests failed - see output above${RESET}"
        exit 1
    fi

    plat_run_tests_extra "$python_bin" "$test_script"
}

# Assert that nothing in the finished distribution still points into the build
# tree.
#
# The sequential build gets this check for free, and only by accident: it moves
# the install tree out and renames the build directory, so a load command still
# holding a build-time absolute path simply fails to resolve and the sanity
# tests fall over. The replay build cannot do either - both moves would consume
# the outputs the expensive steps declared, forcing a full rebuild every run -
# so those paths stay valid on this machine. The tests would then pass on a
# distribution that loads nowhere else, and the failure would surface only after
# it was bundled into an app. So the property is checked directly rather than
# inferred from the tree having moved.
verify_no_build_paths() {
    echo
    echo "==== Verifying no references into the build tree remain ===="
    echo

    # verify_distribution.sh without --build-root: no build tree to look for
    if [ -z "$BUILD_ROOT" ]; then
        echo "  Skipped: no build tree given"
        return 0
    fi

    local offenders=0 binary refs
    local candidates=$(/usr/bin/find "$FINAL_DIR" -type f \( -name '*.dylib' -o -name '*.so' -o -name '*.so.*' -o -perm -u+x \))

    while IFS= read -r binary; do
        [ -z "$binary" ] && continue
        refs=$(plat_build_tree_references "$binary" "$BUILD_ROOT")
        if [ -n "$refs" ]; then
            echo "  ${RED}FAIL${RESET}: $binary still references the build tree:"
            echo "$refs"
            offenders=$((offenders + 1))
        fi
    done <<< "$candidates"

    if [ "$offenders" -gt 0 ]; then
        fail "$offenders binary/binaries still reference $BUILD_ROOT - the distribution is not relocatable"
    fi

    echo "  ${GREEN}OK: no load command points into $BUILD_ROOT${RESET}"
}
