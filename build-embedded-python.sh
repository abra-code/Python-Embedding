#!/bin/bash
# build-embedded-python.sh
# Builds a minimal, relocatable deployment-only Python for macOS embedding.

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

# make's job count: the processors online (it was a fixed 8); getconf answers on macOS and Linux
BUILD_JOBS="$(/usr/bin/getconf _NPROCESSORS_ONLN 2>/dev/null)"
case "$BUILD_JOBS" in
    ""|0|*[!0-9]*) BUILD_JOBS=8 ;;
esac

VERSION="auto"
ARCH=""                   # the platform's default (plat_default_arch) unless --arch
ARCH_GIVEN=false          # an empty --arch= is refused (plat_validate_arch), not defaulted
OPENSSL_VERSION="auto"
XZ_VERSION="auto"         # liblzma (xz-utils), linked statically; "none" skips it
ZSTD_VERSION="auto"       # zstd for compression.zstd (Python 3.14 and later), linked statically
FINAL_DIR=""

# --- replay build engine (alternative, non-default) -------------------------
USE_REPLAY=false          # --use-replay selects the playlist-driven build
REPLAY_CACHE=true         # --replay-no-cache turns off incremental execution
REPLAY_CACHE_REFRESH=false
REPLAY_DRY_RUN=false
REPLAY_SERIAL=false
REPLAY_VERBOSE=false
REPLAY_MAX_TASKS=""
REPLAY_BOOTSTRAP_METHOD="auto"
REPLAY_MIN_VERSION="2.2"  # the release that introduced the execution cache
TASK=""                   # internal: run a single named build step and exit
START_DIR_OVERRIDE=""     # internal: anchor paths independently of the cwd

show_help() { # [exit status: 0 for --help, 2 for a bad option]
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --version=VERSION   Python version to build (default: auto-detect latest stable)
  --arch=ARCH         Architecture: universal, arm64, or x86_64 (default: universal)
                      Note: cross-compilation, e.g. building x86_64 on Apple Silicon Macs
                            is not supported by Python build system. Build universal instead
  --openssl-version=VERSION   OpenSSL version (default: auto-detect latest stable)
  --lzma-version=VERSION      Build and statically link liblzma (xz-utils) at given version.
                              Use "auto" to auto-detect (default), or a specific version like
                              "5.6.4". "none" skips lzma (minimal builds without the lzma module)
  --zstd-version=VERSION      zstd version linked statically into _zstd (compression.zstd,
                              Python 3.14 and later): "auto" (default) detects the latest,
                              "none" builds Python without _zstd
  --glibc-floor=VERSION       Linux: the newest glibc a binary may need (default 2.41, Debian 13);
                              the build fails above it. Also the GLIBC_FLOOR variable. macOS ignores it
  --output=path/to/final/dir  The folder that becomes the distribution (replaced if it is one;
                              an existing folder must be empty or an earlier distribution)
  --offline           Build only from build/downloads: fail instead of fetching, and skip the
                      sanity test's HTTPS fetch. Needs explicit versions (no "auto"). Linux only
                      (the macOS build installs certifi and universalPip from PyPI). Also the
                      PYEMBED_OFFLINE=1 variable, which replay's steps inherit.
  --help              Show this help message

Replay build engine (optional, off by default):
  --use-replay        Build through a generated "replay" playlist instead of the
                      hardcoded sequence. Downloads and dependency builds that do
                      not depend on each other run concurrently, and every step
                      is skipped on later runs while its declared inputs and
                      outputs are unchanged. "replay" >= ${REPLAY_MIN_VERSION} is
                      installed into build/tools automatically if missing.
  --replay-no-cache   Use replay for scheduling only, without incremental skipping
  --replay-cache-refresh   Re-execute every step and rebuild the cache manifest.
                      Use this after editing the playlist structure.
  --replay-dry-run    Print the execution plan, and with the cache the per-step
                      HIT/MISS report, without building anything
  --replay-serial     Run playlist steps one at a time in playlist order
  --replay-verbose    Show each step and its cache decision as it is scheduled
  --replay-jobs=N     Cap concurrently running steps (default: unbound)
  --replay-bootstrap=METHOD   How to obtain replay: auto (default), pkg, source, path
                      pkg expands the release package payload without an authorization
                      prompt; source builds it with swift; path refuses to install.

Example:
  ./build-embedded-python.sh --version=3.13.0 --arch=arm64
  ./build-embedded-python.sh --version=auto --arch=universal
  ./build-embedded-python.sh --version=auto --lzma-version=none   # minimal, without lzma
  ./build-embedded-python.sh --use-replay
  ./build-embedded-python.sh --use-replay --replay-dry-run   # what would rebuild?
EOF
    exit "${1:-0}"
}

# A version names files under build/downloads, the build folder (which rm -rf removes later) and
# arguments of the replay playlist, so whatever is given or detected must look like a version: a
# digit first, then letters, digits, dots, underscores and hyphens, and no "..". Real versions such
# as 3.14.7, 1.1.1w and 3.6.0-beta1 pass.
is_version_string() {
    case "$1" in
        *..*) return 1 ;;
    esac
    [[ "$1" =~ ^[0-9][A-Za-z0-9._-]*$ ]]
}

# <option> <value> <words the option also accepts...>
check_version_option() {
    local option="$1"
    local value="$2"
    shift 2
    local word
    for word in "$@"; do
        [ "$value" = "$word" ] && return 0
    done
    if ! is_version_string "$value"; then
        echo "Error: $option is not a version: \"$value\"" >&2
        exit 2
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --help) show_help ;;
        --version=*) VERSION="${1#*=}" ;;
        --version) shift; VERSION="$1" ;;
        --arch=*) ARCH="${1#*=}"; ARCH_GIVEN=true ;;
        --arch) shift; ARCH="$1"; ARCH_GIVEN=true ;;
        --openssl-version=*) OPENSSL_VERSION="${1#*=}" ;;
        --openssl-version) shift; OPENSSL_VERSION="$1" ;;
        --lzma-version=*) XZ_VERSION="${1#*=}" ;;
        --lzma-version) shift; XZ_VERSION="$1" ;;
        --zstd-version=*) ZSTD_VERSION="${1#*=}" ;;
        --zstd-version) shift; ZSTD_VERSION="$1" ;;
        --offline) export PYEMBED_OFFLINE=1 ;;
        --glibc-floor=*) GLIBC_FLOOR="${1#*=}" ;;
        --glibc-floor) shift; GLIBC_FLOOR="$1" ;;
        --output=*) FINAL_DIR="${1#*=}" ;;
        --output) shift; FINAL_DIR="$1" ;;

        --use-replay) USE_REPLAY=true ;;
        --replay-no-cache) REPLAY_CACHE=false ;;
        --replay-cache-refresh) REPLAY_CACHE_REFRESH=true ;;
        --replay-dry-run) REPLAY_DRY_RUN=true ;;
        --replay-serial) REPLAY_SERIAL=true ;;
        --replay-verbose) REPLAY_VERBOSE=true ;;
        --replay-jobs=*) REPLAY_MAX_TASKS="${1#*=}" ;;
        --replay-jobs) shift; REPLAY_MAX_TASKS="$1" ;;
        --replay-bootstrap=*) REPLAY_BOOTSTRAP_METHOD="${1#*=}" ;;
        --replay-bootstrap) shift; REPLAY_BOOTSTRAP_METHOD="$1" ;;

        # Internal: one playlist step re-invokes this script for a single build
        # phase. Not advertised in --help; the playlist is the only caller.
        --task=*) TASK="${1#*=}" ;;
        --task) shift; TASK="$1" ;;
        --start-dir=*) START_DIR_OVERRIDE="${1#*=}" ;;
        --start-dir) shift; START_DIR_OVERRIDE="$1" ;;

        *) echo "Unknown option: $1" >&2; show_help 2 >&2 ;;
    esac
    shift
done

check_version_option --version "$VERSION" auto
check_version_option --openssl-version "$OPENSSL_VERSION" auto
check_version_option --lzma-version "$XZ_VERSION" auto none
check_version_option --zstd-version "$ZSTD_VERSION" auto none

# Normalize FINAL_DIR to absolute path right after parsing
if [ -n "$FINAL_DIR" ]; then
    FINAL_DIR_PARENT="$(cd "$(dirname -- "$FINAL_DIR")" 2>/dev/null && pwd)"
    # Without this check a nonexistent parent silently collapsed the output path
    # to "/<basename>", which is both wrong and rooted at a directory the build
    # later deletes and recreates.
    if [ -z "$FINAL_DIR_PARENT" ]; then
        echo "${RED}FATAL: parent directory of --output does not exist: $(dirname -- "$FINAL_DIR")${RESET}" >&2
        exit 1
    fi
    FINAL_DIR="${FINAL_DIR_PARENT}/$(basename -- "$FINAL_DIR")"
    FINAL_DIR="${FINAL_DIR%/}"   # remove trailing slash if any
fi

SCRIPT_DIR="$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "$0")" >/dev/null 2>&1 && pwd)"  # absolute path to script dir
SCRIPT_PATH="$SCRIPT_DIR/$(/usr/bin/basename "$0")"  # absolute path to this script

# What differs between macOS and Linux: the plat_* functions (platform/darwin.sh, platform/linux.sh)
source "$SCRIPT_DIR/platform/platform.sh"
# Without the layer every plat_* call is "command not found", which this script does not stop on
if ! declare -F plat_default_arch >/dev/null; then
    echo "${RED}FATAL: cannot load the platform layer: $SCRIPT_DIR/platform/platform.sh${RESET}" >&2
    exit 1
fi
if [ -z "$ARCH" ] && ! $ARCH_GIVEN; then
    ARCH="$(plat_default_arch)"
fi
# The checks of the finished distribution, shared with verify_distribution.sh
source "$SCRIPT_DIR/verify_lib.sh"
if ! declare -F verify_required_modules >/dev/null; then
    echo "${RED}FATAL: cannot load the verification checks: $SCRIPT_DIR/verify_lib.sh${RESET}" >&2
    exit 1
fi

# Invocation directory. Playlist steps run as separate processes with no control
# over their working directory, so they are handed the anchor explicitly and
# every path below stays identical to the one the sequential build computes.
if [ -n "$START_DIR_OVERRIDE" ]; then
    START_DIR="$START_DIR_OVERRIDE"
else
    START_DIR="$(pwd)"
fi

# This variable keeps the build's .pyc files out of the installation. The
# folder is inside the build tree, never a fixed name in /tmp: CPython loads a
# hash-based .pyc without looking at the source, so whoever creates a shared
# folder first decides what the new interpreter runs during the build.
export PYTHONPYCACHEPREFIX="${START_DIR}/build/pycache"

# Abort the current process with a message. In the sequential build this stops
# the run; in a playlist step it fails that step, which replay reports and,
# importantly, does not record as a cache entry.
fail() {
    echo "  ${RED}FATAL: $*${RESET}" >&2
    exit 1
}

# Run a command and abort if it fails. Used for the steps whose failure must not
# be papered over - configure, make, downloads, unpacking, the final copy.
run_checked() {
    "$@" || fail "command failed (exit $?): $*"
}

detect_latest_python() {
    echo "Detecting latest stable Python version..."
        
    # Strategy 1: Try GitHub tags API
    echo "  Trying GitHub API for cpython tags..."
    local tags_json=$(/usr/bin/curl -s --fail --max-time 10 --proto '=https' "https://api.github.com/repos/python/cpython/tags?per_page=20" 2>/dev/null || echo "")
    
    if [ -n "$tags_json" ]; then
        # Extract stable version tags (v3.x.y format, excluding alpha/beta/rc)
        local latest_tag=$(echo "$tags_json" | \
            /usr/bin/grep -oE '"name":\s*"v3\.[0-9]+\.[0-9]+"' | \
            /usr/bin/grep -oE '3\.[0-9]+\.[0-9]+' | \
            /usr/bin/sort -V | \
            /usr/bin/tail -1)
        
        if [[ "$latest_tag" =~ ^3\.[0-9]+\.[0-9]+$ ]]; then
            VERSION="$latest_tag"
            echo "  Detected from GitHub tags: $VERSION"
            return 0
        fi
    fi
    
    # Strategy 2: Scrape GitHub tags page as fallback
    echo "  Trying GitHub tags page scraping..."
    local tags_page=$(/usr/bin/curl -s --fail --max-time 10 --proto '=https' "https://github.com/python/cpython/tags" 2>/dev/null || echo "")
    
    if [ -n "$tags_page" ]; then
        local latest_tag=$(echo "$tags_page" | \
            /usr/bin/grep -oE 'href="/python/cpython/releases/tag/v3\.[0-9]+\.[0-9]+"' | \
            /usr/bin/grep -oE '3\.[0-9]+\.[0-9]+' | \
            /usr/bin/sort -V | \
            /usr/bin/tail -1)
        
        if [[ "$latest_tag" =~ ^3\.[0-9]+\.[0-9]+$ ]]; then
            VERSION="$latest_tag"
            echo "  Detected from GitHub page: $VERSION"
            return 0
        fi
    fi

    # Strategy 3: Parse python.org/downloads/source/
    # This does not seem to work. curl return status 56 and the result is empty
    echo "  Trying python.org downloads page..."
    local downloads_page=$(/usr/bin/curl -s --fail --max-time 10 --proto '=https' \
        -H "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36" \
        "https://www.python.org/downloads/source/" 2>/dev/null || echo "")
    
    if [[ "$downloads_page" =~ Latest\ Python\ 3\ Release\ -\ Python\ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
        VERSION="${BASH_REMATCH[1]}"
        echo "  Detected from python.org: $VERSION"
        return 0
    fi

    # All strategies failed
    VERSION="3.14.2"
    echo "  ${RED}Detection failed - falling back to $VERSION${RESET}"
    echo "  You can specify a version explicitly with --version=X.Y.Z"
}

validate_arch() {
    plat_validate_arch "$ARCH"
}

# Derive every build path from the resolved version and architecture. Pure and
# silent: the sequential build and each playlist step both call it and must
# arrive at exactly the same paths, so nothing here may depend on the cwd, on
# network detection, or on what a previous phase happened to leave behind.
compute_paths() {
    MAJOR_MINOR=$(echo "$VERSION" | cut -d. -f1-2)

    # Build directory structure
    BUILD_ROOT="${START_DIR}/build"
    DOWNLOAD_DIR="${BUILD_ROOT}/downloads"
    BUILD_FLAVOR_DIR="${BUILD_ROOT}/python-${VERSION}-${ARCH}"
    PYTHON_SRC="${BUILD_FLAVOR_DIR}/src"
    OPENSSL_SRC="${BUILD_FLAVOR_DIR}/openssl-src"
    OPENSSL_BUILD="${BUILD_FLAVOR_DIR}/openssl-build"
    OPENSSL_INSTALL="${BUILD_FLAVOR_DIR}/openssl-install"
    XZ_SRC="${BUILD_FLAVOR_DIR}/xz-src"
    XZ_BUILD="${BUILD_FLAVOR_DIR}/xz-build"
    XZ_INSTALL="${BUILD_FLAVOR_DIR}/xz-install"
    ZSTD_SRC="${BUILD_FLAVOR_DIR}/zstd-src"
    ZSTD_BUILD="${BUILD_FLAVOR_DIR}/zstd-build"
    ZSTD_INSTALL="${BUILD_FLAVOR_DIR}/zstd-install"
    INSTALL_DIR="${BUILD_FLAVOR_DIR}/install"
    STAMP_DIR="${BUILD_FLAVOR_DIR}/stamps"
    if [ -z "$FINAL_DIR" ]; then
        FINAL_DIR="${START_DIR}/Python-${VERSION}-${ARCH}"
    fi
}

# The finalize step deletes $FINAL_DIR before putting the new distribution there, so a mistaken
# --output (the home folder, or "the folder to put it in") would delete everything in it. Refuse
# a folder that is or holds the home folder, the build's start folder, this repository or the
# build's install tree, and an existing folder that is neither empty nor an earlier
# distribution. Run early, so a mistake fails before the build, and again right before the
# deletion.
check_output_dir() {
    local target="$FINAL_DIR"
    if [ -z "$target" ] || [ "$target" = "/" ]; then
        fail "--output must name a folder below /, not \"$target\""
    fi
    # "dist/." would survive rm -rf and the new tree would land inside the folder
    if [ "${target##*/}" = "." ] || [ "${target##*/}" = ".." ]; then
        fail "--output must not end in . or ..: $target"
    fi
    if [ -L "$target" ]; then
        fail "--output is a symbolic link: $target (name the folder itself)"
    fi
    if [ ! -e "$target" ]; then
        return 0
    fi
    if [ ! -d "$target" ]; then
        fail "--output exists and is not a folder: $target"
    fi
    local real
    real="$(CDPATH= cd -P -- "$target" 2>/dev/null && pwd -P)"
    if [ -z "$real" ]; then
        fail "cannot open the --output folder: $target"
    fi
    if [ "$real" = "/" ]; then
        fail "--output must name a folder below /, not \"$target\""
    fi

    # The install tree too: finalize moves or copies it into $FINAL_DIR after the deletion.
    # Each protected folder and its parents are compared with $real by identity (-ef: same device
    # and inode), not by spelling: a case-insensitive volume or a macOS firmlink
    # (/System/Volumes/Data/Users) gives one folder several real paths.
    local protected protected_real ancestor
    for protected in "${HOME:-}" "$START_DIR" "$SCRIPT_DIR" "${INSTALL_DIR:-}"; do
        [ -n "$protected" ] || continue
        protected_real="$(CDPATH= cd -P -- "$protected" 2>/dev/null && pwd -P)"
        [ -n "$protected_real" ] || continue
        ancestor="$protected_real"
        while [ -n "$ancestor" ]; do
            if [ "$ancestor" -ef "$real" ]; then
                fail "--output would delete $target, which is or holds $protected. Name a folder for the distribution itself, such as $target/Python-${VERSION}-${ARCH}"
            fi
            ancestor="${ancestor%/*}"
        done
    done

    local listing
    listing="$(/bin/ls -A -- "$real")"
    local ls_status=$?
    if [ "$ls_status" -ne 0 ]; then
        fail "cannot list the --output folder: $target"
    fi
    if [ -z "$listing" ]; then
        return 0
    fi
    local has_python=false
    local has_lib=false
    local entry
    for entry in "$real"/bin/python3*; do
        if [ -e "$entry" ] || [ -L "$entry" ]; then
            has_python=true
        fi
    done
    for entry in "$real"/lib/python3.*; do
        if [ -d "$entry" ]; then
            has_lib=true
        fi
    done
    if ! $has_python || ! $has_lib; then
        fail "--output folder is not empty and is not an earlier distribution (no bin/python3* and lib/python3.*), so it is not replaced: $target. Name a new or empty folder, such as $target/Python-${VERSION}-${ARCH}"
    fi
    return 0
}

prepare() {
    echo
    echo "==== Starting build ===="
    echo

    validate_arch
    check_offline

    # Auto-detect Python version if needed
    if [[ "$VERSION" == "auto" ]]; then
        detect_latest_python
    fi

    compute_paths
    check_output_dir

    /bin/mkdir -pv -m 700 "${PYTHONPYCACHEPREFIX}"
    /bin/mkdir -pv "${DOWNLOAD_DIR}"

    # The tools the system's post-processing needs (Linux: patchelf)
    plat_prepare_tools

    echo
    echo "Python version : $VERSION"
    echo "Target architecture : $ARCH"
    echo "Build root     : $BUILD_ROOT"
    echo "Downloads      : $DOWNLOAD_DIR"
    echo "Build flavor dir : $BUILD_FLAVOR_DIR"
    echo "Final output   : $FINAL_DIR"
    echo

}

# The download of each dependency is split from its unpacking so that a playlist
# can schedule the three downloads concurrently against the builds, and cache
# each half on its own. The sequential build calls the two in a row and behaves
# exactly as the single function did.

# --offline: refused where the build needs the network anyway (the platform says), and needs every
# version given, as detecting the latest one asks the network
check_offline() {
    if [ "${PYEMBED_OFFLINE:-}" != "1" ]; then
        return 0
    fi
    plat_supports_offline || fail "--offline is not supported on this system: $(plat_offline_limitation)"
    local unresolved=""
    [ "$VERSION" = "auto" ] && unresolved="$unresolved --version"
    [ "$OPENSSL_VERSION" = "auto" ] && unresolved="$unresolved --openssl-version"
    [ "$XZ_VERSION" = "auto" ] && unresolved="$unresolved --lzma-version"
    [ "$ZSTD_VERSION" = "auto" ] && unresolved="$unresolved --zstd-version (none for Python before 3.14)"
    if [ -n "$unresolved" ]; then
        fail "--offline needs explicit versions, not auto:$unresolved"
    fi
    echo "  Offline: building from build/downloads only"
}

# Download to a scratch name and rename only after the transfer succeeded.
# curl leaves a partial file behind when a connection drops mid-transfer (a
# clean 404 it removes, a dropped socket it does not), and every fetch here
# treats "the tarball is already there" as "nothing to do". Without the rename
# an interrupted download becomes a truncated tarball that the next run accepts
# and the cache then records as a satisfied output, so the unpack fails on every
# subsequent run until someone deletes the stub by hand.
download_to() {
    local url="$1" dest="$2"
    shift 2
    local partial="${dest}.partial"

    # --offline: every download comes through here, so one refusal covers them all
    if [ "${PYEMBED_OFFLINE:-}" = "1" ]; then
        echo "  ${RED}--offline: ${dest##*/} is not in ${dest%/*}; copy it there (from $url)${RESET}" >&2
        return 1
    fi

    /bin/rm -f "$partial"
    # https only, redirects included. No overall time limit (archives are large), but a server
    # that sends nothing for 2 minutes ends the download instead of stalling the build.
    if ! /usr/bin/curl -L --fail --show-error --proto '=https' --proto-redir '=https' \
            --connect-timeout 30 --speed-limit 1 --speed-time 120 "$@" -o "$partial" "$url"; then
        /bin/rm -f "$partial"
        return 1
    fi
    /bin/mv -f "$partial" "$dest" || return 1
}

python_tarball_path() { echo "$DOWNLOAD_DIR/Python-${VERSION}.tar.xz"; }

fetch_python() {
    echo
    echo "==== Downloading Python source ===="
    echo

    /bin/mkdir -pv "$DOWNLOAD_DIR"
    local tarball; tarball=$(python_tarball_path)
    local url="https://www.python.org/ftp/python/${VERSION}/Python-${VERSION}.tar.xz"

    if [ ! -f "$tarball" ]; then
        echo "  Fetching $url"
        download_to "$url" "$tarball" || fail "could not download $url"
    else
        echo "  Python tarball already in downloads"
    fi
}

unpack_python() {
    echo
    echo "==== Unpacking Python source ===="
    echo

    local tarball; tarball=$(python_tarball_path)
    [ -f "$tarball" ] || fail "Python tarball not found: $tarball"

    /bin/mkdir -pv "$PYTHON_SRC"
    echo "  Unpacking to $PYTHON_SRC"
    run_checked /usr/bin/tar -xf "$tarball" -C "$PYTHON_SRC" --strip-components=1
}

download_python() {
    fetch_python
    unpack_python
}

detect_latest_openssl() {
    echo "Detecting latest stable OpenSSL version"

    local latest_url=$(/usr/bin/curl -s --head --max-time 10 --proto '=https' -w '%{redirect_url}' https://github.com/openssl/openssl/releases/latest 2>/dev/null || echo "")

    local tag=""
    if [[ "$latest_url" =~ /tag/openssl-([^/]+)$ ]]; then
        tag="${BASH_REMATCH[1]}"
    fi
    if [ -n "$tag" ] && is_version_string "$tag"; then
        OPENSSL_VERSION="$tag"
        echo "  Detected: $OPENSSL_VERSION"
    else
        OPENSSL_VERSION="3.6.0"
        echo "  Detection failed - falling back to $OPENSSL_VERSION"
    fi
    echo
}

detect_latest_openssl_36x() {
    echo "  Detecting latest stable OpenSSL 3.6.x version..."
    local releases_json=$(/usr/bin/curl -s --fail --max-time 10 --proto '=https' \
        "https://api.github.com/repos/openssl/openssl/releases?per_page=50" 2>/dev/null || echo "")

    if [ -n "$releases_json" ]; then
        local latest_36x=$(echo "$releases_json" | \
            /usr/bin/grep -oE '"tag_name":\s*"openssl-3\.6\.[0-9]+"' | \
            /usr/bin/grep -oE '3\.6\.[0-9]+' | \
            /usr/bin/sort -V | \
            /usr/bin/tail -1)

        if [[ "$latest_36x" =~ ^3\.6\.[0-9]+$ ]]; then
            OPENSSL_VERSION="$latest_36x"
            echo "  Detected: $OPENSSL_VERSION"
            return 0
        fi
    fi

    OPENSSL_VERSION="3.6.2"
    echo "  ${RED}Detection failed - falling back to $OPENSSL_VERSION${RESET}"
}

# Python 3.14.x and earlier are incompatible with OpenSSL 4.x (fixed in Python 3.15+).
# If a forbidden combination is detected, cap OpenSSL to the latest 3.6.x series.
enforce_openssl_version_constraint() {
    local python_minor openssl_major
    python_minor=$(echo "$MAJOR_MINOR" | cut -d. -f2)
    openssl_major=$(echo "$OPENSSL_VERSION" | cut -d. -f1)

    if [ "$python_minor" -lt 15 ] && [ "$openssl_major" -ge 4 ]; then
        echo "  ${RED}WARNING: OpenSSL ${OPENSSL_VERSION} is not compatible with Python ${VERSION}.${RESET}"
        echo "  Python < 3.15 requires OpenSSL 3.x (OpenSSL 4.x support is expected in Python 3.15+)."
        # Finding the latest 3.6.x asks the network
        if [ "${PYEMBED_OFFLINE:-}" = "1" ]; then
            fail "--offline: give an OpenSSL 3.x version (--openssl-version) for Python ${VERSION}"
        fi
        echo "  Capping OpenSSL to the latest 3.6.x series..."
        detect_latest_openssl_36x
        echo
    fi
}


openssl_tarball_path() { echo "$DOWNLOAD_DIR/openssl-${OPENSSL_VERSION}.tar.gz"; }

fetch_openssl() {
    echo
    echo "==== Downloading OpenSSL ===="
    echo

    local tarball; tarball=$(openssl_tarball_path)
    local url="https://www.openssl.org/source/${tarball##*/}"
    local github_url="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/${tarball##*/}"
    local checksum_url="${url}.sha256"

    echo "Downloading OpenSSL source (${OPENSSL_VERSION})..."
    /bin/mkdir -pv "$DOWNLOAD_DIR"
    cd "$DOWNLOAD_DIR" || fail "cannot enter $DOWNLOAD_DIR"

    if [ -f "$tarball" ]; then
        echo "  OpenSSL tarball already present in downloads"
    else
        local curl_official=false
        download_to "$url" "$tarball" --silent && curl_official=true

        if $curl_official; then
            echo "  Downloaded from official openssl.org"
        else
            echo "  Official URL failed - falling back to GitHub"
            download_to "$github_url" "$tarball" || fail "could not download $github_url"
        fi

        # The checksum from openssl.org, else the one GitHub publishes beside its release asset
        # ("<hash> *<file>", which shasum --check reads): a tarball fetched from GitHub was
        # otherwise never verified, and on a machine that reaches only GitHub that is every time.
        local checksum_downloaded=false
        /usr/bin/curl -L --silent --fail --proto '=https' --proto-redir '=https' --max-time 30 -o "${tarball}.sha256" "$checksum_url" && checksum_downloaded=true
        if ! $checksum_downloaded; then
            /usr/bin/curl -L --silent --fail --proto '=https' --proto-redir '=https' --max-time 30 -o "${tarball}.sha256" "${github_url}.sha256" && checksum_downloaded=true
            if $checksum_downloaded; then
                echo "  Checksum file from GitHub (openssl.org unreachable)"
            fi
        fi

        if $checksum_downloaded; then
            echo "  Verifying SHA256 checksum..."
            # shasum --check verifies whichever file the line names, so a checksum file that
            # named another file would pass: it has to name this tarball ("<hash> *<name>" or
            # "<hash>  <name>")
            local checksum_ok=false
            local named_file="$(/usr/bin/awk 'NR == 1 { sub(/^\*/, "", $2); print $2 }' "${tarball}.sha256")"
            if [ "$named_file" = "${tarball##*/}" ]; then
                /usr/bin/shasum --algorithm 256 --check "${tarball}.sha256" && checksum_ok=true
            else
                echo "  The checksum file names \"$named_file\", not ${tarball##*/}"
            fi
            /bin/rm -f "${tarball}.sha256"

            if $checksum_ok; then
                echo "  Checksum verified."
            else
                # Leaving it on disk would be worse than not downloading it at
                # all: the next run takes the "already present" branch above,
                # which skips verification entirely, so a tarball that failed
                # its checksum would be built without ever being checked again.
                echo "  ${RED}Checksum verification FAILED - discarding tarball${RESET}"
                /bin/rm -f "$tarball"
                exit 1
            fi
        else
            echo "  ${RED}No checksum file available from openssl.org or GitHub - the tarball is NOT verified${RESET}"
        fi
    fi
}

unpack_openssl() {
    echo
    echo "==== Unpacking OpenSSL source ===="
    echo

    local tarball; tarball=$(openssl_tarball_path)
    [ -f "$tarball" ] || fail "OpenSSL tarball not found: $tarball"

    # Unpack into flavor-specific openssl-src (next to openssl-build)
    /bin/rm -rf "$OPENSSL_SRC"
    /bin/mkdir -pv "$OPENSSL_SRC"
    run_checked /usr/bin/tar xf "$tarball" -C "$OPENSSL_SRC" --strip-components=1
}

download_openssl() {
    if [[ "$OPENSSL_VERSION" == "auto" ]]; then
        detect_latest_openssl
    fi

    enforce_openssl_version_constraint

    fetch_openssl
    unpack_openssl
}

build_openssl() {
    echo
    echo "==== Building OpenSSL ${OPENSSL_VERSION} as shared libs ===="
    echo

    plat_dependency_build_environment

    cd "$BUILD_FLAVOR_DIR" || fail "cannot enter $BUILD_FLAVOR_DIR"
    /bin/rm -rf "$OPENSSL_BUILD" "$OPENSSL_INSTALL"
    /bin/mkdir -pv "$OPENSSL_BUILD" "$OPENSSL_INSTALL"

    local target_archs=($(plat_target_archs "$ARCH"))

    local per_arch_installs=()
    local host_arch
    for host_arch in "${target_archs[@]}"; do
        local arch_build="${OPENSSL_BUILD}/${host_arch}"
        local arch_install="${OPENSSL_BUILD}/${host_arch}-install"
        /bin/mkdir -pv "$arch_build" "$arch_install"
        per_arch_installs+=("$arch_install")

        cd "$arch_build" || fail "cannot enter $arch_build"

        plat_configure_openssl "$host_arch" "$arch_install"

        run_checked /usr/bin/make -j"$BUILD_JOBS"
        run_checked /usr/bin/make $(plat_openssl_install_targets)
        cd "$BUILD_FLAVOR_DIR" || fail "cannot enter $BUILD_FLAVOR_DIR"
    done

    /bin/cp -R "${per_arch_installs[0]}/"* "$OPENSSL_INSTALL/"

    plat_merge_openssl "${per_arch_installs[0]}" "${per_arch_installs[1]:-}"
}

detect_latest_xz() {
    echo "Detecting latest stable xz version..."

    local latest_url=$(/usr/bin/curl -s --head --max-time 10 --proto '=https' -w '%{redirect_url}' https://github.com/tukaani-project/xz/releases/latest 2>/dev/null || echo "")

    local tag=""
    if [[ "$latest_url" =~ /tag/v([^/]+)$ ]]; then
        tag="${BASH_REMATCH[1]}"
    fi
    if [ -n "$tag" ] && is_version_string "$tag"; then
        XZ_VERSION="$tag"
        echo "  Detected: $XZ_VERSION"
    else
        XZ_VERSION="5.8.3"
        echo "  ${RED}Detection failed - falling back to $XZ_VERSION${RESET}"
    fi
    echo
}

xz_tarball_path() { echo "$DOWNLOAD_DIR/xz-${XZ_VERSION}.tar.gz"; }

fetch_xz() {
    [ "$XZ_VERSION" = "none" ] && return 0

    echo
    echo "==== Downloading xz-utils ===="
    echo

    local tarball; tarball=$(xz_tarball_path)
    local url="https://github.com/tukaani-project/xz/releases/download/v${XZ_VERSION}/xz-${XZ_VERSION}.tar.gz"

    echo "Downloading xz-utils source (${XZ_VERSION})..."
    /bin/mkdir -pv "$DOWNLOAD_DIR"
    cd "$DOWNLOAD_DIR" || fail "cannot enter $DOWNLOAD_DIR"

    if [ -f "$tarball" ]; then
        echo "  xz tarball already present in downloads"
    else
        download_to "$url" "$tarball" || fail "could not download $url"
    fi
}

unpack_xz() {
    [ "$XZ_VERSION" = "none" ] && return 0

    echo
    echo "==== Unpacking xz-utils source ===="
    echo

    local tarball; tarball=$(xz_tarball_path)
    [ -f "$tarball" ] || fail "xz tarball not found: $tarball"

    /bin/rm -rf "$XZ_SRC"
    /bin/mkdir -pv "$XZ_SRC"
    run_checked /usr/bin/tar xf "$tarball" -C "$XZ_SRC" --strip-components=1
}

download_xz() {
    [ "$XZ_VERSION" = "none" ] && return 0

    if [[ "$XZ_VERSION" == "auto" ]]; then
        detect_latest_xz
    fi

    fetch_xz
    unpack_xz
}

build_xz() {
    [ "$XZ_VERSION" = "none" ] && return 0

    echo
    echo "==== Building xz-utils ${XZ_VERSION} as static library ===="
    echo

    plat_dependency_build_environment

    cd "$BUILD_FLAVOR_DIR" || fail "cannot enter $BUILD_FLAVOR_DIR"
    /bin/rm -rf "$XZ_BUILD" "$XZ_INSTALL"
    /bin/mkdir -pv "$XZ_BUILD" "$XZ_INSTALL"

    local target_archs=($(plat_target_archs "$ARCH"))

    local per_arch_installs=()
    local host_arch
    for host_arch in "${target_archs[@]}"; do
        local arch_build="${XZ_BUILD}/${host_arch}"
        local arch_install="${XZ_BUILD}/${host_arch}-install"
        /bin/mkdir -pv "$arch_build" "$arch_install"
        per_arch_installs+=("$arch_install")

        cd "$arch_build" || fail "cannot enter $arch_build"

        plat_configure_xz "$host_arch" "$arch_install"

        /usr/bin/make -j"$BUILD_JOBS"
        /usr/bin/make install
        cd "$BUILD_FLAVOR_DIR" || fail "cannot enter $BUILD_FLAVOR_DIR"
    done

    # Copy first arch install as base
    /bin/cp -R "${per_arch_installs[0]}/"* "$XZ_INSTALL/"

    plat_merge_static_lib "$XZ_INSTALL/lib/liblzma.a" \
        "${per_arch_installs[0]}/lib/liblzma.a" "${per_arch_installs[1]:-}/lib/liblzma.a"

    echo "  Static liblzma built at: $XZ_INSTALL/lib/liblzma.a"
    /usr/bin/file "$XZ_INSTALL/lib/liblzma.a"
}

# zstd: Python 3.14 added compression.zstd (_zstd). Built from source and linked statically, as
# liblzma is: left to itself, configure found the build machine's libzstd through pkg-config (a
# Homebrew one), and _zstd then depended on /opt/homebrew/.../libzstd.1.dylib, which no other Mac
# has.
zstd_wanted() {
    [ "$ZSTD_VERSION" = "none" ] && return 1
    local minor="${MAJOR_MINOR#3.}"
    case "$minor" in
        ""|*[!0-9]*) return 1 ;;
    esac
    [ "$minor" -ge 14 ]
}

detect_latest_zstd() {
    echo "Detecting latest stable zstd version..."

    # The repository moved from facebook/zstd to meta/zstd. The old address's releases/latest
    # redirects to the new releases/latest, not to a tag, so detection there always fell back.
    local latest_url=$(/usr/bin/curl -s --head --max-time 10 --proto '=https' -w '%{redirect_url}' https://github.com/meta/zstd/releases/latest 2>/dev/null || echo "")

    local tag=""
    if [[ "$latest_url" =~ /tag/v([0-9][0-9.]*)$ ]]; then
        tag="${BASH_REMATCH[1]}"
    fi
    if [ -n "$tag" ] && is_version_string "$tag"; then
        ZSTD_VERSION="$tag"
        echo "  Detected: $ZSTD_VERSION"
    else
        ZSTD_VERSION="1.5.7"
        echo "  ${RED}Detection failed - falling back to $ZSTD_VERSION${RESET}"
    fi
    echo
}

zstd_tarball_path() { echo "$DOWNLOAD_DIR/zstd-${ZSTD_VERSION}.tar.gz"; }

fetch_zstd() {
    zstd_wanted || return 0

    echo
    echo "==== Downloading zstd ===="
    echo

    local tarball; tarball=$(zstd_tarball_path)
    local url="https://github.com/meta/zstd/releases/download/v${ZSTD_VERSION}/zstd-${ZSTD_VERSION}.tar.gz"

    echo "Downloading zstd source (${ZSTD_VERSION})..."
    /bin/mkdir -pv "$DOWNLOAD_DIR"
    cd "$DOWNLOAD_DIR" || fail "cannot enter $DOWNLOAD_DIR"

    if [ -f "$tarball" ]; then
        echo "  zstd tarball already present in downloads"
    else
        download_to "$url" "$tarball" || fail "could not download $url"
    fi
}

unpack_zstd() {
    zstd_wanted || return 0

    echo
    echo "==== Unpacking zstd source ===="
    echo

    local tarball; tarball=$(zstd_tarball_path)
    [ -f "$tarball" ] || fail "zstd tarball not found: $tarball"

    /bin/rm -rf "$ZSTD_SRC"
    /bin/mkdir -pv "$ZSTD_SRC"
    run_checked /usr/bin/tar xf "$tarball" -C "$ZSTD_SRC" --strip-components=1
}

download_zstd() {
    zstd_wanted || return 0

    if [[ "$ZSTD_VERSION" == "auto" ]]; then
        detect_latest_zstd
    fi

    fetch_zstd
    unpack_zstd
}

# libzstd.a for each architecture (merged for universal), with its three public headers
build_zstd() {
    zstd_wanted || return 0

    echo
    echo "==== Building zstd ${ZSTD_VERSION} as static library ===="
    echo

    plat_dependency_build_environment

    cd "$BUILD_FLAVOR_DIR" || fail "cannot enter $BUILD_FLAVOR_DIR"
    /bin/rm -rf "$ZSTD_BUILD" "$ZSTD_INSTALL"
    /bin/mkdir -pv "$ZSTD_BUILD" "$ZSTD_INSTALL/lib" "$ZSTD_INSTALL/include"

    local target_archs=($(plat_target_archs "$ARCH"))

    local per_arch_libs=()
    local host_arch
    for host_arch in "${target_archs[@]}"; do
        # zstd's library builds inside its own source tree, so one copy per architecture
        local arch_src="${ZSTD_BUILD}/${host_arch}"
        run_checked /bin/cp -R "$ZSTD_SRC" "$arch_src"
        plat_build_zstd_lib "$host_arch" "$arch_src/lib"
        per_arch_libs+=("$arch_src/lib/libzstd.a")
    done

    run_checked /bin/cp "${per_arch_libs[0]}" "$ZSTD_INSTALL/lib/libzstd.a"
    plat_merge_static_lib "$ZSTD_INSTALL/lib/libzstd.a" "${per_arch_libs[0]}" "${per_arch_libs[1]:-}"
    run_checked /bin/cp "$ZSTD_SRC/lib/zstd.h" "$ZSTD_SRC/lib/zstd_errors.h" "$ZSTD_SRC/lib/zdict.h" "$ZSTD_INSTALL/include/"

    echo "  Static libzstd built at: $ZSTD_INSTALL/lib/libzstd.a"
    /usr/bin/file "$ZSTD_INSTALL/lib/libzstd.a"
}

setup_lzma_module() {
    [ "$XZ_VERSION" = "none" ] && return 0

    echo
    echo "==== Configuring _lzma module for static liblzma linkage ===="
    echo

    local setup_local="$PYTHON_SRC/Modules/Setup.local"

    # Drop any block a previous run of this function left behind before writing a
    # fresh one. Appending blindly duplicated the module definition whenever the
    # step ran twice against a source tree that was not re-unpacked, which is the
    # normal case under the replay cache: a step may re-execute while the tree
    # it edits survives from the run before.
    if [ -f "$setup_local" ]; then
        local filtered="${setup_local}.tmp"
        /usr/bin/grep -v -E '^\*shared\*$|^_lzma _lzmamodule\.c ' "$setup_local" > "$filtered"
        /bin/mv "$filtered" "$setup_local"
    fi

    # *shared* marker makes the module build as a .so in lib-dynload/ rather than
    # being compiled statically into libpython. The liblzma.a is still linked
    # statically into _lzma.so itself, so there is no dynamic liblzma dependency.
    # The redirect has to be checked: unchecked, this function returned the exit
    # status of the trailing "cat", so a write that failed (missing or read-only
    # Modules/) still reported success. Under the cache that is recorded as a
    # satisfied step, and Python is then configured without _lzma for good.
    printf '*shared*\n_lzma _lzmamodule.c -I%s/include %s/lib/liblzma.a\n' \
        "$XZ_INSTALL" "$XZ_INSTALL" >> "$setup_local" \
        || fail "could not write $setup_local"
    echo "  Written to $setup_local:"
    /bin/cat "$setup_local"
}

copy_and_relocate_openssl_dylibs() {
    echo
    echo "==== Copying and relocating bundled OpenSSL shared libraries ===="
    echo

    plat_install_openssl_libs
}

configure_python() {
    echo
    echo "==== Configuring Python ===="
    echo

    cd "$PYTHON_SRC" || fail "cannot enter $PYTHON_SRC"
    /bin/mkdir -pv "$INSTALL_DIR"
    
    # Clean any previous build artifacts that might have wrong architecture
    echo "  Cleaning previous build artifacts..."
    /usr/bin/make distclean 2>/dev/null

    # CPython's distclean target deletes Modules/Setup.local along with the
    # generated makefiles, so the _lzma definition written earlier is gone by
    # now and has to be re-asserted before ./configure looks at it. On a freshly
    # unpacked tree distclean finds no Makefile and does nothing, which is why
    # the sequential build never noticed; re-running against an existing tree
    # would have silently dropped the module.
    setup_lzma_module

    local -a flags=(
        --enable-shared
        --with-lto
        --prefix="$INSTALL_DIR"
        --with-openssl="$OPENSSL_INSTALL"
        "$(plat_python_openssl_rpath_flag)"
        --disable-tkinter
        # _decimal from CPython's own libmpdec: with the default (a system libmpdec, which macOS
        # and most Linux systems lack) configure silently fell back to the slow pure-Python decimal
        --with-system-libmpdec=no
    )

    # PGO, which runs the new interpreter: not in a cross build (plat_python_pgo_flag)
    local pgo_flag="$(plat_python_pgo_flag)"
    if [ -n "$pgo_flag" ]; then
        flags+=("$pgo_flag")
    fi

    # A system with no such flag (Linux) adds nothing, not an empty argument
    local environment_flag="$(plat_python_environment_flag)"
    if [ -n "$environment_flag" ]; then
        flags+=("$environment_flag")
    fi

    local ldflags=""
    if [ "$XZ_VERSION" != "none" ]; then
        # Point Python's configure at the static liblzma headers/lib so it can
        # find lzma.h. Since only liblzma.a exists (--disable-shared), the linker
        # will always pick the static archive.
        flags+=(CPPFLAGS="-I${XZ_INSTALL}/include")
        ldflags="-L${XZ_INSTALL}/lib"
    fi
    # The system's own library search folders (Linux: the static dependencies' lib folder, so
    # configure's feature checks, which link "-lsqlite3", find our SQLite rather than needing the
    # build machine's libsqlite3-dev). One LDFLAGS: configure takes the last one given.
    local platform_ldflags="$(plat_python_ldflags)"
    if [ -n "$platform_ldflags" ]; then
        ldflags="${ldflags:+$ldflags }$platform_ldflags"
    fi
    if [ -n "$ldflags" ]; then
        flags+=(LDFLAGS="$ldflags")
    fi

    plat_python_configure_arch_flags
    flags+=(${PLAT_PYTHON_CONFIGURE_FLAGS[@]+"${PLAT_PYTHON_CONFIGURE_FLAGS[@]}"})

    if zstd_wanted; then
        flags+=(LIBZSTD_CFLAGS="-I${ZSTD_INSTALL}/include")
        flags+=(LIBZSTD_LIBS="${ZSTD_INSTALL}/lib/libzstd.a")
    fi

    # pkg-config sees none of the build machine's libraries: what configure finds that way (a
    # Homebrew libzstd, a Homebrew liblzma when --lzma-version is not given) is linked from where
    # it lies and missing on every other machine. Our own dependencies are handed over above.
    local no_pkgconfig="${BUILD_FLAVOR_DIR}/no-pkgconfig"
    /bin/mkdir -p "$no_pkgconfig"
    PKG_CONFIG_LIBDIR="$no_pkgconfig" PKG_CONFIG_PATH="" run_checked ./configure "${flags[@]}"

}

build_and_install() {
    echo
    echo "==== Building and installing Python ===="
    echo

    # A playlist step starts in whatever directory replay was launched from, so
    # the build has to place itself; the sequential path is already here.
    cd "$PYTHON_SRC" || fail "cannot enter $PYTHON_SRC"

    run_checked /usr/bin/make -j"$BUILD_JOBS"
    run_checked /usr/bin/make install
}

fix_helper_shebangs() {
    echo "Fixing absolute shebangs in helper scripts..."

    local bin_dir="$INSTALL_DIR/bin"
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

fix_pkgconfig() {
    echo "Fixing absolute paths in pkg-config files..."
    local pc_dir="$INSTALL_DIR/lib/pkgconfig"

    local pc
    for pc in "$pc_dir"/*.pc; do
        [ -f "$pc" ] || continue
        [ -L "$pc" ] && continue  # skip symlinks

        echo "  Updating $pc"
        # Replace absolute prefix with ${prefix} (already is) and ensure no hard absolute
        plat_sed_in_place "s|^prefix=.*|prefix=\${pcfiledir}/../..|" "$pc"  # relative from .pc location
        plat_sed_in_place "s|$INSTALL_DIR|\${prefix}|g" "$pc"
    done
}

strip_debug_symbols() {
    echo
    echo "==== Stripping debug symbols ===="
    echo

    plat_strip_debug_symbols
}

make_relocatable() {
    echo
    echo "==== Making libpython and python${MAJOR_MINOR} tool relocatable ===="
    echo

    plat_relocate_libpython
}

relocate_ssl_extensions() {
    echo
    echo "==== Relocating OpenSSL references in _ssl and _hashlib extensions ===="
    echo

    plat_relocate_ssl_extensions
}

# Remove LC_RPATH entries that point into the build tree.
#
# Python is configured with --with-openssl-rpath=auto, which bakes the build's
# OpenSSL directory into _ssl and _hashlib as a runtime search path. Nothing in
# the finished distribution resolves through it - every dependency is rewritten
# to @executable_path or is a system library - so what it leaves behind is an
# absolute path from the machine that did the build, embedded in a shipped
# binary. It also hides a real hazard: an @rpath-style install name would
# silently keep working on the build machine and nowhere else.
strip_build_rpaths() {
    echo
    echo "==== Removing rpaths that point into the build tree ===="
    echo

    plat_strip_build_search_paths
}

verify_lzma_static() {
    [ "$XZ_VERSION" = "none" ] && return 0

    echo
    echo "==== Verifying _lzma has no dynamic liblzma dependency ===="
    echo

    local dynload_dir="$INSTALL_DIR/lib/python${MAJOR_MINOR}/lib-dynload"
    local found_lzma=false

    local ext
    for ext in "$dynload_dir"/_lzma*.so; do
        [ -f "$ext" ] || continue
        found_lzma=true

        echo "  Checking: $ext"
        local lzma_dylib_ref=$(plat_binary_deps "$ext" | /usr/bin/grep "liblzma" || echo "")

        if [ -n "$lzma_dylib_ref" ]; then
            echo "  ${RED}FAIL: _lzma has dynamic dependency on liblzma:${RESET}"
            echo "  $lzma_dylib_ref"
            exit 1
        else
            echo "  ${GREEN}OK: no dynamic liblzma dependency${RESET}"
        fi
    done

    if ! $found_lzma; then
        # An explicit --lzma-version was given, so a missing extension means the
        # build did not do what was asked. Warning here let a distribution
        # without _lzma pass verification, and under the cache that verdict
        # would then be reused on every later run.
        fail "_lzma extension not found in lib-dynload, but lzma ${XZ_VERSION} was requested"
    fi
}

install_additional_modules() {
    plat_post_install_modules
}

deployment_cleanup() {
    echo
    echo "==== Performing deployment cleanup ===="
    echo

    # Everything below deletes relative to this directory. A playlist step starts
    # in replay's working directory, not here, so a failed cd would aim a series
    # of "rm -rf" at whatever tree the build happened to be launched from.
    cd "$INSTALL_DIR" || fail "cannot enter $INSTALL_DIR"

    echo "  Removing share/man/"
    /bin/rm -rfv share/man

    echo "  Removing config directory (static lib + build files)"
    /bin/rm -rfv "lib/python${MAJOR_MINOR}/$(plat_config_dir_name "$MAJOR_MINOR")"

    echo "  Removing *-intel64 binaries (universal build)"
    /bin/rm -fv bin/*-intel64

    echo "  Removing always-unneeded stdlib components"
    /bin/rm -rfv lib/python${MAJOR_MINOR}/{tkinter,idlelib,test,ensurepip,venv,distutils/command,turtledemo} \
                 lib/python${MAJOR_MINOR}/turtle.py

    echo "  Removing test/debug extensions"
    /bin/rm -fv lib/python${MAJOR_MINOR}/lib-dynload/_test*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/_ctypes_test*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/_remote_debugging*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/_xxtestfuzz*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/xxlimited*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/xxsubtype*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/_testmultiphase*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/_testsinglephase*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/_testimportmultiple*.so \
                lib/python${MAJOR_MINOR}/lib-dynload/_testclinic_limited*.so

    echo "  Removing all tests directories"
    /usr/bin/find lib/python${MAJOR_MINOR} -type d -name "tests" -exec /bin/rm -rfv {} +

    echo "  Removing precompiled bytecode"
    /usr/bin/find lib/python${MAJOR_MINOR} -type d -name "__pycache__" -exec /bin/rm -rfv {} +
    /usr/bin/find lib/python${MAJOR_MINOR} -name "*.py[co]" -exec /bin/rm -v {} \;
}

# Take the build machine's paths out of the text files of the distribution.
#
# Python records its configure-time world in three generated files
# (_sysconfigdata_*.py, _sysconfig_vars_*.json, build-details.json), and pip
# lists the bytecode it compiled in each package's RECORD - under
# PYTHONPYCACHEPREFIX, so those entries name files that are not in the
# distribution at all. Every one of them spells out the absolute path of the
# build directory, user name included, and ships it to every machine.
#
# Nothing resolves through these paths: the build directory is gone or renamed
# by the time the distribution is used, and sysconfig derives prefix and the
# install paths from the running interpreter. So they are rewritten to a fixed
# placeholder rather than made "correct", which no fixed text could be for a
# tree that is copied into an app bundle.
#
# This must run after everything that reads sysconfig to compile or install
# (the pip installs build regex from source), hence last in post-processing.
#
# Not covered: libpython and libcrypto carry the same path as compiled-in
# strings (the configured prefix, OpenSSL's OPENSSLDIR). Rewriting those means
# configuring both builds with a different prefix, not editing text.
BUILD_PATH_PLACEHOLDER="/embedded-python-build"

scrub_build_paths() {
    echo
    echo "==== Removing build machine paths from text files ===="
    echo

    # Every grep and sed below runs with LC_ALL=C, so the path is compared byte
    # for byte. In a UTF-8 locale grep does not match on a line holding a byte
    # that is not valid UTF-8 (the final check would pass over it), and sed
    # refuses the whole file with "illegal byte sequence".
    local record
    local kept
    local status
    local records=$(/usr/bin/find "$INSTALL_DIR" -type f -name RECORD -path '*.dist-info/*')
    while IFS= read -r record; do
        [ -z "$record" ] && continue
        LC_ALL=C /usr/bin/grep -qF -- "${BUILD_FLAVOR_DIR}/" "$record"
        status=$?
        [ "$status" -ne 0 ] && continue

        # grep -v exits 1 when it keeps no line at all, which is not a failure.
        kept="${record}.scrubbed"
        LC_ALL=C /usr/bin/grep -vF -- "${BUILD_FLAVOR_DIR}/" "$record" > "$kept"
        status=$?
        if [ "$status" -gt 1 ]; then
            /bin/rm -f "$kept"
            fail "cannot filter $record"
        fi
        /bin/mv -f "$kept" "$record"
        status=$?
        if [ "$status" -ne 0 ]; then
            /bin/rm -f "$kept"
            fail "cannot replace $record"
        fi
        echo "  Dropped out-of-tree entries from ${record#"$INSTALL_DIR"/}"
    done <<< "$records"

    # The path is data here, not a pattern: escape what sed would interpret.
    local pattern=$(printf '%s' "$BUILD_FLAVOR_DIR" | LC_ALL=C /usr/bin/sed 's/[][\.*^$|]/\\&/g')

    local text_file
    local text_files=$(LC_ALL=C /usr/bin/grep -rIlF -- "$BUILD_FLAVOR_DIR" "$INSTALL_DIR")
    while IFS= read -r text_file; do
        [ -z "$text_file" ] && continue
        [ -L "$text_file" ] && continue
        LC_ALL=C plat_sed_in_place "s|${pattern}|${BUILD_PATH_PLACEHOLDER}|g" "$text_file"
        status=$?
        [ "$status" -ne 0 ] && fail "cannot rewrite $text_file"
        echo "  Rewrote ${text_file#"$INSTALL_DIR"/}"
    done <<< "$text_files"

    # sysconfig also snapshots the builder's per-user site directory
    # ("userbase": "/Users/<name>/.local"). It is recomputed from the running
    # user's home on every use, so the recorded one is only a name to leak.
    local home_pattern
    local sysconfig_file
    if [ -n "${HOME:-}" ] && [ "$HOME" != "/" ]; then
        home_pattern=$(printf '%s' "$HOME" | LC_ALL=C /usr/bin/sed 's/[][\.*^$|]/\\&/g')
        for sysconfig_file in "$INSTALL_DIR/lib/python${MAJOR_MINOR}"/_sysconfig*; do
            [ -f "$sysconfig_file" ] || continue
            LC_ALL=C /usr/bin/grep -qF -- "$HOME/" "$sysconfig_file"
            status=$?
            [ "$status" -ne 0 ] && continue
            LC_ALL=C plat_sed_in_place "s|${home_pattern}/|~/|g" "$sysconfig_file"
            status=$?
            [ "$status" -ne 0 ] && fail "cannot rewrite $sysconfig_file"
            echo "  Rewrote the home directory in ${sysconfig_file#"$INSTALL_DIR"/}"
        done
    fi

    local leftover=$(LC_ALL=C /usr/bin/grep -rIlF -- "$BUILD_FLAVOR_DIR" "$INSTALL_DIR")
    if [ -n "$leftover" ]; then
        echo "$leftover" | LC_ALL=C /usr/bin/sed 's|^|    |'
        fail "text files still name the build directory $BUILD_FLAVOR_DIR"
    fi

    # -I above skipped the binaries; say what is left in them instead of
    # letting "OK" read as "the path is gone".
    local binaries=$(LC_ALL=C /usr/bin/grep -rlF -- "$BUILD_FLAVOR_DIR" "$INSTALL_DIR")
    echo "  ${GREEN}OK: no text file names $BUILD_FLAVOR_DIR${RESET}"
    if [ -n "$binaries" ]; then
        echo "  Still present as compiled-in strings (not rewritten):"
        while IFS= read -r text_file; do
            echo "    ${text_file#"$INSTALL_DIR"/}"
        done <<< "$binaries"
    fi

    # Anything else naming the builder's home is reported, not fatal: a module
    # installed later may legitimately record where it came from.
    local home_refs
    if [ -n "${HOME:-}" ] && [ "$HOME" != "/" ]; then
        home_refs=$(LC_ALL=C /usr/bin/grep -rIlF -- "$HOME/" "$INSTALL_DIR")
        if [ -n "$home_refs" ]; then
            echo "  ${RED}Warning: text files still name $HOME:${RESET}"
            echo "$home_refs" | LC_ALL=C /usr/bin/sed 's|^|    |'
        fi
    fi
}

calc_size() {
    local dir="$1"
    if [ -d "$dir" ]; then
        /usr/bin/du -shk "$dir" | cut -f1 | /usr/bin/awk '{printf "%.2f MB\n", $1/1024}'
    else
        echo "0B"
    fi
}

finalize() {
    echo
    echo "==== Moving final installation to $FINAL_DIR ===="
    echo

    check_output_dir
    /bin/rm -rf "$FINAL_DIR"  # remove dir from prior run if exists
    /bin/mkdir -pv "$(/usr/bin/dirname "$FINAL_DIR")"
    /bin/mv -v "$INSTALL_DIR" "$FINAL_DIR"
}

# The replay build copies instead of moving. Moving would consume the very tree
# the expensive steps declared as their output: the next run would find those
# outputs gone, miss on every one of them, and rebuild Python from scratch -
# which is the whole thing the cache exists to avoid. On APFS "cp -c" clones the
# tree, so the copy costs almost nothing and no space until one side is written.
finalize_copy() {
    echo
    echo "==== Copying final installation to $FINAL_DIR ===="
    echo

    # Test for the interpreter, not just the directory: an earlier phase that
    # failed part way can leave an $INSTALL_DIR containing nothing but the lib/
    # that copy_and_relocate_openssl_dylibs creates, and a -d test would happily
    # publish that empty tree as the finished distribution.
    [ -x "$INSTALL_DIR/bin/python${MAJOR_MINOR}" ] \
        || fail "nothing to finalize: no interpreter at $INSTALL_DIR/bin/python${MAJOR_MINOR}"

    check_output_dir
    /bin/rm -rf "$FINAL_DIR"  # remove dir from prior run if exists
    /bin/mkdir -pv "$(/usr/bin/dirname "$FINAL_DIR")"

    plat_clone_tree "$INSTALL_DIR" "$FINAL_DIR"
}

rename_build_artifacts() {
    echo
    echo "==== Renaming build flavor directory to: ${BUILD_FLAVOR_DIR}.last ===="
    echo

    if [ -d "${BUILD_FLAVOR_DIR}.last" ]; then
        /bin/rm -rf "${BUILD_FLAVOR_DIR}.last"
    fi
    /bin/mv -v "$BUILD_FLAVOR_DIR" "${BUILD_FLAVOR_DIR}.last"
}

print_summary() {
    echo
    echo "==== Build summary ===="
    echo
    echo "Relocatable ${ARCH} Python ${VERSION} ready in: $FINAL_DIR"
    echo "Size: $(calc_size "$FINAL_DIR")"
    echo "Invoke with: $FINAL_DIR/bin/python${MAJOR_MINOR}"
    echo "Next steps:"
    echo "  1. Install modules: ./install_modules.sh --python-dir \"$FINAL_DIR/bin/python${MAJOR_MINOR}\" module"
    echo "  2. Thin further if needed: ./thin_python_distribution.sh \"$FINAL_DIR\" ..."
    echo "  3. Bundle and test in your app"
    echo
}

# ===========================================================================
# Replay build engine
#
# The same build phases, expressed as a playlist instead of a call sequence.
# "replay" reads the file, derives an execution graph from the files each step
# declares it consumes and produces, runs independent steps concurrently, and
# with --cache skips any step whose declared world is unchanged since the last
# run. Nothing below reimplements a build phase: every step re-invokes this
# script with --task, so the sequential path and the playlist path execute the
# very same functions.
# ===========================================================================

# A stamp is an "this step really ran" token. Its content changes on every
# execution, and each coarse in-place phase declares the previous phase's stamp
# as an input, so re-executing one phase always drags its dependents along.
#
# Stamps are what make the in-place phases safe to cache. Those phases mutate a
# shared tree rather than producing a file of their own, and the tempting
# alternative - having post-processing declare the interpreter it strips as an
# input - is wrong in a way that is easy to miss: a re-run of "make install"
# restores a pristine, unstripped, non-relocatable tree, and if the fingerprint
# of that tree happened to match, post-processing would be skipped over it.
write_stamp() {
    local name="$1"
    /bin/mkdir -p "$STAMP_DIR" || fail "cannot create $STAMP_DIR"
    printf '%s pid=%s token=%s\n' \
        "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$$" "${RANDOM}${RANDOM}${RANDOM}" \
        > "${STAMP_DIR}/${name}.stamp" || fail "cannot write stamp: $name"
}

stamp_path() { echo "${STAMP_DIR}/$1.stamp"; }

# --- composite phases, one playlist step each ------------------------------

# configure_python runs "make distclean", which deletes every object file and
# the built library along with the generated makefiles, and then regenerates a
# byte-identical Makefile. Ordering the build behind the Makefile alone would
# therefore let it cache-HIT over a source tree whose objects were just wiped:
# the interpreter it declares still sits in the install directory, untouched by
# distclean, so nothing in its declared world changed. The result would be a
# green build that silently ships the previous distribution - linked against the
# previous OpenSSL, if that is what forced the reconfigure. The stamp closes it.
task_configure_python() {
    configure_python
    write_stamp configure-python
}

task_build_python() {
    build_and_install
    write_stamp build-python
}

# Everything that rewrites the installed tree in place, in the same order the
# sequential build applies it. Kept as one coarse step because these phases
# share a single mutable tree: split apart they would all have to declare the
# same output, which replay rejects, and they are fast next to the build anyway.
task_postprocess() {
    fix_pkgconfig
    make_relocatable
    copy_and_relocate_openssl_dylibs
    relocate_ssl_extensions
    strip_build_rpaths
    verify_lzma_static
    install_additional_modules
    fix_helper_shebangs
    strip_debug_symbols
    deployment_cleanup
    scrub_build_paths
    write_stamp postprocess
}

# Declares no outputs, so replay never caches it: the checks and the test suite
# run on every invocation, which is what you want from a verification phase.
task_verify() {
    # The required modules: the base set, and _lzma and _zstd when this build makes them
    VERIFY_REQUIRED_MODULES="$VERIFY_BASE_MODULES"
    if [ "$XZ_VERSION" != "none" ]; then
        VERIFY_REQUIRED_MODULES="$VERIFY_REQUIRED_MODULES _lzma"
    fi
    if zstd_wanted; then
        VERIFY_REQUIRED_MODULES="$VERIFY_REQUIRED_MODULES _zstd"
    fi
    verify_universal_binaries
    verify_external_dependencies
    verify_python_symlinks
    verify_file_modes
    verify_no_build_paths
    run_tests
    verify_required_modules
    print_summary
}

# --- single-step entry point -----------------------------------------------

# Invoked as: build-embedded-python.sh --task=NAME --start-dir=... <resolved versions>
# Versions arrive already resolved, so a step never re-runs network detection
# and never disagrees with its siblings about what is being built.
run_task() {
    validate_arch

    if [ "$VERSION" = "auto" ]; then
        fail "--task requires a resolved --version (got \"auto\")"
    fi

    compute_paths

    # A phase is handed only the versions it reads, so any it was not handed
    # still holds its default. Catch the case where that default reached a phase
    # that needed the real value, rather than letting it build a URL containing
    # the word "auto" or silently skip an lzma check that "none" disables.
    case "$TASK" in
        fetch_openssl|unpack_openssl|build_openssl)
            [ "$OPENSSL_VERSION" = "auto" ] && fail "task $TASK requires a resolved --openssl-version"
            ;;
    esac
    case "$TASK" in
        fetch_zstd|unpack_zstd|build_zstd)
            [ "$ZSTD_VERSION" = "auto" ] && fail "task $TASK requires a resolved --zstd-version"
            ;;
    esac
    case "$TASK" in
        fetch_xz|unpack_xz|build_xz|setup_lzma_module)
            case "$XZ_VERSION" in
                auto|none) fail "task $TASK requires a resolved --lzma-version (got \"$XZ_VERSION\")" ;;
            esac
            ;;
    esac

    # prepare() normally does this; a playlist step never calls prepare.
    /bin/mkdir -p -m 700 "${PYTHONPYCACHEPREFIX}"

    case "$TASK" in
        fetch_python)        fetch_python ;;
        unpack_python)       unpack_python ;;
        fetch_openssl)       fetch_openssl ;;
        unpack_openssl)      unpack_openssl ;;
        build_openssl)       build_openssl ;;
        fetch_xz)            fetch_xz ;;
        unpack_xz)           unpack_xz ;;
        build_xz)            build_xz ;;
        fetch_zstd)          fetch_zstd ;;
        unpack_zstd)         unpack_zstd ;;
        build_zstd)          build_zstd ;;
        setup_lzma_module)   setup_lzma_module ;;
        configure_python)    task_configure_python ;;
        build_python)        task_build_python ;;
        # The other dependency builds set up their environment themselves; a sequential build
        # reaches this one with it already set (Linux cross build: the target's compiler for zlib)
        build_deps)          plat_dependency_build_environment; plat_build_extra_dependencies ;;
        # prepare() sets up the system's tools in a sequential build (Linux: patchelf), which
        # postprocess uses
        postprocess)         plat_prepare_tools; task_postprocess ;;
        finalize)            finalize_copy ;;
        verify)              task_verify ;;
        *) fail "unknown --task: $TASK" ;;
    esac
}

# --- playlist generation ---------------------------------------------------

json_escape() {
    printf '%s' "$1" | /usr/bin/sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

json_string_array() {
    local out="" first=true item
    for item in "$@"; do
        if $first; then first=false; else out="${out}, "; fi
        out="${out}\"$(json_escape "$item")\""
    done
    printf '[%s]' "$out"
}

TASK_ARGS=()

# The command line a step is invoked with, carrying only the resolved values
# that its phase actually reads.
#
# This is deliberately not "pass everything". replay identifies an action by its
# expanded command line, so a parameter a phase never looks at still becomes
# part of its identity: handing --openssl-version to the Python download would
# make bumping OpenSSL re-run the download, the xz build and the lzma module
# setup, none of which have anything to do with OpenSSL. Versions that a phase
# does not read are therefore left out, and the phases that must still re-run
# after such a bump are pulled in by their declared inputs instead, which is the
# honest reason for them to re-run.
#
# --version, --arch and --start-dir go to every step: all three define where the
# build tree lives, and every phase touches it.
set_task_arguments() {
    local task="$1"

    TASK_ARGS=(
        "--task=$task"
        "--start-dir=$START_DIR"
        "--version=$VERSION"
        "--arch=$ARCH"
    )

    # Read by the phases that name the OpenSSL tarball or report its version.
    case "$task" in
        fetch_openssl|unpack_openssl|build_openssl)
            TASK_ARGS+=("--openssl-version=$OPENSSL_VERSION") ;;
    esac

    # Read by the xz phases, and by the phases that branch on whether lzma is
    # being built at all: configure_python adds the include/lib flags for it,
    # and postprocess runs verify_lzma_static only when it is enabled.
    case "$task" in
        fetch_xz|unpack_xz|build_xz|setup_lzma_module|configure_python|postprocess|verify)
            TASK_ARGS+=("--lzma-version=$XZ_VERSION") ;;
    esac

    # Read by the zstd phases, and by configure_python (the static library's flags) and verify
    # (whether _zstd is required).
    case "$task" in
        fetch_zstd|unpack_zstd|build_zstd|configure_python|verify)
            TASK_ARGS+=("--zstd-version=$ZSTD_VERSION") ;;
    esac

    # Only the phases that place or inspect the finished distribution.
    case "$task" in
        finalize|verify)
            TASK_ARGS+=("--output=$FINAL_DIR") ;;
    esac

    # The glibc floor (Linux only: on macOS, where it is ignored, it would only change the steps'
    # cache identity, owner 2026-11-12): checked when the tools are prepared (postprocess) and
    # against every binary (verify). An empty one is handed on too, so the step rejects it as the
    # sequential build does instead of taking the default
    case "$task" in
        postprocess|verify)
            if plat_uses_glibc_floor && [ -n "${GLIBC_FLOOR+set}" ]; then
                TASK_ARGS+=("--glibc-floor=$GLIBC_FLOOR")
            fi
            ;;
    esac
}

PLAYLIST_STEPS=()

# add_execute_step TASK [--inputs P...] [--outputs P...]
add_execute_step() {
    local task="$1"; shift
    local -a inputs=() outputs=()
    local bucket="in" arg

    for arg in "$@"; do
        case "$arg" in
            --inputs)  bucket="in";  continue ;;
            --outputs) bucket="out"; continue ;;
        esac
        if [ "$bucket" = "in" ]; then inputs+=("$arg"); else outputs+=("$arg"); fi
    done

    # Every step re-enters this script, and replay's cache identifies an action
    # by its expanded command line rather than by the bytes of the tool it
    # names. Editing a build phase would otherwise leave its stale product
    # cached, so the script is declared an input of every step that runs it.
    inputs+=("$SCRIPT_PATH")
    # And so is the platform layer it sources: an edit to platform/darwin.sh alone (a configure
    # target, a strip option) changes what a step does without changing this script, and so are
    # the files it copies or appends into the distribution (platform/*.py), and its awk programs
    local platform_file
    for platform_file in "$SCRIPT_DIR"/platform/*.sh "$SCRIPT_DIR"/platform/*.py "$SCRIPT_DIR"/platform/*.awk; do
        [ -f "$platform_file" ] && inputs+=("$platform_file")
    done

    set_task_arguments "$task"
    local -a args=("${TASK_ARGS[@]}")

    local step="  {
    \"action\": \"execute\",
    \"tool\": \"$(json_escape "$SCRIPT_PATH")\",
    \"arguments\": $(json_string_array "${args[@]}"),
    \"inputs\": $(json_string_array "${inputs[@]}")"

    if [ ${#outputs[@]} -gt 0 ]; then
        step="${step},
    \"outputs\": $(json_string_array "${outputs[@]}")"
    fi

    step="${step}
  }"

    PLAYLIST_STEPS+=("$step")
}

# replay expands ${VAR} in every path it is handed and treats an unresolvable
# one as a hard error. The generated playlist carries fully expanded absolute
# paths, so a literal "${" anywhere in a build path would be read as a variable
# reference that was never meant to be one.
check_paths_for_variable_syntax() {
    local p
    # SCRIPT_PATH is included because it is the "tool" of every action and an
    # entry in every inputs array: a checkout under a directory containing "${"
    # would produce a playlist replay rejects outright.
    for p in "$START_DIR" "$FINAL_DIR" "$SCRIPT_PATH"; do
        case "$p" in
            *'${'*) fail "path contains \${...}, which replay would try to expand: $p" ;;
        esac
    done
}

generate_playlist() {
    local playlist="$1"

    PLAYLIST_STEPS=()

    local py_tarball ossl_tarball xz_tarball
    py_tarball=$(python_tarball_path)
    ossl_tarball=$(openssl_tarball_path)
    xz_tarball=$(xz_tarball_path)

    local py_configure="$PYTHON_SRC/configure"
    local py_makefile="$PYTHON_SRC/Makefile"
    local setup_local="$PYTHON_SRC/Modules/Setup.local"
    local ossl_configure="$OPENSSL_SRC/Configure"
    local libssl="$OPENSSL_INSTALL/lib/$(plat_openssl_build_lib_file libssl)"
    local libcrypto="$OPENSSL_INSTALL/lib/$(plat_openssl_build_lib_file libcrypto)"
    local xz_configure="$XZ_SRC/configure"
    local liblzma="$XZ_INSTALL/lib/liblzma.a"
    local zstd_tarball zstd_makefile libzstd
    zstd_tarball=$(zstd_tarball_path)
    zstd_makefile="$ZSTD_SRC/lib/Makefile"
    libzstd="$ZSTD_INSTALL/lib/libzstd.a"
    local python_exe="$INSTALL_DIR/bin/python${MAJOR_MINOR}"
    local libpython="$INSTALL_DIR/lib/$(plat_libpython_file "$MAJOR_MINOR")"
    local final_exe="$FINAL_DIR/bin/python${MAJOR_MINOR}"

    # The compiler files a toolchain upgrade changes (plat_toolchain_inputs): declaring them makes
    # an upgrade invalidate everything compiled with the previous one.
    local -a toolchain=()
    local toolchain_file
    while IFS= read -r toolchain_file; do
        [ -n "$toolchain_file" ] && toolchain+=("$toolchain_file")
    done <<< "$(plat_toolchain_inputs)"

    # Python and OpenSSL are fetched, unpacked and built independently of each
    # other; the graph replay derives from these declarations is what lets the
    # two dependency builds and the three downloads overlap.
    add_execute_step fetch_python  --outputs "$py_tarball"
    add_execute_step unpack_python --inputs "$py_tarball" --outputs "$py_configure"

    add_execute_step fetch_openssl  --outputs "$ossl_tarball"
    add_execute_step unpack_openssl --inputs "$ossl_tarball" --outputs "$ossl_configure"
    # Each dependency build declares its include folder beside its libraries (owner, 2026-11-12):
    # were replay to restore the declared outputs into a cleaned build folder, configure would
    # otherwise find the libraries without their headers
    add_execute_step build_openssl \
        --inputs "$ossl_configure" ${toolchain[@]+"${toolchain[@]}"} \
        --outputs "$libssl" "$libcrypto" "$OPENSSL_INSTALL/include"

    # Inputs of the Python configure step, grown as the optional pieces are
    # switched on. Declaration order does not matter; presence does.
    local -a configure_inputs=("$py_configure" "$libssl" "$libcrypto")

    if [ "$XZ_VERSION" != "none" ]; then
        add_execute_step fetch_xz  --outputs "$xz_tarball"
        add_execute_step unpack_xz --inputs "$xz_tarball" --outputs "$xz_configure"
        add_execute_step build_xz \
            --inputs "$xz_configure" ${toolchain[@]+"${toolchain[@]}"} \
            --outputs "$liblzma" "$XZ_INSTALL/include"
        add_execute_step setup_lzma_module \
            --inputs "$liblzma" "$py_configure" \
            --outputs "$setup_local"

        configure_inputs+=("$liblzma" "$setup_local")
    fi

    if zstd_wanted; then
        add_execute_step fetch_zstd  --outputs "$zstd_tarball"
        add_execute_step unpack_zstd --inputs "$zstd_tarball" --outputs "$zstd_makefile"
        add_execute_step build_zstd \
            --inputs "$zstd_makefile" ${toolchain[@]+"${toolchain[@]}"} \
            --outputs "$libzstd" "$ZSTD_INSTALL/include"

        configure_inputs+=("$libzstd")
    fi

    # The libraries the system builds itself (Linux: zlib, bzip2, libffi, SQLite; none on macOS)
    local -a extra_outputs=()
    local extra_output
    while IFS= read -r extra_output; do
        [ -n "$extra_output" ] && extra_outputs+=("$extra_output")
    done <<< "$(plat_extra_dependency_outputs)"
    if [ ${#extra_outputs[@]} -gt 0 ]; then
        local -a deps_inputs=()
        if [ ${#toolchain[@]} -gt 0 ]; then
            deps_inputs=(--inputs "${toolchain[@]}")
        fi
        add_execute_step build_deps ${deps_inputs[@]+"${deps_inputs[@]}"} \
            --outputs "${extra_outputs[@]}"
        configure_inputs+=("${extra_outputs[@]}")
    fi

    add_execute_step configure_python \
        --inputs "${configure_inputs[@]}" ${toolchain[@]+"${toolchain[@]}"} \
        --outputs "$py_makefile" "$(stamp_path configure-python)"

    # Gated on the stamp rather than on the Makefile: configure regenerates that
    # file byte-identically after distclean has deleted the object tree, so the
    # Makefile alone cannot tell the build that its inputs are gone.
    #
    # The interpreter and libpython are declared as outputs even though the next
    # step strips and relocates them in place. replay snapshots a step's owned
    # paths at the end of the run, after the mutation, so the pair settles at a
    # fixed point and both skip on an unchanged rerun. Declaring them is what
    # makes deleting the install tree rebuild it.
    add_execute_step build_python \
        --inputs "$(stamp_path configure-python)" ${toolchain[@]+"${toolchain[@]}"} \
        --outputs "$python_exe" "$libpython" "$(stamp_path build-python)"

    # The bundled OpenSSL dylibs are both a real input (they are copied in from
    # the OpenSSL install) and a real product (the copies are stripped and given
    # relative install names). Declaring the copies as outputs is what notices
    # that someone deleted them from the install tree; the originals are read
    # and never modified, so declaring them as inputs is safe.
    add_execute_step postprocess \
        --inputs "$(stamp_path build-python)" "$libssl" "$libcrypto" \
        --outputs "$(stamp_path postprocess)" \
                  "$INSTALL_DIR/lib/$(plat_shared_lib_file libssl)" "$INSTALL_DIR/lib/$(plat_shared_lib_file libcrypto)"

    # Whole directories, not just the interpreter. The install tree is what is
    # actually copied, and the output tree is what must be rebuilt if anything
    # in it moved - which it routinely does, since the summary this build prints
    # points at install_modules.sh and thin_python_distribution.sh, and neither
    # of those touches bin/python3.X. Declaring only the interpreter would let a
    # thinned or extended distribution survive a rebuild that was meant to
    # replace it.
    add_execute_step finalize \
        --inputs "$(stamp_path postprocess)" "$INSTALL_DIR" \
        --outputs "$FINAL_DIR"

    # No declared outputs: never cached, so the tests run every time.
    add_execute_step verify --inputs "$final_exe"

    /bin/mkdir -p "$(/usr/bin/dirname "$playlist")" || fail "cannot create playlist directory"

    {
        echo "["
        local i last=$(( ${#PLAYLIST_STEPS[@]} - 1 ))
        for (( i = 0; i <= last; i++ )); do
            printf '%s' "${PLAYLIST_STEPS[i]}"
            if [ "$i" -lt "$last" ]; then echo ","; else echo; fi
        done
        echo "]"
    } > "$playlist" || fail "cannot write playlist: $playlist"

    echo "  Playlist written: $playlist (${#PLAYLIST_STEPS[@]} steps)"
}

# --- driver ----------------------------------------------------------------

# Resolve every "auto" version once, up front. The playlist then carries
# concrete versions in each step's command line, which both keeps the steps
# consistent with one another and makes a version bump change the identity of
# every action that depended on it.
resolve_versions() {
    echo
    echo "==== Resolving versions ===="
    echo

    if [ "$VERSION" = "auto" ]; then
        detect_latest_python
    fi

    compute_paths   # MAJOR_MINOR is needed by the OpenSSL constraint check
    # Before replay runs anything: its finalize step, or a cache hit restoring it, replaces $FINAL_DIR
    check_output_dir

    if [ "$OPENSSL_VERSION" = "auto" ]; then
        detect_latest_openssl
    fi
    enforce_openssl_version_constraint

    if [ "$XZ_VERSION" = "auto" ]; then
        detect_latest_xz
    fi

    # Not built for this Python (before 3.14): "none", so that a new zstd release does not change
    # the command line, and so the cache identity, of configure_python and verify
    if ! zstd_wanted; then
        ZSTD_VERSION="none"
    elif [ "$ZSTD_VERSION" = "auto" ]; then
        detect_latest_zstd
    fi

    echo "  Python  : $VERSION"
    echo "  OpenSSL : $OPENSSL_VERSION"
    if [ "$XZ_VERSION" = "none" ]; then
        echo "  lzma    : not built"
    else
        echo "  lzma    : $XZ_VERSION"
    fi
    if zstd_wanted; then
        echo "  zstd    : $ZSTD_VERSION"
    else
        echo "  zstd    : not built"
    fi
}

build_with_replay() {
    echo
    echo "==== Starting build (replay engine) ===="
    echo

    validate_arch
    plat_replay_supported || fail "--use-replay is not supported on this system yet; build without it"
    check_offline
    resolve_versions
    check_paths_for_variable_syntax

    local tools_dir="${BUILD_ROOT}/tools"
    local playlist="${BUILD_FLAVOR_DIR}/build-playlist.json"
    local cache_dir="${BUILD_ROOT}/.replay-cache"

    /bin/mkdir -pv -m 700 "${PYTHONPYCACHEPREFIX}"
    /bin/mkdir -pv "$DOWNLOAD_DIR"
    /bin/mkdir -pv "$BUILD_FLAVOR_DIR"

    echo
    echo "Python version : $VERSION"
    echo "Target architecture : $ARCH"
    echo "Build root     : $BUILD_ROOT"
    echo "Downloads      : $DOWNLOAD_DIR"
    echo "Build flavor dir : $BUILD_FLAVOR_DIR"
    echo "Final output   : $FINAL_DIR"
    echo

    local bootstrap="${SCRIPT_DIR}/replay_bootstrap.sh"
    [ -x "$bootstrap" ] || fail "replay_bootstrap.sh not found or not executable: $bootstrap"

    # --offline: only a replay already there (installed, bootstrapped earlier, or REPLAY_BIN),
    # never a release download or a clone
    local bootstrap_method="$REPLAY_BOOTSTRAP_METHOD"
    if [ "${PYEMBED_OFFLINE:-}" = "1" ]; then
        bootstrap_method="path"
    fi

    # Declared apart from its assignment: the bootstrap's status is checked, and `local` would hide it
    local replay_bin
    replay_bin=$("$bootstrap" \
        --min-version="$REPLAY_MIN_VERSION" \
        --tools-dir="$tools_dir" \
        --method="$bootstrap_method")
    local bootstrap_status=$?
    if [ "$bootstrap_status" -ne 0 ]; then
        fail "could not obtain replay >= $REPLAY_MIN_VERSION"
    fi

    echo
    echo "==== Generating playlist ===="
    echo
    generate_playlist "$playlist"

    local -a replay_args=()
    $REPLAY_SERIAL  && replay_args+=(--serial)
    $REPLAY_VERBOSE && replay_args+=(--verbose)
    $REPLAY_DRY_RUN && replay_args+=(--dry-run)
    [ -n "$REPLAY_MAX_TASKS" ] && replay_args+=(--max-tasks "$REPLAY_MAX_TASKS")

    # Stop at the first failure. A build is a dependency chain: letting later
    # steps run against a half-built tree only buries the real error.
    replay_args+=(--stop-on-error)

    if $REPLAY_CACHE; then
        replay_args+=(--cache --cache-dir "$cache_dir")
        $REPLAY_CACHE_REFRESH && replay_args+=(--cache-refresh)
    fi

    echo
    echo "==== Executing playlist ===="
    echo "  $replay_bin ${replay_args[*]} $playlist"
    echo

    "$replay_bin" ${replay_args[@]+"${replay_args[@]}"} "$playlist"
    local status=$?

    if [ $status -ne 0 ]; then
        echo
        echo "  ${RED}Playlist execution failed (exit $status)${RESET}"
        exit $status
    fi

    if $REPLAY_DRY_RUN; then
        echo
        echo "  Dry run only - nothing was built."
        echo
    fi

    return 0
}

main() {
    prepare
    download_python
    download_openssl
    build_openssl
    download_xz
    build_xz
    download_zstd
    build_zstd
    plat_build_extra_dependencies
    setup_lzma_module
    configure_python
    build_and_install
    fix_pkgconfig
    make_relocatable
    copy_and_relocate_openssl_dylibs
    relocate_ssl_extensions
    strip_build_rpaths
    verify_lzma_static
    install_additional_modules
    fix_helper_shebangs
    strip_debug_symbols
    deployment_cleanup
    scrub_build_paths
    finalize
    rename_build_artifacts
    # The same checks as replay's verify step, which also sets the required modules
    task_verify
}

if [ -n "$TASK" ]; then
    run_task
elif $USE_REPLAY; then
    build_with_replay
else
    main
fi
