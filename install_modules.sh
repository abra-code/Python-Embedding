#!/bin/bash
# install_modules.sh
# Installs additional modules in a relocatable Python distribution, on macOS or Linux (what differs
# is in the platform layer, platform/platform.sh).

set -uo pipefail

# The builder's own Python settings stay out of the build. PYTHONPATH, PYTHONHOME, a start-up file
# or a per-user site folder would otherwise reach every python3 this script runs, the freshly built
# one included, and could add to or replace the modules it installs and checks.
unset PYTHONPATH PYTHONHOME PYTHONSTARTUP PYTHONUSERBASE
export PYTHONNOUSERSITE=1

# Files this script creates are writable by their owner only, whatever umask the builder's shell
# has: the distribution ships to other machines and is copied into applets (verify_file_modes)
umask u=rwx,go=rx

RED=$(printf '\033[91m')
GREEN=$(printf '\033[92m')
RESET=$(printf '\033[0m')

SCRIPT_DIR="$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "$0")" >/dev/null 2>&1 && pwd)"
fail() {
    echo "  ${RED}FATAL: $*${RESET}" >&2
    exit 1
}
# What differs between macOS and Linux: the plat_* functions (platform/darwin.sh, platform/linux.sh)
source "$SCRIPT_DIR/platform/platform.sh"
if ! declare -F plat_is_universal_python >/dev/null; then
    echo "${RED}FATAL: cannot load the platform layer: $SCRIPT_DIR/platform/platform.sh${RESET}" >&2
    exit 1
fi

PYTHON_DIR=""
# The modules pip could not install (install_modules); the script fails after its cleanup
FAILED_MODULES=()
MODULES=()

show_help() {
    cat <<EOF
Usage: $0 [OPTIONS] MODULE [MODULE ...]

Options:
  --python-dir=PATH   Path to the relocatable Python distribution (required)
  --help              Show this help message

Example:
  ./install_modules.sh --python-dir=/path/to/Python-3.13.0-universal numpy pandas
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --help) show_help ;;
        --python-dir=*) PYTHON_DIR="${1#*=}" ;;
        --python-dir) shift; PYTHON_DIR="$1" ;;
        *) MODULES+=("$1") ;;
    esac
    shift
done

# Normalize PYTHON_DIR to absolute path
if [ -n "${PYTHON_DIR}" ]; then
    PYTHON_DIR=$(/bin/realpath "${PYTHON_DIR}")
fi

if [ -z "$PYTHON_DIR" ] || [ ${#MODULES[@]} -eq 0 ]; then
    echo "Error: --python-dir with a valid directory and at least one module are required."
    show_help
fi

PYTHON_BIN="${PYTHON_DIR}/bin/python3"

if [ ! -f "$PYTHON_BIN" ]; then
    echo "Error: Python binary not found at $PYTHON_BIN"
    exit 1
fi

# Extract MAJOR_MINOR from the Python version
MAJOR_MINOR=$("$PYTHON_BIN" --version | awk '{print $2}' | cut -d. -f1-2)

if [ -z "$MAJOR_MINOR" ]; then
    echo "Error: Unable to determine Python version from 'python3 --version'."
    exit 1
fi

is_python_universal() {
    plat_is_universal_python "$PYTHON_DIR" "$MAJOR_MINOR"
}

is_python_universal
IS_UNIVERSAL=$?

install_modules() {
    echo
    echo "==== Installing modules: ${MODULES[*]} ===="
    echo

    local upip_bin="${PYTHON_DIR}/bin/uPip"
    local pip_result

    if [ -x "$upip_bin" ] && [ $IS_UNIVERSAL -eq 0 ]; then
        # A distribution built before the delocate patch gets it here (platform layer)
        plat_prepare_universal_installs "$PYTHON_DIR" "$MAJOR_MINOR" || fail "cannot prepare uPip's universal2 installs"
        echo "  uPip found - installing one module at a time"

        local mod
        for mod in "${MODULES[@]}"; do
            echo "    Installing $mod via uPip"
            "${PYTHON_BIN}" "$upip_bin" --install "$mod"
            local upip_result=$?
            if [ $upip_result -ne 0 ]; then
                echo "      uPip failed (exit $upip_result) - falling back to pip with ARCHFLAGS=\"-arch x86_64 -arch arm64\""
                export ARCHFLAGS="-arch x86_64 -arch arm64"
                "${PYTHON_BIN}" -m pip install --no-binary :all: --force-reinstall "$mod"
                pip_result=$?
                unset ARCHFLAGS
                if [ "$pip_result" -ne 0 ]; then
                    echo "      ${RED}pip failed too (exit $pip_result): $mod is not installed${RESET}"
                    FAILED_MODULES+=("$mod")
                fi
            fi
        done
    else

        if [ $IS_UNIVERSAL -eq 0 ]; then
            echo "  uPip not found - using regular pip"
            export ARCHFLAGS="-arch x86_64 -arch arm64"
            "${PYTHON_BIN}" -m pip install --no-binary :all: --force-reinstall \
                "${MODULES[@]}"
            pip_result=$?
            unset ARCHFLAGS
        else
            "${PYTHON_BIN}" -m pip install --verbose \
                "${MODULES[@]}"
            pip_result=$?
        fi
        # One pip run for all: a failure says not which of them are missing (usually all are, as
        # pip builds every wheel before it installs any)
        if [ "$pip_result" -ne 0 ]; then
            echo "  ${RED}pip failed (exit $pip_result): the modules are not all installed${RESET}"
            FAILED_MODULES=("${MODULES[@]}")
        fi
    fi
}

remove_pycache() {
    echo ""
    echo "Removing __pycache__ and .pyc objects..."
    echo ""

    /usr/bin/find "${PYTHON_DIR}/lib/python${MAJOR_MINOR}" -type d -name "__pycache__" -exec /bin/rm -rfv {} +
    /usr/bin/find "${PYTHON_DIR}/lib/python${MAJOR_MINOR}" -name "*.py[co]" -exec /bin/rm -v {} \;
}

fix_helper_shebangs() {
    echo ""
    echo "Fixing absolute shebangs in helper scripts..."
    echo ""

    local bin_dir="$PYTHON_DIR/bin"
    local python_shebang="#!/usr/bin/env python3"

    local script
    for script in "$bin_dir"/*; do
        # Skip non-regular files and symlinks
        [ -f "$script" ] || continue
        [ -L "$script" ] && continue

        local first_line=$(head -n 1 "$script" 2>/dev/null || echo "")
        echo "$first_line" | /usr/bin/grep -q '^#!.*python' || continue

        echo "  Changing shebang in $(basename "$script")"
        plat_sed_in_place "1s|^#!.*|${python_shebang}|" "$script"
    done
}

make_relocatable() {
    plat_relocate_installed_modules "$PYTHON_DIR"
}

strip_debug_symbols() {
    echo
    echo "==== Stripping debug symbols from .so and .dylib files ===="
    echo

    plat_strip_installed_modules "$PYTHON_DIR"
}

verify_universal_binaries() {
    local target_dir="$PYTHON_DIR"

    if [ $IS_UNIVERSAL -ne 0 ]; then
        echo
        echo "  Skipping universal verification — Python is not universal"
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

# Every installed extension module's libraries are in the distribution or the system (on Linux: a
# wheel's own libraries through its run path; on macOS a name through @loader_path, @rpath or
# @executable_path passes, unresolved, while an @rpath name needs run paths relative to the file
# or the system's)
verify_installed_dependencies() {
    echo
    echo "==== Verifying installed modules depend only on the distribution and the system ===="
    echo
    # Without working tools every file passes (macOS: otool is a stub without the Command Line
    # Tools; Linux: file, readelf, objdump), so stop instead, saying what to install
    plat_check_verify_tools
    local failed=0
    local file missing
    local candidates=$(/usr/bin/find "$PYTHON_DIR/lib/python${MAJOR_MINOR}/site-packages" -type f \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' \) 2>/dev/null)
    while IFS= read -r file; do
        [ -z "$file" ] && continue
        missing=$(plat_installed_module_dependencies "$file")
        if [ -n "$missing" ]; then
            echo "  ${RED}FAIL${RESET}: ${file#"$PYTHON_DIR"/} needs: $(printf '%s ' $missing)"
            failed=$((failed + 1))
        fi
    done <<< "$candidates"
    if [ "$failed" -gt 0 ]; then
        echo "  ${RED}Verification FAILED: $failed file(s) need libraries the distribution does not have${RESET}"
        exit 1
    fi
    echo "  ${GREEN}OK: every installed module's libraries are in the distribution or the system${RESET}"
}

main() {
    install_modules
    # Named now too: a verification below may exit before the final report
    if [ ${#FAILED_MODULES[@]} -gt 0 ]; then
        echo
        echo "  ${RED}Not installed: ${FAILED_MODULES[*]} (the cleanup runs for the rest, then the script fails)${RESET}"
    fi

    echo ""
    echo "==== Performing post-installation cleanup ===="
    echo ""

    remove_pycache
    fix_helper_shebangs
    make_relocatable
    strip_debug_symbols
    verify_universal_binaries
    verify_installed_dependencies

    # After the cleanup, so what did install is still relocated, stripped and verified
    if [ ${#FAILED_MODULES[@]} -gt 0 ]; then
        echo
        echo "  ${RED}FAILED: not installed: ${FAILED_MODULES[*]}${RESET}" >&2
        exit 1
    fi
}

main
