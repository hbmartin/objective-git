#!/bin/bash

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
source "${SCRIPT_DIR}/xcode_functions.sh"
source "${SCRIPT_DIR}/submodule_key.sh"

function setup_build_environment ()
{
    # Look in Homebrew's folders first: /opt/homebrew on Apple Silicon,
    # /usr/local on Intel. Xcode started from the Dock has neither on its
    # PATH, so it wouldn't find cmake or pkg-config. Setting the order here
    # also means Terminal and Xcode find the same cmake and pkg-config,
    # whose versions the build keys record, so a build prepared in Terminal
    # is still current when Xcode checks it.
    PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

    pushd "$SCRIPT_DIR/.." > /dev/null
    ROOT_PATH="$PWD"
    popd > /dev/null

    CLANG="/usr/bin/xcrun clang"
    CC="${CLANG}"
    CPP="${CLANG} -E"

    # We need to clear this so that cmake doesn't have a conniption
    MACOSX_DEPLOYMENT_TARGET=""

    # If IPHONEOS_DEPLOYMENT_TARGET has not been specified
    # setup reasonable defaults to allow running of a build script
    # directly (ie not from an Xcode proj)
    if [ -z "${IPHONEOS_DEPLOYMENT_TARGET}" ]
    then
        IPHONEOS_DEPLOYMENT_TARGET="15.0"
    fi

    # Each slice is a "<platform>:<arch>" pair. An XCFramework can carry a
    # device arm64 slice and a simulator arm64 slice side by side (a lipo'd
    # fat archive could not hold two slices of the same architecture).
    if [ -n "${IOS_ARCHS:-}" ]
    then
        echo "warning: IOS_ARCHS is no longer used; set IOS_SLICES instead (e.g. \"iphoneos:arm64 iphonesimulator:arm64\")." >&2
    fi
    IOS_SLICES="${IOS_SLICES:-iphoneos:arm64 iphonesimulator:arm64}"

    # Setup a shared area for our build artifacts
    INSTALL_PATH="${ROOT_PATH}/External/build"
    mkdir -p "${INSTALL_PATH}"
    mkdir -p "${INSTALL_PATH}/log"
    mkdir -p "${INSTALL_PATH}/include"
}

function build_all_slices ()
{
    setup_build_environment

    local setup=$1
    local build_slice=$2
    local finish_build=$3

    # run the prepare function
    eval $setup

    echo "Building slices: ${IOS_SLICES}"

    for SLICE in ${IOS_SLICES}
    do
        PLATFORM="${SLICE%%:*}"
        ARCH="${SLICE#*:}"

        case "${PLATFORM}" in
            iphoneos)
                CLANG_TARGET="${ARCH}-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}"
                ;;
            iphonesimulator)
                CLANG_TARGET="${ARCH}-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}-simulator"
                ;;
            *)
                echo "error: unknown platform '${PLATFORM}' in slice '${SLICE}'" >&2
                exit 1
                ;;
        esac

        SDKVERSION=$(ios_sdk_version)

        SDKNAME="${PLATFORM}${SDKVERSION}"
        SDKROOT="$(ios_sdk_path ${SDKNAME})"

        LOG="${INSTALL_PATH}/log/${LIBRARY_NAME}-${PLATFORM}-${ARCH}.log"
        [ -f "${LOG}" ] && rm "${LOG}"

        echo "Building ${LIBRARY_NAME} for ${SDKNAME} ${ARCH}"
        echo "Build log can be found in ${LOG}"
        echo "Please stand by..."

        ARCH_INSTALL_PATH="${INSTALL_PATH}/${SDKNAME}-${ARCH}.sdk"
        mkdir -p "${ARCH_INSTALL_PATH}"

        # run the per slice build command
        eval $build_slice
    done

    # finish the build (create the xcframework)
    eval $finish_build
}

# slice_libraries_exist <library> [<library> ...]
# Succeeds when every named static library exists in every slice's install
# prefix. Later build scripts link against these per-slice libraries (libgit2
# links libssh2, which links OpenSSL), so an existing xcframework alone is not
# proof that a rebuild can be skipped.
function slice_libraries_exist ()
{
    local sdkversion slice platform arch library
    local found_slice=0
    sdkversion=$(ios_sdk_version)

    for slice in ${IOS_SLICES}
    do
        found_slice=1
        platform="${slice%%:*}"
        arch="${slice#*:}"

        case "${platform}" in
            iphoneos|iphonesimulator)
                ;;
            *)
                return 1
                ;;
        esac

        # Require exactly one colon and a non-empty architecture.
        if [ "${slice}" = "${slice#*:}" ] || \
           [ -z "${arch}" ] || \
           [ "${arch}" != "${arch%%:*}" ]
        then
            return 1
        fi

        for library in "$@"
        do
            if [ ! -f "${INSTALL_PATH}/${platform}${sdkversion}-${arch}.sdk/lib/${library}" ]
            then
                return 1
            fi
        done
    done

    [ "${found_slice}" -eq 1 ]
}

# create_xcframework <name> <library> [<library> ...]
# Combines one static library per slice into External/build/<name>.xcframework.
function create_xcframework ()
{
    local name=$1
    shift

    local output="${INSTALL_PATH}/${name}.xcframework"
    local args=()
    local library

    for library in "$@"
    do
        args+=(-library "${library}")
    done

    # xcodebuild refuses to overwrite an existing bundle
    rm -rf "${output}"

    /usr/bin/xcrun xcodebuild -create-xcframework "${args[@]}" -output "${output}"
}

# ios_build_key <submodule> [<dependency> ...]
# Prints the inputs one library build depends on, mirroring build_key in
# script/update_libgit2. The library is rebuilt whenever any of them change:
# - the submodule's revision and the content of every local change in it
#   (submodule_state_key in submodule_key.sh),
# - the calling script and the shared build helpers,
# - the slices, deployment target, iOS SDK version, Xcode build and cmake,
# - the recorded build of each dependency (External/build/<dependency>.stamp),
#   so rebuilding OpenSSL forces libssh2 to rebuild, and libssh2 libgit2.
# Fails (so callers rebuild) if any input cannot be read.
function ios_build_key ()
{
    local submodule="${ROOT_PATH}/$1"
    shift
    local sdk_version dependency stamp stamp_hash

    submodule_state_key "${submodule}" || return 1
    git hash-object \
        "${SCRIPT_DIR}/$(basename "$0")" \
        "${SCRIPT_DIR}/ios_build_functions.sh" \
        "${SCRIPT_DIR}/xcode_functions.sh" \
        "${SCRIPT_DIR}/submodule_key.sh" || return 1

    sdk_version=$(ios_sdk_version)
    [ -n "${sdk_version}" ] || return 1
    echo "slices=${IOS_SLICES}"
    echo "deployment-target=${IPHONEOS_DEPLOYMENT_TARGET}"
    echo "sdk=${sdk_version}"
    /usr/bin/xcodebuild -version || return 1
    # libssh2 and libgit2 build with cmake; OpenSSL doesn't need it, so a
    # missing cmake is recorded as empty rather than failing the key.
    echo "cmake=$(cmake --version 2>/dev/null | head -n 1)"

    for dependency in "$@"
    do
        stamp="${INSTALL_PATH}/${dependency}.stamp"
        [ -f "${stamp}" ] || return 1
        stamp_hash=$(git hash-object "${stamp}") || return 1
        echo "${dependency}=${stamp_hash}"
    done
}

# ios_build_is_current <name> <key> <library> [<library> ...]
# Succeeds when <name>'s recorded build stamp matches <key> and every slice
# still has the named static libraries. Callers check their own xcframeworks.
function ios_build_is_current ()
{
    local name=$1
    local key=$2
    shift 2
    local stamp="${INSTALL_PATH}/${name}.stamp"

    [ -n "${key}" ] && [ -f "${stamp}" ] && \
        [ "${key}" = "$(cat "${stamp}")" ] && \
        slice_libraries_exist "$@"
}

# ios_build_record <name> <key>
# Records a finished build of <name>. Callers delete the stamp before
# building, so an interrupted or failed build is never mistaken for current.
function ios_build_record ()
{
    local name=$1
    local key=$2

    if [ -z "${key}" ] || ! printf '%s\n' "${key}" > "${INSTALL_PATH}/${name}.stamp"
    then
        echo "warning: could not record a ${name} build stamp; ${name} will be rebuilt next time." >&2
    fi
}
