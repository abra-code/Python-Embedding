#!/bin/bash
# verify_distribution.sh - runs the build's checks of a finished distribution on any copy of one:
# the output of build-embedded-python.sh, a copy after install_modules.sh, or the Python inside an
# applet bundle (Contents/Library/Python). The checks are the build's own (verify_lib.sh), on the
# system the platform layer names (platform/platform.sh).
#
# Usage: verify_distribution.sh <python folder> [options]
#   --arch=ARCH          macOS: universal, arm64 or x86_64 (default: what bin/python3 holds);
#                        Linux: ignored, every ELF file is checked against this machine
#   --glibc-floor=V      Linux: the newest glibc a binary may need (default 2.41, or GLIBC_FLOOR)
#   --build-root=DIR     also check that no binary refers to this build folder (skipped without)
#   --require=MODULE     an extension module that must import, besides the base set
#                        (VERIFY_BASE_MODULES in verify_lib.sh); repeat for more (_lzma, _zstd)
#   --no-tests           skip the sanity tests (test_custom_python.py) and the module imports: for
#                        a thinned copy, which no longer has every module they import
#   --help
# Exit status: 0 every check passed, 1 a check failed, 2 bad arguments.

RED=$(printf '\033[91m')
GREEN=$(printf '\033[92m')
RESET=$(printf '\033[0m')

fail() {
    echo "  ${RED}FATAL: $*${RESET}" >&2
    exit 1
}

usage() { # <exit status>
    /usr/bin/sed -n '2,18p' "$0" | /usr/bin/sed 's/^# \{0,1\}//'
    exit "$1"
}

FINAL_DIR=""
ARCH=""
BUILD_ROOT=""
RUN_TESTS=1
EXTRA_MODULES=""
while [ $# -gt 0 ]; do
    case "$1" in
        --arch=*) ARCH="${1#*=}" ;;
        --glibc-floor=*) GLIBC_FLOOR="${1#*=}" ;;
        --build-root=*) BUILD_ROOT="${1#*=}" ;;
        --require=*) EXTRA_MODULES="$EXTRA_MODULES ${1#*=}" ;;
        --no-tests) RUN_TESTS=0 ;;
        --help|-h) usage 0 ;;
        -*) echo "Unknown option: $1" >&2; usage 2 >&2 ;;
        *)
            if [ -n "$FINAL_DIR" ]; then
                echo "One Python folder only: $1" >&2
                exit 2
            fi
            FINAL_DIR="$1"
            ;;
    esac
    shift
done
if [ -z "$FINAL_DIR" ]; then
    usage 2 >&2
fi
if [ ! -d "$FINAL_DIR" ] || [ ! -e "$FINAL_DIR/bin/python3" ]; then
    echo "No Python distribution at $FINAL_DIR (no bin/python3)" >&2
    exit 2
fi
FINAL_DIR="$(CDPATH= cd -P -- "$FINAL_DIR" && pwd)"

SCRIPT_DIR="$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "$0")" && pwd)"
source "$SCRIPT_DIR/platform/platform.sh"
if ! declare -F plat_distribution_arch >/dev/null; then
    echo "${RED}FATAL: cannot load the platform layer: $SCRIPT_DIR/platform/platform.sh${RESET}" >&2
    exit 1
fi
source "$SCRIPT_DIR/verify_lib.sh"
if ! declare -F verify_required_modules >/dev/null; then
    echo "${RED}FATAL: cannot load the verification checks: $SCRIPT_DIR/verify_lib.sh${RESET}" >&2
    exit 1
fi

plat_check_verify_tools

if [ -z "$ARCH" ]; then
    ARCH="$(plat_distribution_arch "$FINAL_DIR")"
fi
if [ -z "$ARCH" ]; then
    fail "cannot tell the architecture of $FINAL_DIR/bin/python3 (give --arch)"
fi
VERIFY_REQUIRED_MODULES="$VERIFY_BASE_MODULES$EXTRA_MODULES"

echo "Verifying $FINAL_DIR ($ARCH)"
verify_universal_binaries
verify_external_dependencies
verify_python_symlinks
verify_file_modes
verify_no_build_paths
if [ "$RUN_TESTS" -eq 1 ]; then
    run_tests
    verify_required_modules
else
    echo
    echo "Sanity tests and module imports skipped (--no-tests)"
fi
echo
echo "${GREEN}All checks passed: $FINAL_DIR${RESET}"
exit 0
