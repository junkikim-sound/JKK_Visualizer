#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p bin test/out
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT

build_slice() {
    target=$1
    clang++ -target "$target" -O2 -std=c++17 -fvisibility=hidden \
        -c src/jkk_visualizer.cpp -o "$build_dir/jkk_visualizer.o"
    clang++ -target "$target" -O2 -std=c++17 -ObjC++ -fobjc-arc -fvisibility=hidden \
        -c src/jkk_vis_mac.mm -o "$build_dir/jkk_vis_mac.o"
    clang++ -target "$target" -O2 -std=c++17 -dynamiclib \
        "$build_dir/jkk_visualizer.o" "$build_dir/jkk_vis_mac.o" \
        -framework Cocoa -framework QuartzCore -framework CoreVideo -framework CoreText \
        -o "$build_dir/$target.dylib"
}

build_slice x86_64-apple-macos10.13
build_slice arm64-apple-macos11
plugin=bin/reaper_jkk_visualizer.dylib
lipo -create -output "$plugin" "$build_dir/x86_64-apple-macos10.13.dylib" "$build_dir/arm64-apple-macos11.dylib"
codesign --force --sign - "$plugin"
lipo "$plugin" -verify_arch x86_64 arm64
codesign --verify "$plugin"

clang++ -O2 -std=c++17 -Wall -Wextra -Werror test/test_vis_core.cpp -o test/out/test_vis_core
test/out/test_vis_core
echo "Built and verified $plugin"
