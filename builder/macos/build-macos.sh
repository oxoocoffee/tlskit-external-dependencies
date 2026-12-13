#!/bin/bash
# Build the macOS slices of openssl and curl and add them to the existing
# openssl.xcframework and curl.xcframework (the iOS slices are reused untouched).
#
# Usage: builder/macos/build-macos.sh [-c curl_version] [-o openssl_version] [-m macos_target] [-r rootca_version]
# Run from anywhere; output replaces ./openssl.xcframework and ./curl.xcframework in the repo root.
set -e

if [[ "$DEBUG" == "1" ]]; then
    set -x
fi

CURL_VERSION="8.24.0"
OPENSSL_VERSION="4.1.1"
MACOS_TARGET="26.0"
ROOTCA_VERSION=""
ROOTCA_BUNDLE_NAME="apple"
ARCHS="arm64 x86_64"

while getopts :c:o:m:r: OPTION; do
    case $OPTION in
        c) CURL_VERSION=$OPTARG;;
        o) OPENSSL_VERSION=$OPTARG;;
        m) MACOS_TARGET=$OPTARG;;
        r) ROOTCA_VERSION=$OPTARG;;
        ?) echo "Error: Invalid option was specified -$OPTARG"; exit 1;;
    esac
done

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT_PATH=$(cd "${SCRIPT_DIR}/../.." && pwd)
BUILD_PATH="${ROOT_PATH}/builder/macos/build"
USERAGENT="github.com/tls-inspector/tlskit-external-dependencies"
SDKDIR=$(xcrun --sdk macosx --show-sdk-path)
JOBS=$(sysctl -n hw.logicalcpu_max)

# Same configure options as build.sh (the iOS build)
OPENSSL_ARGS="-no-apps -no-argon2 -no-blake2 -no-camellia -no-deprecated -no-md4 -no-hw -no-engine"
OPENSSL_FIXED_ARGS="-no-shared -no-ui-console -no-tests -no-legacy -no-ssl2 -no-ssl3 -no-asm -no-weak-ssl-ciphers"
CURL_ARGS="--disable-docs --disable-ntlm --disable-unixsockets --disable-dict --disable-file --disable-ftp --disable-ftps --disable-gopher --disable-gophers --disable-imap --disable-imaps --disable-ipfs --disable-ipns --disable-mqtt --disable-pop3 --disable-pop3s --disable-rtsp --disable-smb --disable-smbs --disable-smtp --disable-smtps --disable-telnet --disable-tftp --disable-ws --disable-wss"

# Use Apple's ar/ranlib/libtool: GNU binutils (e.g. from Homebrew) produces archives Apple's linker rejects
export PATH="$(dirname "$(xcrun -find ar)"):${PATH}"

for TOOL in jq autoconf automake pkg-config xcodebuild lipo libtool plutil; do
    command -v "$TOOL" >/dev/null || { echo "Missing required tool: $TOOL"; exit 1; }
done

mkdir -p "${BUILD_PATH}"
cd "${BUILD_PATH}"

#############
# DOWNLOADS #
#############

OPENSSL_ARCHIVE="openssl-${OPENSSL_VERSION}.tar.gz"
if [ ! -f "${OPENSSL_ARCHIVE}" ]; then
    echo "Downloading openssl ${OPENSSL_VERSION}..."
    curl -fsSL -A "${USERAGENT}" "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/${OPENSSL_ARCHIVE}" -o "${OPENSSL_ARCHIVE}"
fi

CURL_ARCHIVE="curl-${CURL_VERSION}.tar.gz"
if [ ! -f "${CURL_ARCHIVE}" ]; then
    echo "Downloading curl ${CURL_VERSION}..."
    curl -fsSL -A "${USERAGENT}" "https://curl.se/download/${CURL_ARCHIVE}" -o "${CURL_ARCHIVE}"
fi

if [ -z "${ROOTCA_VERSION}" ]; then
    ROOTCA_VERSION=$(curl -fsSL -A "${USERAGENT}" https://api.github.com/repos/tls-inspector/rootca/releases/latest | jq -r .tag_name)
fi
ROOTCA_FILE="rootca-${ROOTCA_BUNDLE_NAME}-${ROOTCA_VERSION}.pem"
if [ ! -f "${ROOTCA_FILE}" ]; then
    echo "Downloading root CA bundle ${ROOTCA_VERSION}..."
    curl -fsSL -A "${USERAGENT}" "https://github.com/tls-inspector/rootca/releases/download/${ROOTCA_VERSION}/${ROOTCA_BUNDLE_NAME}_ca_bundle.pem" -o "${ROOTCA_FILE}"
fi
echo "Using openssl ${OPENSSL_VERSION}, curl ${CURL_VERSION}, root CAs ${ROOTCA_VERSION}, macOS ${MACOS_TARGET}"
echo "NOTE: archive signatures are not verified by this script."

###########
# COMPILE #
###########

function arch_target() {
    case $1 in
        arm64) echo "darwin64-arm64-cc";;
        x86_64) echo "darwin64-x86_64-cc";;
    esac
}

function arch_host() {
    case $1 in
        arm64) echo "aarch64-apple-darwin";;
        x86_64) echo "x86_64-apple-darwin";;
    esac
}

function build_openssl() {
    ARCH=$1
    WORKDIR="${BUILD_PATH}/openssl_${ARCH}"
    LOG="${BUILD_PATH}/openssl_${ARCH}.log"
    echo "Building openssl for ${ARCH}-macosx..."
    rm -rf "${WORKDIR}" "${LOG}"
    mkdir "${WORKDIR}"
    tar -xzf "${BUILD_PATH}/${OPENSSL_ARCHIVE}" -C "${WORKDIR}" --strip-components 1
    cd "${WORKDIR}"
    for FILE in $(find "${ROOT_PATH}/builder/openssl-ios/patches" -name '*.patch' 2>/dev/null); do
        patch --no-backup-if-mismatch -p1 < "${FILE}"
    done

    export CC=$(xcrun -find -sdk macosx clang)
    export CFLAGS="-arch ${ARCH} -pipe -Os -gdwarf-2 -isysroot ${SDKDIR} -mmacosx-version-min=${MACOS_TARGET}"
    export LDFLAGS="-arch ${ARCH} -isysroot ${SDKDIR} -mmacosx-version-min=${MACOS_TARGET}"

    ./configure $(arch_target ${ARCH}) ${OPENSSL_ARGS} ${OPENSSL_FIXED_ARGS} \
        --prefix="${WORKDIR}/artifacts" >> "${LOG}" 2>&1
    make -j "${JOBS}" >> "${LOG}" 2>&1
    make install_sw >> "${LOG}" 2>&1
    unset CC CFLAGS LDFLAGS
    cd "${BUILD_PATH}"
}

function build_curl() {
    ARCH=$1
    WORKDIR="${BUILD_PATH}/curl_${ARCH}"
    LOG="${BUILD_PATH}/curl_${ARCH}.log"
    OPENSSL_ARTIFACTS="${BUILD_PATH}/openssl_${ARCH}/artifacts"
    echo "Building curl for ${ARCH}-macosx..."
    rm -rf "${WORKDIR}" "${LOG}"
    mkdir "${WORKDIR}"
    tar -xzf "${BUILD_PATH}/${CURL_ARCHIVE}" -C "${WORKDIR}" --strip-components 1
    cd "${WORKDIR}"

    export CC=$(xcrun -find -sdk macosx clang)
    export CFLAGS="-arch ${ARCH} -pipe -Os -gdwarf-2 -isysroot ${SDKDIR} -mmacosx-version-min=${MACOS_TARGET}"
    export LDFLAGS="-arch ${ARCH} -isysroot ${SDKDIR} -mmacosx-version-min=${MACOS_TARGET}"
    # configure's preprocessor-only checks need the sysroot too
    export CPPFLAGS="-arch ${ARCH} -isysroot ${SDKDIR} -mmacosx-version-min=${MACOS_TARGET}"
    # Keep Homebrew libraries (zlib, nghttp2, idn2, ...) out of the build: only look at our openssl
    export PKG_CONFIG_PATH=""
    export PKG_CONFIG_LIBDIR="${OPENSSL_ARTIFACTS}/lib/pkgconfig"

    ./configure \
        --host="$(arch_host ${ARCH})" \
        ${CURL_ARGS} \
        --disable-ldap --disable-ldaps --disable-shared --enable-static --without-libpsl \
        --with-ca-embed="${BUILD_PATH}/${ROOTCA_FILE}" \
        --with-openssl="${OPENSSL_ARTIFACTS}" \
        --prefix="${WORKDIR}/artifacts" >> "${LOG}" 2>&1
    make -j "${JOBS}" >> "${LOG}" 2>&1
    make install >> "${LOG}" 2>&1
    unset CC CFLAGS LDFLAGS CPPFLAGS PKG_CONFIG_PATH PKG_CONFIG_LIBDIR
    cd "${BUILD_PATH}"
}

for ARCH in ${ARCHS}; do
    build_openssl "${ARCH}"
    build_curl "${ARCH}"
done

###########
# PACKAGE #
###########

# Create a versioned macOS static framework
# $1 name  $2 binary (static lib)  $3 headers dir  $4 module name  $5 shim.h  $6 template Info.plist  $7 version
function make_framework() {
    NAME=$1; BIN=$2; HEADERS=$3; MODULE=$4; SHIM=$5; PLIST=$6; VERSION=$7
    FW="${BUILD_PATH}/macos/${NAME}.framework"
    rm -rf "${FW}"
    mkdir -p "${FW}/Versions/A/Headers" "${FW}/Versions/A/Modules" "${FW}/Versions/A/Resources"
    cp "${BIN}" "${FW}/Versions/A/${NAME}"
    cp "${HEADERS}"/*.h "${FW}/Versions/A/Headers/"
    cp "${SHIM}" "${FW}/Versions/A/Headers/shim.h"
    {
        echo "framework module ${MODULE} {"
        echo "    header \"shim.h\""
        for H in $(ls "${FW}/Versions/A/Headers" | grep -v '^shim.h$'); do
            echo "    header \"${H}\""
        done
        echo "    export *"
        echo "}"
    } > "${FW}/Versions/A/Modules/module.modulemap"
    cp "${PLIST}" "${FW}/Versions/A/Resources/Info.plist"
    plutil -replace CFBundleVersion -string "${VERSION}" "${FW}/Versions/A/Resources/Info.plist"
    plutil -insert LSMinimumSystemVersion -string "${MACOS_TARGET}" "${FW}/Versions/A/Resources/Info.plist"
    ln -s A "${FW}/Versions/Current"
    ln -s "Versions/Current/${NAME}" "${FW}/${NAME}"
    ln -s Versions/Current/Headers "${FW}/Headers"
    ln -s Versions/Current/Modules "${FW}/Modules"
    ln -s Versions/Current/Resources "${FW}/Resources"
}

# Merge the per-arch static libraries
rm -rf "${BUILD_PATH}/universal" && mkdir "${BUILD_PATH}/universal"
LIBSSL_ARGS=(); LIBCRYPTO_ARGS=(); LIBCURL_ARGS=()
for ARCH in ${ARCHS}; do
    LIBSSL_ARGS+=(-arch "${ARCH}" "${BUILD_PATH}/openssl_${ARCH}/artifacts/lib/libssl.a")
    LIBCRYPTO_ARGS+=(-arch "${ARCH}" "${BUILD_PATH}/openssl_${ARCH}/artifacts/lib/libcrypto.a")
    LIBCURL_ARGS+=(-arch "${ARCH}" "${BUILD_PATH}/curl_${ARCH}/artifacts/lib/libcurl.a")
done
lipo "${LIBSSL_ARGS[@]}" -create -output "${BUILD_PATH}/universal/libssl.a"
lipo "${LIBCRYPTO_ARGS[@]}" -create -output "${BUILD_PATH}/universal/libcrypto.a"
lipo "${LIBCURL_ARGS[@]}" -create -output "${BUILD_PATH}/universal/libcurl.a"
libtool -no_warning_for_no_symbols -static -o "${BUILD_PATH}/universal/openssl" \
    "${BUILD_PATH}/universal/libssl.a" "${BUILD_PATH}/universal/libcrypto.a"
libtool -no_warning_for_no_symbols -static -o "${BUILD_PATH}/universal/curl" "${BUILD_PATH}/universal/libcurl.a"

FIRST_ARCH=$(echo ${ARCHS} | awk '{print $1}')
make_framework openssl "${BUILD_PATH}/universal/openssl" "${BUILD_PATH}/openssl_${FIRST_ARCH}/artifacts/include/openssl" \
    OpenSSL "${ROOT_PATH}/builder/openssl-ios/shim.h" "${ROOT_PATH}/builder/openssl-ios/Info.plist" "${OPENSSL_VERSION}"
make_framework curl "${BUILD_PATH}/universal/curl" "${BUILD_PATH}/curl_${FIRST_ARCH}/artifacts/include/curl" \
    Curl "${ROOT_PATH}/builder/curl-ios/shim.h" "${ROOT_PATH}/builder/curl-ios/Info.plist" "${CURL_VERSION}"

# Rebuild each xcframework: existing non-macOS slices (reused as-is) + the new macOS slice
function add_macos_slice() {
    NAME=$1; VERSION=$2
    OLD="${ROOT_PATH}/${NAME}.xcframework"
    NEW="${BUILD_PATH}/${NAME}.xcframework"
    FW_ARGS=()
    for SLICE in "${OLD}"/*/"${NAME}.framework"; do
        case "${SLICE}" in
            */macos-*) ;;
            *) FW_ARGS+=(-framework "${SLICE}");;
        esac
    done
    FW_ARGS+=(-framework "${BUILD_PATH}/macos/${NAME}.framework")
    MINOS=$(plutil -extract MinimumOSVersion raw -o - "${OLD}/Info.plist" 2>/dev/null || true)
    rm -rf "${NEW}"
    xcodebuild -create-xcframework "${FW_ARGS[@]}" -output "${NEW}"
    plutil -replace CFBundleVersion -string "${VERSION}" "${NEW}/Info.plist" 2>/dev/null || \
        plutil -insert CFBundleVersion -string "${VERSION}" "${NEW}/Info.plist"
    if [ -n "${MINOS}" ]; then
        plutil -replace MinimumOSVersion -string "${MINOS}" "${NEW}/Info.plist" 2>/dev/null || \
            plutil -insert MinimumOSVersion -string "${MINOS}" "${NEW}/Info.plist"
    fi
    rm -rf "${OLD}"
    mv "${NEW}" "${OLD}"
}

add_macos_slice openssl "${OPENSSL_VERSION}"
add_macos_slice curl "${CURL_VERSION}"

echo "Done. Updated ${ROOT_PATH}/openssl.xcframework and ${ROOT_PATH}/curl.xcframework"
