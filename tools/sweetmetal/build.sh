#!/bin/bash
# Build the stage-M0 SweetMetal bundle and its smoke test for iOS 16 / arm64, on the host.
#   tools/sweetmetal/build.sh
# Output: tools/sweetmetal/out/SweetMetal.bundle/{SweetMetal,Info.plist}, out/sweetmetaltest.
# Nothing is installed and no phone is touched. Needs the theos iPhoneOS 16.5 SDK and ld64 from
# ~/pixelios-artifacts/localbuild (PIXELIOS_ARTIFACTS overrides), as the Mesa/iOS builds use.
# Both binaries are ad-hoc signed with ldid -S: the SWEET AMFI patch panics on an unsigned job,
# and Metal loads the bundle as a dylib inside a signed process.
set -euo pipefail
case "${1:-}" in -h|--help) sed -n '2,/^set -euo/{/^#/s/^# \{0,1\}//p}' "$0"; exit 0 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
A=${PIXELIOS_ARTIFACTS:-$HOME/pixelios-artifacts}
IOS=$A/localbuild/theos/sdks/iPhoneOS16.5.sdk
TC=$A/localbuild/theos/toolchain/linux/iphone/bin
M=$A/mesa
VKINC=(-I"$M/src-ios-vk/include" -I"$M/src-ios-vk/src/panfrost/darwin_drm")
SHIM=$M/dylib/sweet_drm_csf.o

CC=${CC:-/usr/bin/clang-21}
[ -x "$CC" ] || CC=$(command -v clang || true)
for need in "$CC" "$TC/ld" "$TC/ldid" "$IOS/System/Library/Frameworks/Foundation.framework" "$M/src-ios-vk/include/vulkan/vulkan.h" "$SHIM"; do
	if [ ! -e "$need" ]; then
		echo "RESULT: FAIL missing $need (set PIXELIOS_ARTIFACTS or CC)" >&2
		exit 2
	fi
done

CF=(-target arm64-apple-ios16.0 -isysroot "$IOS" -B "$TC" --ld-path="$TC/ld"
    -O2 -Wall -Wextra -Wno-unused-parameter -fno-objc-arc)
O=$here/out
rm -rf "$O"
mkdir -p "$O/SweetMetal.bundle"

"$CC" "${CF[@]}" "${VKINC[@]}" -dynamiclib \
	-install_name /usr/local/lib/SweetMetal.bundle/SweetMetal \
	-o "$O/SweetMetal.bundle/SweetMetal" "$here/SweetMetal.m" "$here/vk/sweet_vk.c" \
	"$here/vk/panvk_drm_devices.c" "$SHIM" \
	-framework Foundation -framework IOKit -framework CoreFoundation -lc++ -lz -lobjc
cp "$here/Info.plist" "$O/SweetMetal.bundle/Info.plist"

"$CC" "${CF[@]}" -o "$O/sweetmetaltest" "$here/sweetmetaltest.m" \
	-framework Foundation -framework Metal -lobjc

"$TC/ldid" -S "$O/SweetMetal.bundle/SweetMetal"
"$TC/ldid" -S "$O/sweetmetaltest"

echo "RESULT: PASS built $O/SweetMetal.bundle ($(stat -c%s "$O/SweetMetal.bundle/SweetMetal") bytes) and $O/sweetmetaltest ($(stat -c%s "$O/sweetmetaltest") bytes)"
