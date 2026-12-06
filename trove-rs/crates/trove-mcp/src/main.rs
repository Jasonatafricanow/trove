//! Standalone CLI entrypoint for `trove-mcp`.
//! All MCP 2.0 server logic lives in `trove_mcp` (`lib.rs`) so `TroveNative.app --mcp`,
//! `trove mcp`, and standalone `trove-mcp` execute the exact same engine with zero duplication.

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let code = trove_mcp::run_mcp_stdio_from_args(&args);
    if code != 0 {
        std::process::exit(code);
    }
}
