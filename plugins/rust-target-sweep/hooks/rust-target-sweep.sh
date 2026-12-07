#!/usr/bin/env bash
# SessionStart: cap target/ for any Rust project. Deletes rustc
# incremental session dirs (target/**/incremental/<crate>/s-*) untouched for
# STALE_DAYS (cargo sweep ignores incremental/), then emptied crate dirs, then
# cargo sweep --maxsize. One sweep at a time per project (mkdir lock; macOS has
# no flock). Skips projects that ship their own .claude/hooks/target-sweep.sh.
# `--sync` runs in the foreground. RUST_TARGET_SWEEP_STALE_DAYS and
# RUST_TARGET_SWEEP_MAXSIZE override the defaults below.
STALE_DAYS=${RUST_TARGET_SWEEP_STALE_DAYS:-1}
MAXSIZE=${RUST_TARGET_SWEEP_MAXSIZE:-25GB}

dir=${CLAUDE_PROJECT_DIR:-$(pwd)}
[[ -f $dir/Cargo.toml && -d $dir/target && ! -e $dir/.claude/hooks/target-sweep.sh ]] || exit 0
lock="$dir/target/.rust-target-sweep.lock"

sweep() {
  # A lock left by a killed sweep goes stale after an hour.
  find "$lock" -maxdepth 0 -type d -mmin +60 -exec rmdir {} \; 2>/dev/null
  mkdir "$lock" 2>/dev/null || return 0
  trap 'rmdir "$lock" 2>/dev/null' EXIT
  local inc old d
  while IFS= read -r inc; do
    # Crate dirs untouched for STALE_DAYS, listed before their sessions go (deleting
    # one bumps the dir's mtime); rmdir drops only those left empty, never a crate
    # dir rustc just created.
    old=$(find "$inc" -mindepth 1 -maxdepth 1 -type d -mmin +$((STALE_DAYS * 1440)) 2>/dev/null)
    find "$inc" -mindepth 2 -maxdepth 2 -name 's-*' -mmin +$((STALE_DAYS * 1440)) -exec rm -rf {} + 2>/dev/null
    [[ -n $old ]] && while IFS= read -r d; do rmdir "$d" 2>/dev/null; done <<<"$old"
  done < <(find "$dir/target" -mindepth 2 -maxdepth 3 -type d -name incremental -prune -print 2>/dev/null)
  if command -v cargo-sweep >/dev/null; then
    touch "$lock" # keep a long sweep's lock from looking stale
    cargo sweep --maxsize "$MAXSIZE" "$dir" >/dev/null 2>&1
  fi
  return 0
}

if [[ ${1:-} == --sync ]]; then
  sweep
  exit 0
fi
sweep </dev/null >/dev/null 2>&1 &
disown
exit 0
