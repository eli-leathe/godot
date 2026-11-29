#!/usr/bin/env bash
# Cross-build Windows Godot using the pinned official Godot 4.6 container.
set -euo pipefail

if [[ ${1:-} == --help ]]; then
	echo "Usage: $0 [editor|template_debug|template_release]"
	echo "Environment: ARCH=x86_64|x86_32|arm64, JOBS=<nproc>, GODOT_SOURCE_DIR=checkout"
	echo "Output and build cache: <checkout>/.cache/portable-windows/"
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
x86_64 | x86_32 | arm64) ;;
*)
	echo "Unsupported architecture: $arch" >&2
	exit 1
	;;
esac
[[ $(uname -m) == x86_64 ]] || {
	echo "The official container toolchains require an x86_64 Linux build host." >&2
	exit 1
}
jobs=${JOBS:-$(nproc)}
[[ $jobs =~ ^[1-9][0-9]*$ ]] || {
	echo "JOBS must be a positive integer." >&2
	exit 1
}

root=$(git -C "${GODOT_SOURCE_DIR:-$PWD}" rev-parse --show-toplevel)
cd "$root"
cache="$root/.cache/portable-windows"
workspace="$cache/builds/$arch/$target"
mkdir -p "$workspace"
# Do not let another invocation replace this target's snapshot mid-build.
exec 9>"$workspace/build.lock"
flock --nonblock 9 || {
	echo "A Windows $arch/$target build is already running." >&2
	exit 1
}

# Same upstream revision and shared base image as build_portable_linux.sh.
# Fedora repositories are mutable; this is not a bit-reproducible build.
revision=3f3cc50c3f91c2be66e37aece9d9a57284e39db7
image="localhost/godot-windows:portable-${revision:0:12}"
base="localhost/godot-fedora:portable-${revision:0:12}"
if ! podman image exists "$image"; then
	recipes=$(mktemp -d)
	trap 'rm -rf "$recipes"' EXIT
	for recipe in Dockerfile.base Dockerfile.windows; do
		curl --fail --location --retry 3 \
			"https://raw.githubusercontent.com/godotengine/build-containers/$revision/$recipe" \
			--output "$recipes/$recipe"
	done
	# Reuse the Linux build's base image, if already available.
	if ! podman image exists "$base"; then
		podman build --tag "$base" --file "$recipes/Dockerfile.base" "$recipes"
	fi
	podman build --tag "$image" --build-arg "img_version=portable-${revision:0:12}" \
		--file "$recipes/Dockerfile.windows" "$recipes"
fi

# Snapshot local edits and non-ignored untracked files without reusing any
# native Linux/Nix objects, binaries, or the host's build environment.
git ls-files --cached --others --exclude-standard --deduplicate -z |
	tar --null --no-recursion --ignore-failed-read \
		--files-from=- --create --file="$workspace/source.tar"

podman run --rm --interactive --network=none \
	--volume "$cache:/work:z" \
	--env "BUILD_ARCH=$arch" --env "BUILD_TARGET=$target" --env "BUILD_JOBS=$jobs" \
	"$image" bash -s <<'CONTAINER'
set -euo pipefail
export TERM=xterm
workspace="/work/builds/$BUILD_ARCH/$BUILD_TARGET"
rm -rf "$workspace/source"
mkdir -p "$workspace/source"
cd "$workspace/source"
tar xf "$workspace/source.tar"

compiler_options=()
if [[ $BUILD_ARCH == arm64 ]]; then
    compiler_options=(use_llvm=yes mingw_prefix=/root/llvm-mingw)
fi
# Vulkan and native OpenGL remain available. Disable features requiring extra
# separately downloaded SDKs (Direct3D 12, ANGLE, AccessKit, and C++/WinRT).
scons -j"$BUILD_JOBS" platform=windows arch="$BUILD_ARCH" target="$BUILD_TARGET" \
    use_mingw=yes use_static_cpp=yes production=yes lto=none \
    d3d12=no angle=no accesskit=no winrt=no \
    cache_path=/work/scons-cache "${compiler_options[@]}"

out="/work/out/$BUILD_ARCH/$BUILD_TARGET"
mkdir -p "$out"
# Includes the editor's console launcher, if generated.
cp bin/godot.windows."$BUILD_TARGET".*.exe "$out/"
cp LICENSE.txt "$out/"
CONTAINER

printf '\nWindows build output: %s/out/%s/%s/\n' "$cache" "$arch" "$target"
