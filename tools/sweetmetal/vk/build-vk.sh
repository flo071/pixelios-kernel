#!/bin/bash
# Build the stage-M1 PanVK gate for cheetah on the host (docs/research/46): libvulkan_panfrost.dylib
# (Mesa 26.3.1, panthor, arch 10) + sweetvktest, the binary that opens the ICD directly and asks for
# a VkDevice on the Mali-G710.
#   tools/sweetmetal/vk/build-vk.sh
# Builds the Mesa dylib if it is missing (that step is the heavy one; wrap the caller in tools/heavy-job).
# The Meson tree is ~/pixelios-artifacts/mesa/src-ios-vk (PIXELIOS_ARTIFACTS overrides): the patched
# userland tree (0001-0003) + tools/sweetmetal/mesa/0004-0006. Nothing is installed; no phone is touched.
# Output: tools/sweetmetal/vk/out/{libvulkan_panfrost.dylib,sweetvktest} and out/overlay/.
set -euo pipefail
case "${1:-}" in -h|--help) sed -n '2,/^set -euo/{/^#/s/^# \{0,1\}//p}' "$0"; exit 0 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
A=${PIXELIOS_ARTIFACTS:-$HOME/pixelios-artifacts}
M=$A/mesa
SRC=$M/src-ios-vk
B=$M/build-ios-vk
IOS=$A/localbuild/theos/sdks/iPhoneOS16.5.sdk
TC=$A/localbuild/theos/toolchain/linux/iphone/bin
CC=${CC:-/usr/bin/clang-21}
if [ ! -x "$CC" ]; then
	CC=$(command -v clang) || { echo "SWEETMETAL GAP: neither $CC nor a clang on PATH" >&2; exit 1; }
fi
for need in "$CC" "$TC/ld" "$TC/ldid" "$IOS" "$SRC/src/panfrost/darwin_drm/xf86drm.h" "$M/dylib/sweet_drm_csf.o"; do
	if [ ! -e "$need" ]; then
		echo "RESULT: FAIL missing $need (build pixelios-userland tools/mesa-csf first)" >&2
		exit 2
	fi
done

DYLIB=$B/src/panfrost/vulkan/libvulkan_panfrost.dylib
if [ ! -f "$DYLIB" ]; then
	echo "build-vk: $DYLIB missing; building it (heavy: wrap in tools/heavy-job if not already)"
	PATH=$M/host-bin:$PATH ninja -C "$B" src/panfrost/vulkan/libvulkan_panfrost.dylib
fi

CF=(-target arm64-apple-ios16.0 -isysroot "$IOS" -B "$TC" --ld-path="$TC/ld"
    -O2 -Wall -Wextra -Wno-unused-parameter)
INC=(-I"$SRC/include" -I"$SRC/src" -I"$SRC/src/panfrost/darwin_drm")
O=$here/out
rm -rf "$O"
mkdir -p "$O/overlay/usr/local/lib" "$O/overlay/usr/local/bin"
cp "$DYLIB" "$O/libvulkan_panfrost.dylib"

"$CC" "${CF[@]}" "${INC[@]}" -c -o "$O/panvk_drm_devices.o" "$here/panvk_drm_devices.c"
"$CC" "${CF[@]}" "${INC[@]}" -c -o "$O/sweetvktest.o" "$here/sweetvktest.c"
"$CC" "${CF[@]}" -o "$O/sweetvktest" "$O/sweetvktest.o" "$O/panvk_drm_devices.o" \
	"$M/dylib/sweet_drm_csf.o" \
	-framework IOKit -framework CoreFoundation -lobjc -lc++ \
	-Wl,-undefined,dynamic_lookup
"$TC/ldid" -S "$O/sweetvktest"
"$TC/ldid" -S "$O/libvulkan_panfrost.dylib"

cp "$O/libvulkan_panfrost.dylib" "$O/overlay/usr/local/lib/"
cp "$O/sweetvktest" "$O/overlay/usr/local/bin/"
chmod 0755 "$O/overlay/usr/local/bin/sweetvktest"

echo "RESULT: PASS built $O/sweetvktest and $O/libvulkan_panfrost.dylib ($(stat -c%s "$O/libvulkan_panfrost.dylib") bytes)"
echo "next: stage a launchd job + boot the image with the overlay (tools/sweetmetal/vk/README.md)"
