#!/usr/bin/env bash

build_image_kernels() {
  local kernel_dir=$1 os=$2 arch=$3 rust_target
  image_kernel_flags=()
  case "${HARBORLEAF_IMAGE_KERNELS:-go}" in
    go) return 0 ;;
    rust) ;;
    *) echo 'HARBORLEAF_IMAGE_KERNELS must be go or rust.' >&2; return 2 ;;
  esac
  case "$os-$arch" in
    darwin-arm64) rust_target=aarch64-apple-darwin ;;
    darwin-amd64) rust_target=x86_64-apple-darwin ;;
    linux-arm64) rust_target=aarch64-unknown-linux-gnu ;;
    linux-amd64) rust_target=x86_64-unknown-linux-gnu ;;
    windows-amd64) rust_target=x86_64-pc-windows-gnu ;;
    *) echo "Rust image kernels do not support $os/$arch." >&2; return 2 ;;
  esac
  local target_dir="$kernel_dir/.tools/harborleaf-image-kernels"
  CARGO_TARGET_DIR="$target_dir" "${HARBORLEAF_CARGO:-cargo}" build \
    --manifest-path "$kernel_dir/Engine/native/imagecompare/Cargo.toml" \
    --release --offline --locked --target "$rust_target"
  local archive="$target_dir/$rust_target/release/libharborleaf_image_kernels.a"
  local stamp link_dir
  stamp=$(cat "$archive" "$kernel_dir/Engine/internal/imagecompare/image_kernels.h" | shasum -a 256)
  link_dir="$target_dir/$rust_target/${stamp%% *}"
  mkdir -p "$link_dir"
  # Include the archive digest in cgo's flags. Go does not hash external libraries for its cache.
  if [[ ! -f "$link_dir/${archive##*/}" ]]; then
    ln "$archive" "$link_dir/${archive##*/}" || [[ -f "$link_dir/${archive##*/}" ]]
  fi
  if [[ "$link_dir" == *\"* ]]; then
    export CGO_LDFLAGS="${CGO_LDFLAGS:-} -L '$link_dir'"
  else
    export CGO_LDFLAGS="${CGO_LDFLAGS:-} -L \"$link_dir\""
  fi
  image_kernel_flags=(-tags harborleaf_rust)
}

copy_rust_image_kernel_notices() {
  if [[ "${HARBORLEAF_IMAGE_KERNELS:-go}" != rust ]]; then
    return 0
  fi
  local compiler_root notice_path
  compiler_root=$("${RUSTC:-rustc}" --print sysroot)
  notice_path="$1/rust-runtime"
  mkdir -p "$notice_path"
  install -m 644 "$compiler_root/share/doc/rust/COPYRIGHT-library.html" "$notice_path/"
  cp -R "$compiler_root/share/doc/rust/licenses" "$notice_path/"
}
