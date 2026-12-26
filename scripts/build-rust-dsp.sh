#!/bin/bash
# Lady Red の Rust 核（ladyland/rust-dsp/）を liblady_red_dsp.a にする。
# SwiftPM は Package.swift から cargo を呼べないので、`swift build` / `swift test` の前に 1 回回す
# （test-matrix.sh / build-app.sh / test-roto-midistage.sh は自分で呼ぶ）。
#
#   scripts/build-rust-dsp.sh          # .a を作る（変更が無ければ一瞬）
#   scripts/build-rust-dsp.sh --test   # .a を作り、cargo test も回す
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE="$REPO_ROOT/ladyland/rust-dsp"
LIB="$CRATE/target/release/liblady_red_dsp.a"
SHIM="$REPO_ROOT/ladyland/Sources/BuiltinDSP/LLRedShim.mm"

# CI の runner も Finder 起動の VP も対話シェルの PATH を持たない
CARGO=""
for candidate in "$(command -v cargo || true)" "$HOME/.cargo/bin/cargo" /opt/homebrew/bin/cargo \
    "$HOME/.local/share/mise/shims/cargo"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then CARGO="$candidate"; break; fi
done
[ -n "$CARGO" ] || { echo "cargo が見つかりません（rustup / mise で Rust を入れてください）" >&2; exit 1; }

# Package.swift の platforms と揃える。出力先は CARGO_TARGET_DIR に左右されない
export MACOSX_DEPLOYMENT_TARGET=15.0
"$CARGO" build --manifest-path "$CRATE/Cargo.toml" --target-dir "$CRATE/target" --release
test -f "$LIB" || { echo "静的ライブラリがありません: $LIB" >&2; exit 1; }
if [ "${1:-}" = "--test" ]; then
    "$CARGO" test --manifest-path "$CRATE/Cargo.toml" --target-dir "$CRATE/target"
fi

# SwiftPM は -l で繋いだ .a の更新に気づかず、古い核のままリンク済みの実行ファイルを使い続ける。
# シムの時刻だけ進めて、リンクし直させる（中身は変えない）
if [ "$LIB" -nt "$SHIM" ]; then touch "$SHIM"; fi
