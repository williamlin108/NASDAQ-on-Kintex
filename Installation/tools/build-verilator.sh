#!/bin/bash
# Build and install Verilator 5.054 into ~/.local (no sudo). The FPGA testbenches need
# 5.054: Ubuntu 26.04's package (5.032) does not know their lint codes (PROCASSINIT).
# Needs the build packages that install.sh installs:
#   autoconf flex bison help2man libfl-dev perl make g++ python3
#
#   tools/build-verilator.sh            # build v5.054 unless ~/.local/bin/verilator already is it
#   tools/build-verilator.sh --force    # rebuild anyway
set -euo pipefail

VERSION=5.054
TAG=v5.054
# The tag's commit, so a moved tag is noticed (recorded 2026-12-10 from github.com/verilator/verilator).
COMMIT=bbb60a403932a9f695cb6ff001ceb73de6ad9234
PREFIX="$HOME/.local"
SRC="$HOME/.cache/verilator-$VERSION"

# Print an error and exit.
die() {
	echo "build-verilator.sh: $*" >&2
	exit 1
}

# True when the installed verilator is already this version.
up_to_date() {
	[ -x "$PREFIX/bin/verilator" ] && "$PREFIX/bin/verilator" --version 2>/dev/null | grep -q "Verilator $VERSION "
}

# Clone the pinned tag and check its commit.
fetch() {
	if [ ! -d "$SRC/.git" ]; then
		git clone --quiet --depth 1 --branch "$TAG" https://github.com/verilator/verilator.git "$SRC"
	fi
	[ "$(git -C "$SRC" rev-parse HEAD)" = "$COMMIT" ] || die "tag $TAG is not commit $COMMIT; check upstream before trusting it"
}

# Configure, build and install into PREFIX.
build() {
	local p
	for p in autoconf flex bison help2man; do
		command -v "$p" >/dev/null || die "$p missing: sudo apt-get install -y autoconf flex bison help2man libfl-dev"
	done
	cd "$SRC"
	autoconf
	./configure --prefix="$PREFIX"
	make -j "$(nproc)"
	make install
}

main() {
	if [ "${1:-}" != --force ] && up_to_date; then
		echo "Verilator $VERSION already installed in $PREFIX"
		return 0
	fi
	fetch
	build
	up_to_date || die "installed, but $PREFIX/bin/verilator does not report $VERSION"
	echo "Verilator $VERSION installed in $PREFIX/bin (make sure it is before /usr/bin on PATH)"
}

main "$@"
