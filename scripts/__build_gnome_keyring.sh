#!/usr/bin/env bash
# Build Ubuntu's gnome-keyring with the local fixes in
# patches/gnome-keyring, inside an ubuntu:24.04 container so the host needs
# no build dependencies. Output goes to the build dir: the .deb files, plus
# unstripped patched and pristine daemons for tests/shell/gnome_keyring_*_test.sh.
#
#   scripts/__build_gnome_keyring.sh            # build only
#   scripts/__build_gnome_keyring.sh --install  # build, test, then sudo apt install
#
# Installing replaces /usr/bin/gnome-keyring-daemon; the running daemon keeps
# the old binary until it restarts (next login, or a restart of the unit).
set -eo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
patch_dir=$repo_root/patches/gnome-keyring
build_dir=${XDG_CACHE_HOME:-$HOME/.cache}/gnome-keyring-build
local_suffix=+serval2

# installed_version prints the installed gnome-keyring package version.
installed_version() {
  dpkg-query -W -f='${Version}' gnome-keyring
}

# container_build runs the package build in ubuntu:24.04 and fills $build_dir.
container_build() {
  local version=$1
  rm -f "$build_dir"/*.deb "$build_dir"/gnome-keyring-daemon.*
  mkdir -p "$build_dir"
  docker run --rm -i \
    -e GK_VERSION="$version" -e GK_SUFFIX="$local_suffix" \
    -e HOST_IDS="$(id -u):$(id -g)" \
    -v "$patch_dir":/patch:ro -v "$build_dir":/out \
    ubuntu:24.04 bash -s <<'EOF'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources
apt-get update -qq
apt-get install -y -qq --no-install-recommends dpkg-dev devscripts quilt fakeroot >/dev/null
mkdir -p /build && cd /build
apt-get source -qq "gnome-keyring=$GK_VERSION"
apt-get build-dep -y -qq "gnome-keyring=$GK_VERSION" >/dev/null
cd gnome-keyring-*/
export QUILT_PATCHES=debian/patches
patches=(/patch/*.patch)
for patch in "${patches[@]}"; do
  cp "$patch" debian/patches/
  basename "$patch" >> debian/patches/series
done
quilt push -a || [[ $? == 2 ]] # 2: nothing left to push
DEBEMAIL=piotr.zaniewski@loft.sh DEBFULLNAME="Piotr Zaniewski" \
  dch -v "$GK_VERSION$GK_SUFFIX" -D noble "Local: survive a missing client record, keep multi-line secrets readable."
DEB_BUILD_OPTIONS="nocheck parallel=$(nproc)" dpkg-buildpackage -b -uc -us >/build/build.log 2>&1 || { tail -40 /build/build.log; exit 1; }
cp ../*.deb /out/
# gnome-keyring 46 builds with autotools: keep the unstripped daemon from the
# build tree, then rebuild it without our patches as the test baseline.
builddir=$(dirname "$(find . -maxdepth 3 -name config.status -not -path './.pc/*' -print -quit)")
elf_daemon() {
  local d
  for d in "$builddir/gnome-keyring-daemon" "$builddir/.libs/gnome-keyring-daemon"; do
    [[ -f "$d" && "$(head -c 4 "$d" | od -An -c | tr -d ' ')" == '177ELF' ]] && { echo "$d"; return; }
  done
  echo "no ELF gnome-keyring-daemon under $builddir" >&2; return 1
}
cp "$(elf_daemon)" /out/gnome-keyring-daemon.patched
mapfile -t patched_files < <(for _ in "${patches[@]}"; do quilt files; quilt pop >&2; done | sort -u)
touch "${patched_files[@]}"
make -C "$builddir" gnome-keyring-daemon >/dev/null
cp "$(elf_daemon)" /out/gnome-keyring-daemon.pristine
chown "$HOST_IDS" /out/*
echo "built $GK_VERSION$GK_SUFFIX"
EOF
}

# install_debs installs the rebuilt packages that are installed on the host now.
install_debs() {
  local version=$1 pkg debs=()
  for pkg in gnome-keyring gnome-keyring-pkcs11 libpam-gnome-keyring; do
    dpkg-query -W "$pkg" >/dev/null 2>&1 || continue
    debs+=("$build_dir/${pkg}_${version}${local_suffix}_"*.deb)
  done
  sudo apt-get install -y "${debs[@]}"
}

main() {
  local version
  version=$(installed_version)
  version=${version%+serval*}
  container_build "$version"
  ls -1 "$build_dir"
  [[ "$1" == "--install" ]] || return 0
  local test
  for test in "$repo_root"/tests/shell/gnome_keyring_*_test.sh; do
    bash "$test" "$build_dir/gnome-keyring-daemon.pristine" "$build_dir/gnome-keyring-daemon.patched"
  done
  install_debs "$version"
}

main "$@"
