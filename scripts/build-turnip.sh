#!/usr/bin/env bash
set -euo pipefail

die() { printf 'build-turnip: %s\n' "$*" >&2; exit 1; }
[[ $# == 3 ]] || die 'usage: build-turnip.sh MESA_SOURCE NEW_BUILD_DIR OUTPUT_SO'
src=$(realpath -e -- "$1")
build=$(realpath -m -- "$2")
out=$(realpath -m -- "$3")
[[ -f "$src/meson.build" && -d "$src/src/freedreno/vulkan" ]] || die "not a Mesa source tree: $src"
[[ ! -e "$build/meson-private/coredata.dat" ]] || die "use a fresh build directory: $build"
[[ "$build" != "$src" ]] || die 'in-source builds are not supported'

api=${ANDROID_API:-33}
sdk=${MESA_ANDROID_SDK:-37}
[[ "$api" =~ ^[0-9]+$ && "$sdk" =~ ^[0-9]+$ ]] || die 'API/SDK levels must be integers'
ndk=${NDK_ROOT:-${ANDROID_HOME:?set NDK_ROOT to the NDK r30 directory}/ndk/30.0.16248370}
tc="$(realpath -e -- "$ndk")/toolchains/llvm/prebuilt/linux-x86_64"
clang="$tc/bin/aarch64-linux-android$api-clang"
[[ -x "$clang" ]] || die "missing NDK compiler: $clang"

unset PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR
pc="$build/cross/pkgconfig"
mkdir -p -- "$pc"
zver=$(printf '#include <zlib.h>\nZLIB_VERSION\n' | "$clang" -E -P -x c - | tail -n 1 | tr -d '"')
[[ "$zver" =~ ^[0-9]+[.][0-9] ]] || die 'could not read zlib version from the NDK'
printf 'Name: zlib\nDescription: Android platform zlib\nVersion: %s\nLibs: -lz\n' "$zver" > "$pc/zlib.pc"

cat > "$build/cross/android.ini" <<CROSS
[binaries]
c = '$clang'
cpp = '$clang++'
ar = '$tc/bin/llvm-ar'
strip = '$tc/bin/llvm-strip'
pkg-config = 'pkg-config'

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[properties]
needs_exe_wrapper = true
pkg_config_libdir = ['$pc']

[built-in options]
cpp_link_args = ['-static-libstdc++']
CROSS

meson setup "$build" "$src" --cross-file "$build/cross/android.ini" \
    --buildtype=release --prefix=/usr --libdir=lib --wrap-mode=nofallback \
    -Dplatforms=android -Dandroid-stub=true -Dplatform-sdk-version="$sdk" \
    -Dgallium-drivers= -Dvulkan-drivers=freedreno -Dfreedreno-kmds=kgsl \
    -Dllvm=disabled -Degl=disabled -Dgbm=disabled -Dvideo-codecs= \
    -Dxmlconfig=disabled -Dexpat=disabled -Dlibunwind=disabled \
    -Dzlib=enabled -Dzstd=disabled -Dshader-cache=enabled \
    -Dvalgrind=disabled -Dlmsensors=disabled -Dmicrosoft-clc=disabled \
    -Dbuild-tests=false
ninja -C "$build" -j "${BUILD_JOBS:-$(nproc)}" \
    src/freedreno/vulkan/libvulkan_freedreno.so \
    src/freedreno/vulkan/freedreno_icd.aarch64.json
meson install -C "$build" --destdir "$build/stage" --tags runtime --no-rebuild --strip
so="$build/stage/usr/lib/libvulkan_freedreno.so"
"$tc/bin/llvm-readelf" --dynamic "$so" > "$build/elf-dynamic.txt"
if grep -Eq '\((RUNPATH|RPATH)\)|\[libc\+\+_shared\.so\]' "$build/elf-dynamic.txt"; then
    die 'unexpected runtime path or shared libc++ dependency in installed driver'
fi
"$tc/bin/llvm-readelf" --dyn-syms -W "$so" > "$build/elf-dynsym.txt"
awk '$5 == "GLOBAL" && $7 != "UND" && $8 == "HMI" {found=1} END {exit !found}' \
    "$build/elf-dynsym.txt" || die 'Android HAL module (HMI) export missing'
install -Dm755 -- "$so" "$out"
