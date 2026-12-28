#!/bin/bash

# Copyright (c) 2026 Alex313031

# Build go-legacy on Linux, for Linux or Windows, and package the result.
# This drives src/make.bash once per target and then strips and archives the
# tree the same way .github/workflows/go-build.yml does.

# Abort on errors, unset variables, and failed pipes so a broken build can
# never silently fall through to packaging and exit 0.
set -euo pipefail

YEL='\033[1;33m' # Yellow
CYA='\033[1;96m' # Cyan
RED='\033[1;31m' # Red
GRE='\033[1;32m' # Green
c0='\033[0;00m'  # Reset Text
bold='\033[1;37m' # Bold Text
underline='\033[4m' # Underline Text

# Error handling
yell() { echo -e "$0: $*" >&2; }
die()  { yell "${RED}$* ${c0}"; exit 1; }
try() { "$@" || die "${RED}Failed $*"; }

SCRIPTNAME=$(basename "$0")
SCRIPTVER="1.0.0"

export HERE=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

# Run from the repo root regardless of where the script was invoked from.
cd "$HERE" || die "Failed to cd into $HERE"

# Name of the top-level folder inside each archive, and the archive prefix.
DISTNAME="go-legacy"
# Where finished archives land.
OUT_DIR="${HERE}/out"
# Scratch dir the release tree is assembled in before archiving.
STAGE_DIR="${OUT_DIR}/.stage"

WANT_DEBUG=0
WANT_ARCH=""
WANT_ALL=0
WANT_TESTS=0
WANT_NOPACK=0
WANT_TARGET=""
VFLAG=""

show_help() {
  cat <<EOF
Usage:
  $SCRIPTNAME [options]

A script to build the go-legacy toolchain on Linux for Linux or Windows.

Options:
  -h, --help     Show this help
  --version      Show script version
  -c, --clean    Remove build artifacts (bin/, pkg/, out/)
  -l, --linux    Build Go for Linux
  -w, --win      Build Go for Windows
  --x64          Make a 64 bit x86 build (amd64). This is the default
  --x86, --i386  Make a 32 bit x86 build (386)
  --arm64, --arm Make a 64 bit ARM build (arm64)
  --all          Build all 6 combos: Linux x64/x86/arm64 and Windows
                 x64/x86/arm64
  -d, --debug    Make a debug build: the toolchain binaries (go, compile,
                 link, ...) are built without optimizations or inlining
                 (-N -l) so they can be stepped through in a debugger
  --keep-tests   Keep the tests, test/ and the src/*.bat and *.bash scripts
                 in the archive, so 'run.bat --no-rebuild' can be run on the
                 target machine. Default is to strip them like the upstream
                 release workflow does
  --no-package   Build only; leave the result in bin/ and pkg/ and make no
                 archive
  -v, --verbose  Verbose build output

Environment:
  GOROOT_BOOTSTRAP  Go tree used to bootstrap. Defaults to whatever the 'go'
                    on PATH selects for src/go.mod, which may be a newer
                    toolchain it downloads
  GO386, GOAMD64, GOARM64, GOEXPERIMENT
                    Passed through to make.bash and baked into the build

Archives are written to out/ as
  ${DISTNAME}-<version>.<os>_<arch>[_debug][_tests].zip     (Windows)
  ${DISTNAME}-<version>.<os>_<arch>[_debug][_tests].tar.gz  (Linux)

EOF

  exit 0
}

show_version() {
  printf "\n ${bold} %s Version %s \n\n" "$SCRIPTNAME" "$SCRIPTVER"
  exit 0
}

# The Go version being built, e.g. 1.27.5 (first line of VERSION, minus "go").
go_version() {
  local v
  v=$(head -n1 "${HERE}/VERSION")
  echo "${v#go}"
}

# make.bash needs an existing Go to bootstrap from. Left alone it takes the
# 'go' on PATH as-is, which may be too old to compile this tree. Ask that
# 'go' from inside src/ instead: there it honours the go line in src/go.mod
# and reports (downloading it if GOTOOLCHAIN allows) a toolchain new enough.
check_bootstrap() {
  if [ -z "${GOROOT_BOOTSTRAP:-}" ]; then
    command -v go >/dev/null || \
      die "No bootstrap Go found. Put a 'go' on PATH or set GOROOT_BOOTSTRAP"
    GOROOT_BOOTSTRAP=$(cd "${HERE}/src" && env -u GOROOT go env GOROOT) || \
      die "Could not get a bootstrap GOROOT from the 'go' on PATH; set GOROOT_BOOTSTRAP"
  fi
  [ -x "${GOROOT_BOOTSTRAP}/bin/go" ] || \
    die "No bin/go in GOROOT_BOOTSTRAP (${GOROOT_BOOTSTRAP})"
  export GOROOT_BOOTSTRAP
}

clean_out() {
  printf "${YEL}Cleaning build artifacts...${c0}\n"
  rm -rf "${HERE}/bin" "${HERE}/pkg" "${OUT_DIR}"
  rm -fv "${HERE}/src/cmd/dist/dist" "${HERE}/VERSION.cache"
}

# Run make.bash for one target.
#   $1 = GOOS, $2 = GOARCH
build_go() {
  local goos="$1" goarch="$2"

  # Each make.bash run rebuilds everything anyway; starting from empty bin/
  # and pkg/ keeps a previous target's binaries out of this target's archive.
  rm -rf "${HERE}/bin" "${HERE}/pkg"

  # A GOROOT inherited from the shell points at some other Go install;
  # make.bash sets its own, but nothing else we run should see the stale one.
  unset GOROOT GOBIN GOFLAGS

  local -a env=(GOOS="$goos" GOARCH="$goarch")
  # A native Linux build would otherwise link go and gofmt against the build
  # host's glibc. The release workflow turns cgo off for linux_amd64 for the
  # same reason; cross builds already get this automatically.
  if [ "$goos" == "linux" ]; then
    env+=(CGO_ENABLED=0)
  fi
  if [ "$WANT_DEBUG" == "1" ]; then
    env+=(GO_GCFLAGS="-N -l")
  fi

  ( cd "${HERE}/src" && env "${env[@]}" ./make.bash --no-banner $VFLAG ) \
    || die "make.bash failed for ${goos}/${goarch}"
}

# Assemble the release tree for one target and archive it into out/.
#   $1 = GOOS, $2 = GOARCH
package_go() {
  local goos="$1" goarch="$2"
  local target="${goos}_${goarch}"
  local exe=""
  if [ "$goos" == "windows" ]; then exe=".exe"; fi

  local name="${DISTNAME}-$(go_version).${target}"
  if [ "$WANT_DEBUG" == "1" ]; then name+="_debug"; fi
  if [ "$WANT_TESTS" == "1" ]; then name+="_tests"; fi

  local stage="${STAGE_DIR}/${DISTNAME}"
  rm -rf "${STAGE_DIR}"
  mkdir -p "${stage}/bin" "${stage}/pkg/tool"

  printf "${CYA}Assembling release tree...${c0}\n"
  # Only what a Go install needs; .git, patches/, doc/, misc/ and the *.md
  # files stay behind.
  try cp -a "${HERE}/api" "${HERE}/lib" "${HERE}/src" \
            "${HERE}/go.env" "${HERE}/LICENSE" "${HERE}/PATENTS" "${HERE}/VERSION" \
            "${stage}/"

  # A cross build puts the target's go and gofmt in bin/<os>_<arch>/ and
  # leaves the build host's own in bin/; a native build has only bin/.
  if [ -d "${HERE}/bin/${target}" ]; then
    try cp -a "${HERE}/bin/${target}/." "${stage}/bin/"
  else
    try cp -a "${HERE}/bin/go" "${HERE}/bin/gofmt" "${stage}/bin/"
  fi
  [ -f "${stage}/bin/go${exe}" ] || die "bin/go${exe} for ${target} was not built"

  # pkg/ also holds the build host's tools on a cross build; ship only the
  # target's, plus the assembly headers.
  try cp -a "${HERE}/pkg/include" "${stage}/pkg/"
  try cp -a "${HERE}/pkg/tool/${target}" "${stage}/pkg/tool/"

  rm -f "${stage}/src/cmd/dist/dist"
  if [ "$WANT_TESTS" == "1" ]; then
    # run.bat/run.bash need the regression tests in test/ as well.
    try cp -a "${HERE}/test" "${stage}/"
  else
    find "${stage}/src" -type f -name '*_test.go' -delete
    find "${stage}/src" -depth -type d -name testdata -exec rm -rf {} +
    rm -f "${stage}"/src/*.bash "${stage}"/src/*.bat "${stage}"/src/*.rc
  fi

  mkdir -p "${OUT_DIR}"
  local archive
  if [ "$goos" == "windows" ]; then
    archive="${name}.zip"
    printf "${GRE}Zipping up ${archive}...${c0}\n"
    rm -f "${OUT_DIR}/${archive}"
    ( cd "${STAGE_DIR}" && zip -r -q "${OUT_DIR}/${archive}" "${DISTNAME}" ) \
      || die "Failed to create ${archive}"
  else
    archive="${name}.tar.gz"
    printf "${GRE}Tarring up ${archive}...${c0}\n"
    try tar -czf "${OUT_DIR}/${archive}" -C "${STAGE_DIR}" "${DISTNAME}"
  fi
  rm -rf "${STAGE_DIR}"
  printf "${GRE}Done! Archive at ${CYA}out/${archive} ${c0}\n"
}

# Build (and package) one OS/arch combo.
#   $1 = linux | windows, $2 = x64 | x86 | arm64
build_target() {
  local goos="$1" arch_label="$2" goarch="" os_label="Linux" mode=""
  case "$arch_label" in
    x64)   goarch="amd64" ;;
    x86)   goarch="386" ;;
    arm64) goarch="arm64" ;;
    *)     die "Unknown arch '$arch_label'" ;;
  esac
  if [ "$goos" == "windows" ]; then os_label="Windows"; fi
  if [ "$WANT_DEBUG" == "1" ]; then mode=" (Debug)"; fi

  printf "${GRE}Building Go $(go_version) for ${os_label} ${arch_label}${mode}...${c0}\n"
  build_go "$goos" "$goarch"
  if [ "$WANT_NOPACK" == "1" ]; then
    printf "${GRE}Done! Toolchain left in ${CYA}bin/${GRE} and ${CYA}pkg/ ${c0}\n"
  else
    package_go "$goos" "$goarch"
  fi
}

# Build every OS/arch combo in one shot. Each build runs in a subshell so
# nothing it exports or unsets can leak into the next one. WANT_DEBUG,
# WANT_TESTS and VFLAG are inherited, so --all --debug makes 6 debug archives.
build_all() {
  ( build_target linux x64 )     || die "Linux x64 build failed"
  ( build_target linux x86 )     || die "Linux x86 build failed"
  ( build_target linux arm64 )   || die "Linux arm64 build failed"
  ( build_target windows x64 )   || die "Windows x64 build failed"
  ( build_target windows x86 )   || die "Windows x86 build failed"
  ( build_target windows arm64 ) || die "Windows arm64 build failed"
  printf "${GRE}All 6 builds complete!${c0}\n"
}

set_arch() {
  [ -n "$WANT_ARCH" ] && [ "$WANT_ARCH" != "$1" ] && die "Cannot specify more than one arch"
  WANT_ARCH="$1"
}

while :; do
  case ${1:-} in
    -h|--help)
        show_help
        ;;
    --version)
        show_version
        ;;
    -v|--verbose)
        VFLAG="-v"
        ;;
    -c|--clean)
        clean_out
        exit 0
        ;;
    --x64|--amd64)
        set_arch x64
        ;;
    --x86|--i386)
        set_arch x86
        ;;
    --arm64|--arm)
        set_arch arm64
        ;;
    --all)
        WANT_ALL=1
        ;;
    -d|--debug)
        WANT_DEBUG=1
        ;;
    --keep-tests)
        WANT_TESTS=1
        ;;
    --no-package)
        WANT_NOPACK=1
        ;;
    -l|--linux)
        [ -n "$WANT_TARGET" ] && [ "$WANT_TARGET" != "linux" ] && die "Cannot specify both linux and win"
        WANT_TARGET="linux"
        ;;
    -w|--win)
        [ -n "$WANT_TARGET" ] && [ "$WANT_TARGET" != "windows" ] && die "Cannot specify both linux and win"
        WANT_TARGET="windows"
        ;;
    --)
        shift
        break
        ;;
    -?*)
        die "Unknown option '$1'"
        ;;
    *)
        break
  esac
  shift
done

# Validate combos after parsing so flag order doesn't matter.
if [ "$WANT_ALL" == "1" ]; then
  [ -n "$WANT_ARCH" ] && die "--all already builds every arch; drop the arch flag"
  [ -n "$WANT_TARGET" ] && die "--all already builds both targets; drop -l/-w"
  # Every build starts by emptying bin/ and pkg/, so only the last of the
  # six would be left behind.
  [ "$WANT_NOPACK" == "1" ] && die "--all with --no-package would keep only the last build"
fi
if [ "$WANT_NOPACK" == "1" ] && [ "$WANT_TESTS" == "1" ]; then
  die "--keep-tests only affects the archive; drop it or --no-package"
fi

if [ "$WANT_ALL" == "0" ] && [ -z "$WANT_TARGET" ]; then
  yell "${YEL}No build target specified (use -l/--linux or -w/--win).${c0}\n"
  show_help
fi

check_bootstrap
if [ "$WANT_NOPACK" == "0" ]; then
  command -v zip >/dev/null || die "zip not found; install it or use --no-package"
fi

if [ "$WANT_ALL" == "1" ]; then
  build_all
else
  build_target "$WANT_TARGET" "${WANT_ARCH:-x64}"
fi

exit 0
