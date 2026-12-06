//! `trove-migrate` CLI — Standalone Eagle `.library` / In-Place / `.eaglepack` / `.trovepack` → `.trovelib` converter.

use std::process::ExitCode;
use trove_migrate::run_migrate_cli;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let out = run_migrate_cli(&args, "trove-migrate");
    if !out.stdout.is_empty() {
        println!("{}", out.stdout);
    }
    if !out.stderr.is_empty() {
        eprintln!("{}", out.stderr);
    }
    ExitCode::from(out.exit_code)
}
