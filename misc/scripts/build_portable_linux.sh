#!/usr/bin/env bash
# Build with the official Godot 4.6 Linux SDK (GCC 13.2, glibc 2.28).
set -euo pipefail

if [[ ${1:-} == --help ]]; then
	echo "Usage: $0 [editor|template_debug|template_release]"
	echo "Environment: ARCH=x86_64|x86_32|arm64|arm32, JOBS=<nproc>, GODOT_SOURCE_DIR=checkout"
	echo "Output and build cache: <checkout>/.cache/portable-linux/"
	exit 0
fi

target=${1:-editor}
case "$target" in
editor | template_debug | template_release) ;;
*)
	echo "Unknown target: $target" >&2
	exit 1
	;;
esac
[[ $# -le 1 ]] || {
	echo "Only one target is accepted." >&2
	exit 1
}
arch=${ARCH:-x86_64}
case "$arch" in
x86_64 | x86_32 | arm64 | arm32) ;;
*)
	echo "Unsupported architecture: $arch" >&2
	exit 1
	;;
esac
[[ $(uname -m) == x86_64 ]] || {
	echo "The official SDK executables require an x86_64 Linux build host." >&2
	exit 1
}
jobs=${JOBS:-$(nproc)}
[[ $jobs =~ ^[1-9][0-9]*$ ]] || {
	echo "JOBS must be a positive integer." >&2
	exit 1
}

root=$(git -C "${GODOT_SOURCE_DIR:-$PWD}" rev-parse --show-toplevel)
cd "$root"
cache="$root/.cache/portable-linux"
workspace="$cache/builds/$arch/$target"
mkdir -p "$workspace"
# Do not let another invocation replace this target's snapshot mid-build.
exec 9>"$workspace/build.lock"
flock --nonblock 9 || {
	echo "A Linux $arch/$target build is already running." >&2
	exit 1
}

# Pin the official container recipes, not their moving branch. Fedora packages
# remain upstream-managed; this is a pinned toolchain, not a bit-reproducible image.
revision=3f3cc50c3f91c2be66e37aece9d9a57284e39db7
image="localhost/godot-linux:portable-${revision:0:12}"
base="localhost/godot-fedora:portable-${revision:0:12}"
if ! podman image exists "$image"; then
	recipes=$(mktemp -d)
	trap 'rm -rf "$recipes"' EXIT
	for recipe in Dockerfile.base Dockerfile.linux; do
		curl --fail --location --retry 3 \
			"https://raw.githubusercontent.com/godotengine/build-containers/$revision/$recipe" \
			--output "$recipes/$recipe"
	done
	podman build --tag "$base" --file "$recipes/Dockerfile.base" "$recipes"
	podman build --tag "$image" --build-arg "img_version=portable-${revision:0:12}" \
		--file "$recipes/Dockerfile.linux" "$recipes"
fi

# Include local edits and untracked, non-ignored source files, but never the
# Nix-built bin/, objects, .git/, or this script's own cache. The host checkout
# is not mounted into the build container.
git ls-files --cached --others --exclude-standard --deduplicate -z |
	tar --null --no-recursion --ignore-failed-read \
		--files-from=- --create --file="$workspace/source.tar"

podman run --rm --interactive --network=none \
	--volume "$cache:/work:z" \
	--env "BUILD_ARCH=$arch" --env "BUILD_TARGET=$target" --env "BUILD_JOBS=$jobs" \
	"$image" bash -s <<'CONTAINER'
set -euo pipefail
case "$BUILD_ARCH" in
    x86_64) sdk=$GODOT_SDK_LINUX_X86_64; triple=x86_64-godot-linux-gnu ;;
    x86_32) sdk=$GODOT_SDK_LINUX_X86_32; triple=i686-godot-linux-gnu ;;
    arm64) sdk=$GODOT_SDK_LINUX_ARM64; triple=aarch64-godot-linux-gnu ;;
    arm32) sdk=$GODOT_SDK_LINUX_ARM32; triple=arm-godot-linux-gnueabihf ;;
esac
export PATH="$sdk/bin:$BASE_PATH"
export TERM=xterm
workspace="/work/builds/$BUILD_ARCH/$BUILD_TARGET"
rm -rf "$workspace/source"
mkdir -p "$workspace/source"
cd "$workspace/source"
tar xf "$workspace/source.tar"
# Explicitly use the SDK compiler; never pick up Fedora's host toolchain.
scons -j"$BUILD_JOBS" platform=linuxbsd arch="$BUILD_ARCH" target="$BUILD_TARGET" \
    CC="$sdk/bin/$triple-gcc" CXX="$sdk/bin/$triple-g++" \
    production=yes lto=none use_static_cpp=yes use_sowrap=yes use_volk=yes \
    accesskit=no cache_path=/work/scons-cache

out="/work/out/$BUILD_ARCH/$BUILD_TARGET"
mkdir -p "$out"
for binary in bin/godot.linuxbsd."$BUILD_TARGET".*; do
    # Fail rather than silently distributing a binary with a newer glibc ABI
    # or a Nix-store interpreter/RPATH. Includes the ELF symbol version table.
    python3 - "$binary" <<'PY'
import re
import subprocess
import sys

binary = sys.argv[1]
elf = subprocess.check_output(["readelf", "-W", "-l", "-d", "-V", binary], text=True)
versions = [tuple(map(int, v.split("."))) for v in re.findall(r"GLIBC_([0-9.]+)", elf)]
if "/nix/store/" in elf:
    raise SystemExit(f"Unexpected Nix runtime reference: {binary}")
if not versions or max(versions) > (2, 28):
    raise SystemExit(f"Unexpected glibc baseline: {binary}: {max(versions, default=None)}")
print(f"{binary}: maximum required glibc = {'.'.join(map(str, max(versions)))}")
PY
    cp "$binary" "$out/"
done
cp LICENSE.txt "$out/"
CONTAINER

printf '\nPortable build output: %s/out/%s/%s/\n' "$cache" "$arch" "$target"
