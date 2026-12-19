#!/usr/bin/env bash
# Action: mem_1CiBSrEA7kCo1p6HrqM4G8
# VP Chains からローカル常駐 club-field (#studio @ [::1]:7879) を操作する薄いラッパー。
# LaunchAgent・退避パス・ログの規約正本はすべて club-field の `field` CLI に一元化し、
# 退避済みバイナリがあればビルド待ちゼロで直接呼び、不在時のみ隣接 ../club-field から実行する。
set -euo pipefail

ACTION="${1:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
COMMON_GIT_DIR="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
MAIN_REPO_ROOT="${COMMON_GIT_DIR%/.git}"

SERVICE_LABEL="${CLUB_FIELD_SERVICE_LABEL:-club.chronista.field}"
SHORT_NAME="club-field${SERVICE_LABEL#club.chronista.field}"
SERVICE_HOME="${CLUB_FIELD_SERVICE_HOME:-$HOME}"
STAGED_BIN="${CLUB_FIELD_BIN:-$SERVICE_HOME/.local/share/$SHORT_NAME/bin/field}"

find_club_field_manifest() {
    if [ -n "${CLUB_FIELD_MANIFEST:-}" ]; then
        if [ -f "$CLUB_FIELD_MANIFEST" ]; then
            printf '%s\n' "$CLUB_FIELD_MANIFEST"
            return 0
        fi
        return 1
    fi
    for candidate in \
        "$REPO_ROOT/../club-field/Cargo.toml" \
        "${MAIN_REPO_ROOT:+$MAIN_REPO_ROOT/../club-field/Cargo.toml}" \
        "$HOME/repos/club-field/Cargo.toml"
    do
        if [ -n "$candidate" ] && [ -f "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

run_via_manifest_or_skip() {
    local subcmd="$1"
    shift
    if MANIFEST="$(find_club_field_manifest)"; then
        REL_BIN="$(dirname "$MANIFEST")/target/release/field"
        cargo build --quiet --release --manifest-path "$MANIFEST" --bin field
        exec "$REL_BIN" "$subcmd" "$@"
    fi
    return 1
}

case "$ACTION" in
    up)
        if [ -x "$STAGED_BIN" ]; then
            exec "$STAGED_BIN" up -d
        fi
        run_via_manifest_or_skip up -d || {
            echo "✗ club-field が見つかりません ($STAGED_BIN または ../club-field/Cargo.toml)" >&2
            exit 1
        }
        ;;
    ps)
        if [ -x "$STAGED_BIN" ]; then
            exec "$STAGED_BIN" ps
        fi
        run_via_manifest_or_skip ps || echo "field #studio: stopped (not staged yet — run 'field:up' to start)"
        ;;
    down)
        if [ -x "$STAGED_BIN" ]; then
            exec "$STAGED_BIN" down
        fi
        run_via_manifest_or_skip down || echo "field #studio: already stopped (not staged)"
        ;;
    remove)
        if [ -x "$STAGED_BIN" ]; then
            exec "$STAGED_BIN" remove
        fi
        run_via_manifest_or_skip remove || echo "field #studio: nothing to remove (not staged)"
        ;;
    *)
        echo "usage: $0 <up|ps|down|remove>" >&2
        exit 2
        ;;
esac
