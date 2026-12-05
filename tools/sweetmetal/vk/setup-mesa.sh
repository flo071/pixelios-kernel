#!/bin/bash
# Prepare the PanVK build tree for stage M1 on the host (docs/research/46).
#   tools/sweetmetal/vk/setup-mesa.sh [--force]
# Creates ~/pixelios-artifacts/mesa/src-ios-vk as a git worktree of the patched Mesa 26.3.1 tree that
# pixelios-userland tools/mesa-csf/build.sh made (that tree already has 0001 darwin-drm, 0002 G710 model,
# 0003 Mach-O shader cache), applies this repo's 0004-0006 PanVK port patches and configures the Vulkan
# build dir. Idempotent; --force deletes and recreates both. No phone, nothing installed.
set -euo pipefail
case "${1:-}" in -h|--help) sed -n '2,/^set -euo/{/^#/s/^# \{0,1\}//p}' "$0"; exit 0 ;; esac
force=0
[ "${1:-}" = --force ] && force=1

A=${PIXELIOS_ARTIFACTS:-$HOME/pixelios-artifacts}
M=$A/mesa
SRC=$M/src-ios
VK=$M/src-ios-vk
B=$M/build-ios-vk
here=$(cd "$(dirname "$0")" && pwd)
PATCHES=$(cd "$here/.." && pwd)/mesa

[ -d "$SRC/.git" ] || { echo "RESULT: FAIL $SRC is not the patched Mesa tree (run pixelios-userland tools/mesa-csf/build.sh once)" >&2; exit 2; }
if [ $force = 1 ]; then
	git -C "$SRC" worktree remove --force "$VK" 2>/dev/null || rm -rf "$VK"
	rm -rf "$B"
fi
if [ ! -d "$VK" ]; then
	git -C "$SRC" worktree add -q "$VK" HEAD
fi
for p in "$PATCHES"/000[4-9]-*.patch; do
	[ -f "$p" ] || { echo "RESULT: FAIL missing $p" >&2; exit 2; }
	if git -C "$VK" apply --check "$p" 2>/dev/null; then
		git -C "$VK" apply "$p"
		echo "applied $(basename "$p")"
	elif git -C "$VK" apply --reverse --check "$p" 2>/dev/null; then
		echo "already applied $(basename "$p")"
	else
		echo "RESULT: FAIL $(basename "$p") neither applies nor is applied (tree diverged; use --force)" >&2
		exit 1
	fi
done

if [ ! -f "$B/build.ninja" ]; then
	(cd "$VK" && PATH=$M/host-bin:$PATH meson setup "$B" --cross-file "$M/cross/ios-arm64.ini" \
		-Ddarwin-drm=true -Dbuildtype=debugoptimized -Ddefault_library=static \
		-Dgallium-drivers= -Dvulkan-drivers=panfrost -Dplatforms= \
		-Dglx=disabled -Degl=disabled -Dgles1=disabled -Dgles2=disabled -Dopengl=false \
		-Dgbm=disabled -Dllvm=disabled -Dshared-glapi=disabled \
		-Dmesa-clc=system -Dprecomp-compiler=system -Dvalgrind=disabled -Dlibunwind=disabled \
		-Dzstd=disabled -Dexpat=disabled -Dshader-cache=disabled -Dvulkan-beta=true)
fi
echo "RESULT: PASS $VK + $B ready; now tools/sweetmetal/vk/build-vk.sh"
