# Host helpers and the native toolchains of the portable build; sourced by build.sh, smoke/smoke.sh, replica/build.sh and
# runtime/run.sh (after `set -euo pipefail`, before their argument parsing).
#
# Hosts: Linux (the reference: WSL / Ubuntu 24.04, clang 18) and macOS (Homebrew LLVM 18). The scripts need bash >= 4
# (mapfile, empty arrays under `set -u`); macOS ships bash 3.2, so this file re-runs the calling script under a newer bash when
# there is one (`brew install bash`; LEKMOD_BASH names another).
#
# Native targets (lekmod_native_toolchain):
#   linux  on Linux: CXX/CC (default clang++-18/clang-18), AR (default llvm-ar-18), -fPIC; libc++ when it is installed (see build.sh).
#   linux  on macOS: a cross build for x86_64-linux-gnu with LLVM 18 (CIV5_LLVM_ROOT) and an Ubuntu 24.04 x86_64 sysroot
#          (CIV5_LINUX_SYSROOT: the libc6-dev, libc++-18-dev, libc++abi-18-dev, libunwind-18-dev, libgcc-13-dev packages of the
#          Linux build), linked with ld.lld; its libc++ is the sysroot's (18.1.3, the one of the Linux build), so the archive is the
#          Linux build's. Its programs (smoke, run.sh) run on Linux only.
#   macos  on macOS: the host (arm64 or x86_64) with LLVM 18's clang and libc++ (CIV5_LLVM_ROOT, default the Homebrew llvm@18):
#          the same libc++ generation as the Linux build, so the containers behave the same (build.sh: HYG-0011 and the frozen
#          C++03 headers of the wasm build). The SDK is the one of the active developer directory (SDKROOT, else
#          `xcrun --show-sdk-path`); MACOSX_DEPLOYMENT_TARGET defaults to 11.0, Rust's for aarch64-apple-darwin.
#          A development core, not the server's: the archive imports pow, log10, logf and atan2 from the system libm, and
#          Apple's pow differs from glibc's in the last bit for some arguments (pow(2910, 0.75), seen 2026-11-29). An observer
#          game (runtime/run.sh --scenario observer, seed 1, --ai 3) has the Linux digests up to turn 151 and leaves them at
#          turn 152; seed 2 --ai 5 stays equal for 200 turns. Its build id is the Linux core's (the saves are not refused).
#
# CIV5_LLVM_ROOT: an LLVM 18 install (bin/clang++, bin/llvm-ar, bin/ld.lld, lib/c++); default: `brew --prefix llvm@18`,
#   /opt/homebrew/opt/llvm@18 or /usr/local/opt/llvm@18. Another major version is refused: the libc++ generation decides
#   container behaviour that the game state depends on.

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
	for lekmod_b in "${LEKMOD_BASH:-}" /opt/homebrew/bin/bash /usr/local/bin/bash; do
		[ -n "$lekmod_b" ] && [ -x "$lekmod_b" ] && exec "$lekmod_b" "$0" "$@"
	done
	echo "$(basename "$0"): needs bash >= 4 (this is $BASH_VERSION); on macOS: brew install bash (or set LEKMOD_BASH)" >&2
	exit 2
fi

lekmod_host_os() { uname -s; }

lekmod_ncpu() { nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4; }

# sha1sum's output ("<hex>  <name>") from sha1sum (GNU) or shasum (macOS).
lekmod_sha1() { if command -v sha1sum >/dev/null; then sha1sum "$@"; else shasum -a 1 "$@"; fi; }

lekmod_llvm_root() {
	local r="${CIV5_LLVM_ROOT:-}" c
	if [ -z "$r" ]; then
		for c in "$(brew --prefix llvm@18 2>/dev/null || true)" /opt/homebrew/opt/llvm@18 /usr/local/opt/llvm@18; do
			[ -n "$c" ] && [ -x "$c/bin/clang++" ] && { r="$c"; break; }
		done
	fi
	[ -n "$r" ] && [ -x "$r/bin/clang++" ] || { echo "toolchain.sh: LLVM 18 not found: set CIV5_LLVM_ROOT (macOS: brew install llvm@18)" >&2; return 2; }
	local v; v="$("$r/bin/clang++" --version | head -n1)"
	case "$v" in *"clang version 18."*) ;; *) echo "toolchain.sh: CIV5_LLVM_ROOT=$r is not LLVM 18 ($v)" >&2; return 2 ;; esac
	(cd "$r" && pwd)
}

# Sets for TARGET (linux|macos) and the C++ library request STDLIB (auto|libc++|libstdc++):
#   CXX CC AR, AR_FLAGS (before the operation letters), TARGET_FLAGS (compile, C and C++), STDLIB (resolved),
#   STDLIB_FLAGS (C++ compile and link), LINK_FLAGS (link), SYS_LIBS (link, last), NO_UNDEFINED (link),
#   LIBCXX_DIR (macos: the directory of the libc++ to link), CROSS (1 when the programs do not run on this host),
#   LD_STYLE (gnu|darwin) for lekmod_whole_archive LIB (one link flag per line that takes every object of LIB).
lekmod_native_toolchain() {
	local target="$1" stdlib="${2:-auto}" host
	host="$(lekmod_host_os)"
	AR_FLAGS=(); LINK_FLAGS=(); SYS_LIBS=(-lm -lpthread); NO_UNDEFINED=(-Wl,--no-undefined); LIBCXX_DIR=; CROSS=0; LD_STYLE=gnu
	case "$target:$host" in
		linux:Linux)
			CXX="${CXX:-$(command -v clang++-18 || command -v clang++)}"
			CC="${CC:-$(command -v clang-18 || command -v clang)}"
			AR="${AR:-$(command -v llvm-ar-18 || command -v llvm-ar || command -v ar)}"
			TARGET_FLAGS=(-fPIC)
			# libc++ when available: WASM uses it, and libstdc++/libc++ order std::sort ties differently.
			if [ "$stdlib" = auto ]; then
				if echo '#include <vector>' | "$CXX" -stdlib=libc++ -x c++ -fsyntax-only - >/dev/null 2>&1; then stdlib=libc++; else stdlib=libstdc++; fi
			fi
			case "$stdlib" in
				libc++) STDLIB_FLAGS=(-stdlib=libc++) ;;
				libstdc++) STDLIB_FLAGS=() ;;
				*) echo "toolchain.sh: --stdlib must be auto, libstdc++ or libc++" >&2; return 2 ;;
			esac
			;;
		linux:Darwin)
			local llvm sysroot="${CIV5_LINUX_SYSROOT:-}"
			llvm="$(lekmod_llvm_root)" || return 2
			[ -n "$sysroot" ] && [ -f "$sysroot/usr/include/stdio.h" ] && [ -d "$sysroot/usr/lib/llvm-18/include/c++/v1" ] || {
				echo "toolchain.sh: the cross build for Linux needs CIV5_LINUX_SYSROOT: an Ubuntu 24.04 x86_64 sysroot with libc6-dev and libc++-18-dev (got '${sysroot}')" >&2; return 2; }
			sysroot="$(cd "$sysroot" && pwd)"
			case "$stdlib" in auto|libc++) stdlib=libc++ ;; *) echo "toolchain.sh: the cross build for Linux uses libc++ only" >&2; return 2 ;; esac
			CXX="$llvm/bin/clang++"; CC="$llvm/bin/clang"; AR="$llvm/bin/llvm-ar"; AR_FLAGS=(--format=gnu)
			TARGET_FLAGS=(--no-default-config --target=x86_64-linux-gnu "--sysroot=$sysroot" -fPIC)
			# The sysroot's libc++ headers, not LLVM's own (those are the Homebrew build's, 18.1.8, with its __config_site).
			STDLIB_FLAGS=(-stdlib=libc++ -nostdinc++ -isystem "$sysroot/usr/lib/llvm-18/include/c++/v1")
			LINK_FLAGS=(-fuse-ld=lld "-L$sysroot/usr/lib/llvm-18/lib")
			CROSS=1
			;;
		macos:Darwin)
			local llvm sdk="${SDKROOT:-}"
			llvm="$(lekmod_llvm_root)" || return 2
			[ -n "$sdk" ] || sdk="$(xcrun --show-sdk-path)"
			case "$stdlib" in auto|libc++) stdlib=libc++ ;; *) echo "toolchain.sh: the macOS build uses libc++ only" >&2; return 2 ;; esac
			export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-11.0}"
			CXX="$llvm/bin/clang++"; CC="$llvm/bin/clang"; AR="$llvm/bin/llvm-ar"; AR_FLAGS=(--format=darwin)
			# Homebrew's clang pins the Command Line Tools SDK (config files, and the default sysroot of its links), whose stubs the
			# active linker may not read: --no-default-config, and --sysroot (-isysroot alone leaves the link's -syslibroot alone).
			TARGET_FLAGS=(--no-default-config "--sysroot=$sdk")
			STDLIB_FLAGS=(-stdlib=libc++)
			LIBCXX_DIR="$llvm/lib/c++"
			LINK_FLAGS=("-L$LIBCXX_DIR")
			SYS_LIBS=(); NO_UNDEFINED=(); LD_STYLE=darwin  # libm and pthread are in libSystem; ld64 refuses undefined symbols by default
			;;
		macos:*) echo "toolchain.sh: --target macos builds on macOS only" >&2; return 2 ;;
		*) echo "toolchain.sh: no native toolchain for target '$target' on $host" >&2; return 2 ;;
	esac
	STDLIB="$stdlib"
}

# The stdlib: line of a build.sh output's build-info.txt (libc++ or libstdc++), for the programs linked against it.
lekmod_lib_stdlib() { if grep -q '^stdlib: libc++' "$1/build-info.txt" 2>/dev/null; then echo libc++; else echo libstdc++; fi; }

# lekmod_link_native OUT LIB OBJ...: links a program from OBJ... and every object of the archive LIB, no undefined symbols.
lekmod_link_native() {
	local out="$1" lib="$2" whole; shift 2
	mapfile -t whole < <(lekmod_whole_archive "$lib")
	"$CXX" "${TARGET_FLAGS[@]}" "${STDLIB_FLAGS[@]}" "${LINK_FLAGS[@]}" -o "$out" "$@" "${whole[@]}" "${NO_UNDEFINED[@]}" "${SYS_LIBS[@]}"
}

lekmod_whole_archive() {
	if [ "${LD_STYLE:-gnu}" = darwin ]; then
		printf '%s\n' "-Wl,-force_load,$1"
	else
		printf '%s\n' -Wl,--whole-archive "$1" -Wl,--no-whole-archive
	fi
}
