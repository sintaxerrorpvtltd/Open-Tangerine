#!/bin/bash
# Builds the image optimizers used by "Optimize Images" from the pinned upstream
# archives in Vendor/Optimizers. Nothing is downloaded.
#
#   scripts/build-optimizers.sh OUTPUT_DIR
#
# ARCHS="arm64 x86_64" builds universal tools; the default is this Mac's architecture.
# CC, CXX and ARCH_FLAGS can be overridden to cross-check the portable C/C++ tools
# on another system; the macOS-only steps are then skipped.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
vendor="$root/Vendor/Optimizers"
if [[ $# -ne 1 ]]; then echo "usage: $0 OUTPUT_DIR" >&2; exit 64; fi
mkdir -p "$1"
output="$(cd "$1" && pwd)"

MIN_MACOS="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
ARCHS="${ARCHS:-$(uname -m)}"
on_mac=0
if [[ "$(uname -s)" == Darwin ]]; then
  on_mac=1
  CC="${CC:-xcrun clang}"
  CXX="${CXX:-xcrun clang++}"
  if [[ -z "${ARCH_FLAGS+set}" ]]; then
    ARCH_FLAGS="-mmacosx-version-min=$MIN_MACOS"
    for arch in $ARCHS; do ARCH_FLAGS="$ARCH_FLAGS -arch $arch"; done
  fi
fi
CC="${CC:-cc}"
CXX="${CXX:-c++}"
ARCH_FLAGS="${ARCH_FLAGS:-}"

sha256() { if command -v shasum >/dev/null; then shasum -a 256 "$@"; else sha256sum "$@"; fi; }

# Rebuild only when the sources, this script, the helper or the target changed.
stamp="$( { cat "$vendor/SHA256SUMS" scripts/build-optimizers.sh NativeApp/Helpers/*; cat "$vendor"/config/*/*; echo "$CC|$CXX|$ARCH_FLAGS|$ARCHS|$MIN_MACOS"; } | sha256 | cut -d' ' -f1)"
if [[ -f "$output/.stamp" && "$(cat "$output/.stamp")" == "$stamp" ]]; then
  echo "Optimizers are up to date."
  exit 0
fi

(cd "$vendor" && sha256 -c SHA256SUMS >/dev/null) || { echo "An archive in Vendor/Optimizers does not match SHA256SUMS." >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/open-tangerine-optimizers.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src" "$work/obj" "$work/bin" "$work/log"
for archive in "$vendor"/*.tar.gz "$vendor"/*.tar.xz "$vendor"/*.tgz; do
  name="$(basename "$archive")"; name="${name%.tgz}"; name="${name%.tar.*}"
  mkdir "$work/src/$name"
  tar -xf "$archive" -C "$work/src/$name" --strip-components 1
done
src="$work/src"
config="$vendor/config"

# compile GROUP "FLAGS" FILES...: objects land in $work/obj/GROUP.
compile() {
  local group="$1" flags="$2" file compiler object
  shift 2
  mkdir -p "$work/obj/$group"
  for file in "$@"; do
    case "$file" in *.c) compiler="$CC -std=gnu11" ;; *) compiler="$CXX -std=c++14" ;; esac
    object="$work/obj/$group/$(printf %s "${file#"$src"/}" | tr '/ ' '__').o"
    # shellcheck disable=SC2086
    $compiler $ARCH_FLAGS -O2 -w $flags -c "$file" -o "$object"
  done
}
# link TOOL LINKER "LIBS" GROUPS...
link() {
  local tool="$1" linker="$2" libs="$3" group objects=()
  shift 3
  for group in "$@"; do objects+=("$work/obj/$group"/*.o); done
  # shellcheck disable=SC2086
  $linker $ARCH_FLAGS "${objects[@]}" $libs -o "$work/bin/$tool"
}

png="$src/libpng-1.6.59"
jpeg="$src/mozjpeg-4.1.5"
png_flags="-I$png -DPNG_ARM_NEON_OPT=0 -DPNG_INTEL_SSE_OPT=0"
jpeg_flags="-I$config/mozjpeg -I$jpeg"

build_libpng() {
  cp "$png/scripts/pnglibconf.h.prebuilt" "$png/pnglibconf.h"
  local names="png pngerror pngget pngmem pngpread pngread pngrio pngrtran pngrutil pngset pngtrans pngwio pngwrite pngwtran pngwutil" name files=()
  for name in $names; do files+=("$png/$name.c"); done
  compile libpng "$png_flags" "${files[@]}"
}
build_libjpeg() {
  sed 's/@COPYRIGHT_YEAR@/1991-2023/' "$jpeg/jversion.h.in" > "$jpeg/jversion.h"
  local names="jcapimin jcapistd jccoefct jccolor jcdctmgr jchuff jcext jcicc jcinit jcmainct jcmarker jcmaster jcomapi jcparam jcphuff jcprepct jcsample jctrans jdapimin jdapistd jdatadst jdatasrc jdcoefct jdcolor jddctmgr jdhuff jdicc jdinput jdmainct jdmarker jdmaster jdmerge jdphuff jdpostct jdsample jdtrans jerror jfdctflt jfdctfst jfdctint jidctflt jidctfst jidctint jidctred jquant1 jquant2 jutils jmemmgr jmemnobs jaricom jcarith jdarith jsimd_none" name files=()
  for name in $names; do files+=("$jpeg/$name.c"); done
  compile libjpeg "$jpeg_flags" "${files[@]}"
}
build_jpegtran() {
  compile jpegtran "$jpeg_flags" "$jpeg"/{jpegtran,cdjpeg,rdswitch,transupp}.c
  link jpegtran "$CC" "-lm" jpegtran libjpeg
}
build_jpegoptim() {
  local dir="$src/jpegoptim-1.5.7"
  compile jpegoptim "$jpeg_flags -I$config/jpegoptim -I$dir -DHAVE_CONFIG_H" "$dir"/{jpegoptim,jpegdest,jpegsrc,jpegmarker,jpegmpf,misc,stripai}.c
  link jpegoptim "$CC" "-lm" jpegoptim libjpeg
}
build_guetzli() {
  local dir="$src/guetzli-1.0.1"
  compile guetzli "$png_flags -I$dir -I$dir/third_party/butteraugli" "$dir"/guetzli/*.cc "$dir/third_party/butteraugli/butteraugli/butteraugli.cc"
  link guetzli "$CXX" "-lz -lm" guetzli libpng
}
build_pngquant() {
  local dir="$src/pngquant-2.17.0" quant="$src/libimagequant-2.17.0"
  compile pngquant "$png_flags -I$dir -I$quant -DNDEBUG -DUSE_SSE=0 -fno-math-errno" \
    "$dir"/{pngquant,pngquant_opts,rwpng}.c "$quant"/{pam,mediancut,blur,mempool,kmeans,nearest,libimagequant}.c
  link pngquant "$CC" "-lz -lm" pngquant libpng
}
build_pngcrush() {
  # PNGCrush predates libpng making this read option a build setting; as a plain number it is ignored.
  compile pngcrush "$png_flags -I$src/pngcrush-1.8.13 -DPNG_IGNORE_ADLER32=8" "$src/pngcrush-1.8.13/pngcrush.c"
  link pngcrush "$CC" "-lz -lm" pngcrush libpng
}
build_zopflipng() {
  local dir="$src/zopfli-imageoptim-ba79a65/src" file files=()
  for file in "$dir"/zopfli/*.c; do
    [[ "$file" == */zopfli_bin.c ]] || files+=("$file")
  done
  compile zopflipng "-I$dir" "${files[@]}" "$dir"/zopflipng/{zopflipng_bin,zopflipng_lib}.cc "$dir"/zopflipng/lodepng/{lodepng,lodepng_util}.cpp
  link zopflipng "$CXX" "-lm" zopflipng
}
build_advpng() {
  local dir="$src/advancecomp-2.6"
  compile advpng "-I$config/advancecomp -I$dir -I$dir/lib -DHAVE_CONFIG_H -DUSE_ERROR_SILENT" \
    "$dir"/{repng,pngex,file,data,siglock,compress}.cc "$dir"/{snprintf,portable}.c "$dir"/lib/{fz,png,error,snstring}.c \
    "$dir"/7z/*.cc "$dir"/zopfli/*.c "$dir"/libdeflate/{arm,x86}/cpu_features.c \
    "$dir"/libdeflate/{adler32,crc32,deflate_compress,deflate_decompress,gzip_compress,gzip_decompress,utils,zlib_compress,zlib_decompress}.c
  link advpng "$CXX" "-lz -lm" advpng
}
build_gifsicle() {
  local dir="$src/gifsicle-1.100"
  compile gifsicle "-I$config/gifsicle -I$dir/include -I$dir/src -DHAVE_CONFIG_H" \
    "$dir"/src/{clp,fmalloc,giffunc,gifread,gifunopt,gifwrite,kcolor,merge,optimize,quantize,support,xform,gifsicle}.c
  link gifsicle "$CC" "-lm" gifsicle
}
# OxiPNG is written in Rust; use the authors' release binaries instead of requiring a Rust toolchain.
build_oxipng() {
  local arch slices=()
  for arch in $ARCHS; do
    slices+=("$src/oxipng-10.2.1-${arch/arm64/aarch64}-apple-darwin/oxipng")
  done
  xcrun lipo -create "${slices[@]}" -output "$work/bin/oxipng"
}
# SVGO is JavaScript. A small helper runs it in the system's JavaScriptCore, so Node.js is not needed.
build_svgo() {
  local arch slices=()
  for arch in $ARCHS; do
    xcrun swiftc -O -target "$arch-apple-macosx$MIN_MACOS" -module-cache-path "$work/modules-$arch" \
      NativeApp/Helpers/svgo.swift -o "$work/obj/svgo-$arch"
    slices+=("$work/obj/svgo-$arch")
  done
  xcrun lipo -create "${slices[@]}" -output "$work/bin/svgo"
}
svgo_script() {
  # JavaScriptCore evaluates scripts, not modules: expose the one export the helper needs.
  sed 's/^export{.*optimize,.*};*$/globalThis.svgoOptimize=optimize;/' "$src/svgo-4.1.0/dist/svgo.browser.js"
  cat NativeApp/Helpers/svgo-options.js
}

run_all() {
  local task pids=() names=() index failed=0
  for task in "$@"; do
    ( "build_$task" ) > "$work/log/$task" 2>&1 &
    pids+=($!); names+=("$task")
  done
  for index in "${!pids[@]}"; do
    if ! wait "${pids[$index]}"; then
      echo "Building ${names[$index]} failed:" >&2
      cat "$work/log/${names[$index]}" >&2
      failed=1
    fi
  done
  return $failed
}

echo "Building image optimizers…"
run_all libpng libjpeg
tools="jpegtran jpegoptim guetzli pngquant pngcrush zopflipng advpng gifsicle"
if (( on_mac )); then tools="$tools oxipng svgo"; fi
# shellcheck disable=SC2086
run_all $tools

svgo_script > "$work/bin/svgo.js"
grep -q '^globalThis.svgoOptimize=' "$work/bin/svgo.js" || { echo "Unexpected SVGO module layout." >&2; exit 1; }

rm -f "$output"/*
mv "$work"/bin/* "$output/"
mkdir -p "$output/licenses"
while read -r tool file; do
  cp "$src/$file" "$output/licenses/$tool.txt"
done <<'LICENSES'
advpng advancecomp-2.6/COPYING
gifsicle gifsicle-1.100/COPYING
guetzli guetzli-1.0.1/LICENSE
butteraugli guetzli-1.0.1/third_party/butteraugli/LICENSE
jpegoptim jpegoptim-1.5.7/LICENSE
libimagequant libimagequant-2.17.0/COPYRIGHT
libpng libpng-1.6.59/LICENSE
mozjpeg mozjpeg-4.1.5/LICENSE.md
mozjpeg-ijg mozjpeg-4.1.5/README.ijg
oxipng oxipng-10.2.1-aarch64-apple-darwin/LICENSE
pngcrush pngcrush-1.8.13/LICENSE
pngquant pngquant-2.17.0/COPYRIGHT
svgo svgo-4.1.0/LICENSE
zopfli zopfli-imageoptim-ba79a65/COPYING
LICENSES
echo "$stamp" > "$output/.stamp"
echo "Built $(cd "$output" && ls | grep -v -e licenses -e '\.js$' | tr '\n' ' ')"
