#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SRC_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

BUILD_DIR="${BUILD_DIR:-${SRC_ROOT}/build/Desktop_Qt_6_12_1_Debug}"
BUILD_TYPE="${BUILD_TYPE:-Debug}"
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '2')}"
QT_PREFIX="${QT_PREFIX:-}"
Qt6_DIR="${Qt6_DIR:-}"
OUTPUT_DIR="${OUTPUT_DIR:-${SRC_ROOT}/deployment}"
SKIP_XRAY="${SKIP_XRAY:-0}"

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

need_command() {
    command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

cache_value() {
    local key="$1"
    sed -n "s|^${key}:[^=]*=||p" "${BUILD_DIR}/CMakeCache.txt" 2>/dev/null |
        head -n 1 || true
}

find_qt_prefix() {
    if [[ -n "${Qt6_DIR}" ]]; then
        Qt6_DIR="$(cd -- "${Qt6_DIR}" 2>/dev/null && pwd -P)" ||
            fail "Qt6_DIR is not a directory: ${Qt6_DIR}"
        [[ -f "${Qt6_DIR}/Qt6Config.cmake" ]] ||
            fail "Qt6_DIR does not contain Qt6Config.cmake: ${Qt6_DIR}"
        QT_PREFIX="$(cd -- "${Qt6_DIR}/../../.." 2>/dev/null && pwd -P)" ||
            fail "cannot derive Qt prefix from Qt6_DIR: ${Qt6_DIR}"
        return
    fi

    if [[ -n "${QT_PREFIX}" ]]; then
        return
    fi

    QT_PREFIX="$(cache_value CMAKE_PREFIX_PATH || true)"
    if [[ -n "${QT_PREFIX}" && -f "${QT_PREFIX}/lib/cmake/Qt6/Qt6Config.cmake" ]]; then
        return
    fi

    local qt_qmake
    qt_qmake="$(command -v qmake6 || command -v qmake || true)"
    if [[ -n "${qt_qmake}" ]]; then
        QT_PREFIX="$("${qt_qmake}" -query QT_INSTALL_PREFIX 2>/dev/null || true)"
    fi

    if [[ -z "${QT_PREFIX}" ]]; then
        local candidate
        for candidate in "${HOME}"/Qt/6.12.1/gcc_64 "${HOME}"/Qt/6.*/gcc_64; do
            if [[ -f "${candidate}/lib/cmake/Qt6/Qt6Config.cmake" ]]; then
                QT_PREFIX="${candidate}"
                return
            fi
        done
    fi
}

find_compiler() {
    if [[ -n "${CC:-}" && -n "${CXX:-}" ]]; then
        return
    fi

    local version candidate
    for version in 18 17 16 15 14 13 12; do
        candidate="$(command -v "gcc-${version}" || true)"
        if [[ -x "${candidate}" ]] && command -v "g++-${version}" >/dev/null 2>&1; then
            CC="${candidate}"
            CXX="$(command -v "g++-${version}")"
            return
        fi
    done

    CC="$(command -v gcc || true)"
    CXX="$(command -v g++ || true)"
}

copy_file() {
    cp -L -- "$1" "$2"
}

copy_dependencies() {
    local queue_file="$1"
    local seen_file="$2"
    local input dependency name

    while IFS= read -r input; do
        [[ -f "${input}" ]] || continue
        LD_LIBRARY_PATH="${QT_PREFIX}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" \
            ldd "${input}" 2>/dev/null |
            awk '/=> \// { print $3 } /^\s*\/[^ ]*ld-linux/ { print $1 }' |
            while IFS= read -r dependency; do
                [[ -f "${dependency}" ]] || continue
                name="$(basename "${dependency}")"
                case "${name}" in
                    ld-linux*.so*|libc.so.*|libm.so.*|libdl.so.*|libpthread.so.*|librt.so.*|libutil.so.*|libresolv.so.*|libnsl.so.*|libanl.so.*|libGL.so.*|libGLX.so.*|libEGL.so.*|libOpenGL.so.*|libGLdispatch.so.*)
                        continue
                        ;;
                esac
                resolved_dependency="$(readlink -f "${dependency}")"
                if ! grep -Fqx "${resolved_dependency}" "${seen_file}"; then
                    printf '%s\n' "${resolved_dependency}" >> "${seen_file}"
                    if [[ ! "${dependency}" -ef "${PACKAGE_DIR}/lib/${name}" ]]; then
                        copy_file "${dependency}" "${PACKAGE_DIR}/lib/${name}"
                    fi
                    printf '%s\n' "${resolved_dependency}" >> "${queue_file}"
                fi
            done
    done < "${queue_file}"
}

cd "${SRC_ROOT}"
need_command cmake
need_command ldd
need_command patchelf
need_command tar
need_command go
need_command unzip

find_qt_prefix
[[ -f "${QT_PREFIX:-}/lib/cmake/Qt6/Qt6Config.cmake" ]] ||
    fail "Qt 6 prefix not found; set QT_PREFIX=/path/to/Qt/gcc_64"
[[ -d "${QT_PREFIX}/plugins" ]] || fail "Qt plugins directory is missing: ${QT_PREFIX}/plugins"

find_compiler
[[ -x "${CC:-}" && -x "${CXX:-}" ]] || fail "GCC 12 or newer is required"

cached_cxx="$(cache_value CMAKE_CXX_COMPILER)"
configure_args=(
    -S "${SRC_ROOT}"
    -B "${BUILD_DIR}"
    -G Ninja
    "-DCMAKE_BUILD_TYPE=${BUILD_TYPE}"
    "-DCMAKE_PREFIX_PATH=${QT_PREFIX}"
    "-DQt6_DIR=${Qt6_DIR:-${QT_PREFIX}/lib/cmake/Qt6}"
    "-DCMAKE_C_COMPILER=${CC}"
    "-DCMAKE_CXX_COMPILER=${CXX}"
    -DBUILD_GO_PARTS=ON
    -DSKIP_UPDATER=ON
    -DSKIP_GENERATE_THRIFT_GO=ON
    -DGO_MOD_TIDY=OFF
    -DGO_MOD_VENDOR=OFF
)
if [[ -n "${cached_cxx}" && "$(readlink -f "${cached_cxx}")" != "$(readlink -f "${CXX}")" ]]; then
    configure_args=(--fresh "${configure_args[@]}")
fi

printf 'Using Qt prefix: %s\nUsing Qt6_DIR: %s\nUsing compiler: %s\n' \
    "${QT_PREFIX}" "${Qt6_DIR:-${QT_PREFIX}/lib/cmake/Qt6}" "${CXX}"

if [[ -n "${http_proxy:-}" || -n "${HTTP_PROXY:-}" || -n "${https_proxy:-}" || -n "${HTTPS_PROXY:-}" || -n "${all_proxy:-}" || -n "${ALL_PROXY:-}" ]]; then
    if [[ "${http_proxy:-}${HTTP_PROXY:-}${https_proxy:-}${HTTPS_PROXY:-}${all_proxy:-}${ALL_PROXY:-}" == *"127.0.0.1:"* ]]; then
        unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
        export GODEBUG="${GODEBUG:+${GODEBUG},}netdns=go"
        export GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"
        printf 'Ignoring unreachable loopback HTTP proxy for dependency downloads.\n'
    fi
fi

cmake "${configure_args[@]}"
cmake --build "${BUILD_DIR}" --parallel "${JOBS}"

GUI_BINARY="${BUILD_DIR}/nekobox"
CORE_BINARY="${BUILD_DIR}/nekobox_core"
[[ -x "${GUI_BINARY}" ]] || fail "GUI build did not produce ${GUI_BINARY}"
[[ -x "${CORE_BINARY}" ]] || fail "core build did not produce ${CORE_BINARY}"

ARCH="$(uname -m)"
PACKAGE_NAME="nekobox-linux-${ARCH}-portable"
PACKAGE_DIR="${OUTPUT_DIR}/${PACKAGE_NAME}"
rm -rf -- "${PACKAGE_DIR}"
mkdir -p "${PACKAGE_DIR}"/{lib,plugins,public}

copy_file "${GUI_BINARY}" "${PACKAGE_DIR}/nekobox"
copy_file "${CORE_BINARY}" "${PACKAGE_DIR}/nekobox_core"
chmod 755 "${PACKAGE_DIR}/nekobox" "${PACKAGE_DIR}/nekobox_core"

[[ -s "${BUILD_DIR}/libcronet.so" ]] ||
    fail "build did not produce ${BUILD_DIR}/libcronet.so for naive outbound"
cronet_module_dir="$(
    cd "${SRC_ROOT}/core/server"
    go list -m -f '{{.Dir}}' "github.com/sagernet/cronet-go/lib/linux_${GOARCH:-$(go env GOARCH)}"
)"
cmp -s "${cronet_module_dir}/libcronet.so" "${BUILD_DIR}/libcronet.so" ||
    fail "Cronet library does not match the version pinned by go.mod"
copy_file "${BUILD_DIR}/libcronet.so" "${PACKAGE_DIR}/libcronet.so"
chmod 755 "${PACKAGE_DIR}/libcronet.so"

for plugin_dir in \
    platforms platformthemes platforminputcontexts imageformats iconengines tls \
    wayland-decoration-client wayland-shell-integration xcbglintegrations
do
    if [[ -d "${QT_PREFIX}/plugins/${plugin_dir}" ]]; then
        mkdir -p "${PACKAGE_DIR}/plugins/${plugin_dir}"
        cp -aL "${QT_PREFIX}/plugins/${plugin_dir}/"* "${PACKAGE_DIR}/plugins/${plugin_dir}/"
    fi
done

cp -aL "${SRC_ROOT}/res/public/." "${PACKAGE_DIR}/public/"
cp -L "${SRC_ROOT}/res/languages.txt" "${PACKAGE_DIR}/public/languages.txt"
cp -L "${SRC_ROOT}/srslist.json" "${PACKAGE_DIR}/public/srslist.json"
if compgen -G "${BUILD_DIR}/*.qm" >/dev/null; then
    cp -L "${BUILD_DIR}"/*.qm "${PACKAGE_DIR}/public/"
fi
copy_file "${SRC_ROOT}/res/nekobox.ico" "${PACKAGE_DIR}/nekobox.ico"

cat > "${PACKAGE_DIR}/qt.conf" <<'EOF'
[Paths]
Plugins = plugins
EOF

queue_file="$(mktemp)"
seen_file="$(mktemp)"
naive_check_config=""
trap 'rm -f -- "${queue_file}" "${seen_file}" "${naive_check_config}"' EXIT
printf '%s\n' "${PACKAGE_DIR}/nekobox" "${PACKAGE_DIR}/nekobox_core" > "${queue_file}"
printf '%s\n' "${PACKAGE_DIR}/libcronet.so" >> "${queue_file}"
find "${PACKAGE_DIR}/plugins" -type f -name '*.so' -print >> "${queue_file}"

copy_dependencies "${queue_file}" "${seen_file}"

patchelf --force-rpath --set-rpath '$ORIGIN/lib' "${PACKAGE_DIR}/nekobox"
patchelf --force-rpath --set-rpath '$ORIGIN/lib' "${PACKAGE_DIR}/libcronet.so"
if patchelf --print-rpath "${PACKAGE_DIR}/nekobox_core" >/dev/null 2>&1; then
    patchelf --force-rpath --set-rpath '$ORIGIN/lib' "${PACKAGE_DIR}/nekobox_core"
fi
while IFS= read -r library; do
    patchelf --force-rpath --set-rpath '$ORIGIN' "${library}"
done < <(find "${PACKAGE_DIR}/lib" -type f)

while IFS= read -r plugin; do
    patchelf --force-rpath --set-rpath '$ORIGIN/../../lib' "${plugin}"
done < <(find "${PACKAGE_DIR}/plugins" -type f -name '*.so')

if [[ "${SKIP_XRAY}" != 1 ]]; then
    source "${SRC_ROOT}/script/xray_release.sh"
    case "${ARCH}" in
        x86_64) xray_asset="Xray-linux-64.zip" ;;
        aarch64|arm64) xray_asset="Xray-linux-arm64-v8a.zip" ;;
        i386|i486|i586|i686) xray_asset="Xray-linux-32.zip" ;;
        armv7l) xray_asset="Xray-linux-arm32-v7a.zip" ;;
        *) fail "unsupported Xray architecture: ${ARCH}" ;;
    esac
    xray_cache_dir="${XDG_CACHE_HOME:-${HOME}/.cache}/nekobox-build"
    xray_archive="${xray_cache_dir}/${xray_asset}"
    mkdir -p "${xray_cache_dir}"
    if [[ ! -f "${xray_archive}" ]] || ! xray_verify_archive "${xray_archive}" "${xray_asset}"; then
        xray_download="${xray_archive}.part"
        rm -f -- "${xray_download}"
        curl -fL --retry 5 --retry-delay 2 --retry-all-errors \
            -o "${xray_download}" \
            "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${xray_asset}"
        xray_verify_archive "${xray_download}" "${xray_asset}"
        mv "${xray_download}" "${xray_archive}"
    fi
    unzip -oq "${xray_archive}" xray -d "${PACKAGE_DIR}"
    chmod 755 "${PACKAGE_DIR}/xray"
fi

verify_dependencies() {
    local binary="$1" output
    if ! output="$(LD_LIBRARY_PATH= ldd "${binary}" 2>&1)"; then
        printf '%s\n' "${output}" >&2
        fail "the packaged binary has incompatible shared libraries: ${binary}"
    fi
    if grep -q 'not found' <<< "${output}"; then
        printf '%s\n' "${output}" >&2
        fail "the packaged binary has unresolved shared libraries: ${binary}"
    fi
}

verify_dependencies "${PACKAGE_DIR}/nekobox"
verify_dependencies "${PACKAGE_DIR}/nekobox_core"
verify_dependencies "${PACKAGE_DIR}/libcronet.so"
while IFS= read -r plugin; do
    verify_dependencies "${plugin}"
done < <(find "${PACKAGE_DIR}/plugins" -type f -name '*.so')

naive_check_config="$(mktemp)"
cat > "${naive_check_config}" <<'EOF'
{"log":{"level":"error"},"outbounds":[{"type":"naive","tag":"naive","server":"127.0.0.1","server_port":443,"username":"verify","password":"verify","tls":{"enabled":true}}]}
EOF
if ! (
    cd "${PACKAGE_DIR}"
    ./nekobox_core sing-box check -c "${naive_check_config}"
); then
    fail "the packaged core cannot initialize a naive outbound"
fi

mkdir -p "${OUTPUT_DIR}"
archive="${OUTPUT_DIR}/${PACKAGE_NAME}.tar.gz"
tar -C "${OUTPUT_DIR}" -czf "${archive}" "${PACKAGE_NAME}"
sha256sum "${archive}" > "${archive}.sha256"

printf 'Portable package: %s\nArchive: %s\nChecksum: %s\n' \
    "${PACKAGE_DIR}" "${archive}" "${archive}.sha256"
