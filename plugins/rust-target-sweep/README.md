# rust-target-sweep

A `SessionStart` hook that keeps a Rust project's `target/` from growing without bound. In the background, it:

1. deletes rustc incremental session folders (`target/**/incremental/<crate>/s-*`) untouched for a day, which `cargo sweep` ignores, then crate folders those leave empty;
2. runs `cargo sweep --maxsize 25GB` when [`cargo-sweep`](https://github.com/holmgr/cargo-sweep) is installed.

It runs only where the project has `Cargo.toml` and `target/`. It skips a project that ships its own `.claude/hooks/target-sweep.sh`. It runs one sweep at a time per project, and never delays the session.

| Variable | Default | |
|---|---|---|
| `RUST_TARGET_SWEEP_STALE_DAYS` | `1` | age at which an incremental session is deleted |
| `RUST_TARGET_SWEEP_MAXSIZE` | `25GB` | `cargo sweep --maxsize` |

```
/plugin install rust-target-sweep@claude-kit
```
