#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

MAIN_UPSTREAM_REF="${MAIN_UPSTREAM_REF:-upstream/main}"
CONCORD_BRANCH="${CONCORD_BRANCH:-flclash-concord}"
CONCORD_BASE_TAG="${CONCORD_BASE_TAG:-flclash-base}"
CONCORD_TARGET_REF="${CONCORD_TARGET_REF:-upstream/main}"
TARGET_CONCORD="${TARGET_CONCORD:-}"
REBASE_MAIN="${REBASE_MAIN:-1}"
REBASE_CONCORD="${REBASE_CONCORD:-1}"
FULL_CORE="${FULL_CORE:-1}"
FULL_DART="${FULL_DART:-0}"
DART_ONLY="${DART_ONLY:-0}"
SKIP_TESTS="${SKIP_TESTS:-0}"
ALLOW_DOWNGRADE="${ALLOW_DOWNGRADE:-0}"

step() { printf '\n=== %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if ! command -v flutter >/dev/null 2>&1; then
  for candidate in \
    "${FLUTTER_BIN:-}" \
    "${FLUTTER_ROOT:+$FLUTTER_ROOT/bin}" \
    "$root/../flutter/bin" \
    "$HOME/flutter/bin"; do
    if [ -n "$candidate" ] && [ -x "$candidate/flutter" ]; then
      export PATH="$candidate:$PATH"
      break
    fi
  done
fi
command -v flutter >/dev/null 2>&1 || \
  die "flutter not found; add it to PATH or set FLUTTER_BIN"
command -v dart >/dev/null 2>&1 || \
  die "dart not found; add it to PATH or set FLUTTER_BIN"

step "checking worktree"
if ! git diff --quiet || ! git diff --cached --quiet; then
  git status --short >&2
  die "the main repository has uncommitted changes; commit or stash them first"
fi
if [ -n "$(git -C concord status --porcelain)" ]; then
  git -C concord status --short >&2
  die "concord has uncommitted changes; commit or stash them first"
fi

git_dir="$(git -C concord rev-parse --absolute-git-dir)"
if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
  die "a rebase is in progress in concord/; finish it with 'git -C concord rebase --continue' and rerun with REBASE_CONCORD=0"
fi

step "fetching upstream"
git fetch upstream --tags --prune
for remote in origin upstream; do
  if git -C concord remote get-url "$remote" >/dev/null 2>&1; then
    git -C concord fetch "$remote" --tags --prune
  fi
done

if [ "$REBASE_MAIN" = 1 ]; then
  step "rebasing $(git branch --show-current) onto $MAIN_UPSTREAM_REF"
  if ! git rebase "$MAIN_UPSTREAM_REF"; then
    cat >&2 <<'MSG'
main rebase stopped.
Resolve conflicts (for the concord gitlink any side is fine; this script will
replace it after rebasing concord), then run:
  git add <files>
  git rebase --continue
and rerun this script.
MSG
    exit 1
  fi
fi

if [ -z "$TARGET_CONCORD" ]; then
  if [ -n "$CONCORD_TARGET_REF" ]; then
    TARGET_CONCORD="$(git -C concord rev-parse --verify "${CONCORD_TARGET_REF}^{commit}")"
  else
    TARGET_CONCORD="$(git ls-tree "$MAIN_UPSTREAM_REF" -- concord | awk '{print $3}')"
  fi
fi
[ -n "$TARGET_CONCORD" ] || die "cannot resolve the target concord commit"
git -C concord cat-file -e "${TARGET_CONCORD}^{commit}" 2>/dev/null || \
  die "concord commit $TARGET_CONCORD is not available locally; fetch it in concord/ or set TARGET_CONCORD"
echo "target concord: $TARGET_CONCORD"

if [ "$REBASE_CONCORD" = 1 ]; then
  step "rebasing concord branch $CONCORD_BRANCH onto $TARGET_CONCORD"
  git -C concord rev-parse --verify --quiet "$CONCORD_BRANCH" >/dev/null || \
    die "concord branch $CONCORD_BRANCH does not exist"
  if git -C concord rev-parse --verify --quiet "refs/tags/$CONCORD_BASE_TAG" >/dev/null; then
    old_base="$(git -C concord rev-parse "$CONCORD_BASE_TAG")"
  else
    old_base="$(git -C concord merge-base "$CONCORD_BRANCH" "$TARGET_CONCORD")"
  fi
  if [ "$old_base" != "$TARGET_CONCORD" ]; then
    if git -C concord merge-base --is-ancestor "$TARGET_CONCORD" "$old_base"; then
      if [ "$ALLOW_DOWNGRADE" != 1 ]; then
        die "target $TARGET_CONCORD is older than the current base $old_base; refusing to rebase backwards (set ALLOW_DOWNGRADE=1 to force it, or set TARGET_CONCORD/CONCORD_TARGET_REF to a newer commit)"
      fi
      echo "warning: $TARGET_CONCORD is older than $old_base; continuing because ALLOW_DOWNGRADE=1" >&2
    fi
    backup_tag="backup/$CONCORD_BRANCH-$(date +%Y%m%d-%H%M%S)"
    git -C concord tag "$backup_tag" "$CONCORD_BRANCH"
    echo "backup tag: $backup_tag (old base: $old_base)"
    if ! git -C concord rebase --onto "$TARGET_CONCORD" "$old_base" "$CONCORD_BRANCH"; then
      cat >&2 <<'MSG'
concord rebase stopped.
Resolve conflicts under concord/, then run:
  git -C concord add <files>
  git -C concord rebase --continue
  REBASE_MAIN=0 REBASE_CONCORD=0 tool/rebase_concord.sh
Or discard the rebase with:
  git -C concord rebase --abort
MSG
      exit 1
    fi
  fi
  git -C concord tag -f "$CONCORD_BASE_TAG" "$TARGET_CONCORD"
fi

step "updating the submodule pointer"
git add concord
git -C concord log -1 --oneline

if [ "$DART_ONLY" = 1 ]; then
  export CARGO_FLCLASH_SKIP_CORE=1
  export CARGO_FLCLASH_SKIP_BRIDGE=1
  echo "DART_ONLY=1: skipping the native build hooks"
fi

step "regenerating Flutter files"
flutter pub get
dart run tool/generate_concord_tiers.dart
flutter gen-l10n
dart run build_runner build --delete-conflicting-outputs
if [ "${UPDATE_GOLDENS:-0}" = 1 ]; then
  UPDATE_STATE_SAMPLES=1 cargo test --manifest-path services/host/Cargo.toml \
    what_every_setting_sends_is_what_the_core_is_checked_with
fi
dart format lib test tool plugins

if [ "$SKIP_TESTS" != 1 ]; then
  step "running cargo checks and tests"
  (
    cd concord
    cargo fmt --all -- --check
    cargo test -p concord-compose
    cargo test -p xtask
  )
  cargo fmt --manifest-path services/host/Cargo.toml -- --check
  cargo check --manifest-path services/host/Cargo.toml
  if [ "${FULL_RUST:-0}" = 1 ]; then
    make rust-check
  fi
  if [ "$FULL_CORE" = 1 ]; then
    make core-check
    make core-test
    make core-sent-config
  fi

  step "running Flutter checks and tests"
  dart format --output=none --set-exit-if-changed lib test tool plugins
  flutter analyze --no-fatal-infos
  flutter test test/common/yaml_quote_test.dart
  flutter test test/manager/record_feed_logs_test.dart
  dart run tool/test.dart \
    test/features/clash_schema_test.dart \
    test/core/api \
    test/models \
    test/tool
  if [ "$FULL_DART" = 1 ]; then
    dart run tool/test.dart
  fi
fi

step "done"
git status --short
