//! ashdb CLI — the closed loop: put/get/del/scan/stats/gc/bench over a
//! directory, safe to run from many processes concurrently.

use std::process::ExitCode;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use ashdb::{Database, WriteBatch};

const USAGE: &str = "\
ashdb — crash-first embedded KV store

USAGE:
  ashdb -d <DIR> <COMMAND> [ARGS]      (or env ASHDB_DIR)

COMMANDS:
  version                               print the build commit (gate provenance)
  put <KEY> <VALUE> [--ts MS] [--hex]   VALUE '-' reads raw bytes from stdin
  get <KEY> [--hex] [--raw]             --raw writes exact value bytes to stdout
  del <KEY> [--hex]
  scan [--from K] [--to K] [--since MS] [--until MS] [--limit N] [--hex]
                                        key range [from, to), ts range [since, until)
  stats
  compact                               merge all runs into one, drop tombstones
  gc [--grace-seconds N] [--keep N]        defaults: 3600s grace, keep 2 versions
  bench [--n N] [--batch B] [--value-size S]

  --hex: KEY/VALUE args are hex-encoded (for arbitrary bytes)
";

fn main() -> ExitCode {
    match run() {
        Ok(code) => code,
        Err(e) => {
            eprintln!("error: {e}");
            ExitCode::from(1)
        }
    }
}

/// Write a line to stdout, exiting quietly on a broken pipe (F34). Rust sets
/// SIGPIPE to SIG_IGN before main, so `out!` PANICS with a backtrace when
/// a downstream `| head` closes the pipe; `forbid(unsafe_code)` rules out
/// resetting the handler, so every line goes through here instead. Only
/// usable inside a `-> Result<_, String>` fn (it may early-return an error).
macro_rules! out {
    ($($arg:tt)*) => {{
        use std::io::Write;
        if let Err(error) = writeln!(std::io::stdout(), $($arg)*) {
            if error.kind() == std::io::ErrorKind::BrokenPipe {
                std::process::exit(0);
            }
            return Err(error.to_string());
        }
    }};
}

/// Write raw text (no trailing newline) with the same broken-pipe discipline.
fn print_str(text: &str) -> Result<(), String> {
    use std::io::Write;
    if let Err(error) = std::io::stdout().write_all(text.as_bytes()) {
        if error.kind() == std::io::ErrorKind::BrokenPipe {
            std::process::exit(0);
        }
        return Err(error.to_string());
    }
    Ok(())
}

struct Args {
    positional: Vec<String>,
    flags: Vec<(String, Option<String>)>,
}

impl Args {
    fn has(&self, name: &str) -> bool {
        self.flags.iter().any(|(n, _)| n == name)
    }
    fn value(&self, name: &str) -> Option<&str> {
        self.flags
            .iter()
            .find(|(n, _)| n == name)
            .and_then(|(_, v)| v.as_deref())
    }
    fn u64_flag(&self, name: &str) -> Result<Option<u64>, String> {
        match self.value(name) {
            None => {
                if self.has(name) {
                    Err(format!("--{name} requires a value"))
                } else {
                    Ok(None)
                }
            }
            Some(v) => v
                .parse::<u64>()
                .map(Some)
                .map_err(|_| format!("--{name} expects an integer, got '{v}'")),
        }
    }
}

const VALUE_FLAGS: &[&str] = &[
    "ts",
    "from",
    "to",
    "since",
    "until",
    "limit",
    "n",
    "batch",
    "value-size",
    "d",
    "directory",
    "grace-seconds",
    "keep",
];

/// Valueless flags. Any `--name` not in VALUE_FLAGS or here is a typo and is
/// rejected — a misspelled flag on `gc` (the one command that deletes data)
/// otherwise fell through to a valueless boolean and ran with destructive
/// defaults (F36).
const BOOLEAN_FLAGS: &[&str] = &["hex", "raw"];

fn parse_args(argv: &[String]) -> Result<(Option<String>, Args), String> {
    let mut directory = std::env::var("ASHDB_DIR").ok();
    let mut positional = Vec::new();
    let mut flags = Vec::new();
    let mut i = 0;
    while i < argv.len() {
        let a = &argv[i];
        let name = a
            .strip_prefix("--")
            .or_else(|| a.strip_prefix('-').filter(|s| s.len() == 1));
        match name {
            Some(name) => {
                let takes_value = VALUE_FLAGS.contains(&name);
                if !takes_value && !BOOLEAN_FLAGS.contains(&name) {
                    return Err(format!("unknown flag --{name}"));
                }
                let value = if takes_value {
                    i += 1;
                    Some(
                        argv.get(i)
                            .ok_or_else(|| format!("--{name} requires a value"))?
                            .clone(),
                    )
                } else {
                    None
                };
                if name == "d" || name == "directory" {
                    directory = value;
                } else {
                    flags.push((name.to_string(), value));
                }
            }
            None => positional.push(a.clone()),
        }
        i += 1;
    }
    Ok((directory, Args { positional, flags }))
}

fn parse_bytes(s: &str, hex: bool) -> Result<Vec<u8>, String> {
    if !hex {
        return Ok(s.as_bytes().to_vec());
    }
    let s = s.strip_prefix("0x").unwrap_or(s);
    if !s.is_ascii() {
        // Byte-offset slicing below would panic inside a multi-byte char.
        return Err("hex string contains non-ASCII characters".into());
    }
    if s.len() % 2 != 0 {
        return Err("hex string has odd length".into());
    }
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).map_err(|_| "bad hex digit".to_string()))
        .collect()
}

/// Preview a value for terminal output: inline/small values render as
/// text/hex; large external values show a placeholder (use --raw to
/// stream the bytes).
fn render_value(value: &ashdb::Value) -> String {
    const PREVIEW_LIMIT: u64 = 1 << 20;
    if value.len() > PREVIEW_LIMIT {
        return format!("<external value, {} bytes>", value.len());
    }
    match value.to_vec() {
        Ok(bytes) => render(&bytes),
        Err(e) => format!("<unreadable value: {e}>"),
    }
}

fn render(bytes: &[u8]) -> String {
    match std::str::from_utf8(bytes) {
        Ok(s) if !s.is_empty() && s.chars().all(|c| !c.is_control()) => s.to_string(),
        _ => format!(
            "0x{}",
            bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
        ),
    }
}

fn now_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn run() -> Result<ExitCode, String> {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    if argv.is_empty() {
        print_str(USAGE)?;
        return Ok(ExitCode::from(2));
    }
    let (directory, args) = parse_args(&argv)?;
    let Some(cmd) = args.positional.first().map(String::as_str) else {
        print_str(USAGE)?;
        return Ok(ExitCode::from(2));
    };
    if cmd == "version" {
        // Gate provenance (R3): container harnesses assert the running
        // binary was built from the current HEAD, so a stale volume binary
        // can never green-light a storm or GB validation again.
        out!(
            "ashdb {}",
            option_env!("ASHDB_BUILD_COMMIT").unwrap_or("unknown")
        );
        return Ok(ExitCode::SUCCESS);
    }
    let directory = directory.ok_or("no directory: pass -d <DIR> or set ASHDB_DIR")?;
    let database = Database::open(&directory).map_err(|e| e.to_string())?;
    let hex = args.has("hex");
    let rest = &args.positional[1..];

    match cmd {
        "put" => {
            let [key, value] = rest else {
                return Err("usage: put <KEY> <VALUE> [--ts MS] [--hex]".into());
            };
            let key = parse_bytes(key, hex)?;
            let ts = args.u64_flag("ts")?.unwrap_or_else(now_millis);
            let mut b = WriteBatch::new();
            if value == "-" {
                // Stream stdin straight into a staging vlog instead of
                // buffering the whole value in memory — the CLI's only large
                // ingestion path, and exactly what stage_value exists for
                // (F14: read_to_end here defeated the streaming substrate).
                let staged = database
                    .stage_value(&mut std::io::stdin().lock())
                    .map_err(|e| e.to_string())?;
                b.put_staged(key, staged, ts);
            } else {
                b.put(key, parse_bytes(value, hex)?, ts);
            }
            let v = database.commit(&b).map_err(|e| e.to_string())?;
            out!("committed version {v}");
        }
        "del" => {
            let [key] = rest else {
                return Err("usage: del <KEY> [--hex]".into());
            };
            let mut b = WriteBatch::new();
            b.delete(parse_bytes(key, hex)?);
            let v = database.commit(&b).map_err(|e| e.to_string())?;
            out!("committed version {v}");
        }
        "get" => {
            let [key] = rest else {
                return Err("usage: get <KEY> [--hex] [--raw]".into());
            };
            let key = parse_bytes(key, hex)?;
            match database.get(&key).map_err(|e| e.to_string())? {
                Some(record) => {
                    if args.has("raw") {
                        // Same broken-pipe discipline as out!/print_str (F34):
                        // `get --raw | head` must exit 0 quietly, not print a
                        // "Broken pipe" error and fail the pipeline. This is
                        // the path that most needs it — streaming a large
                        // external value to a downstream consumer.
                        let mut stdout = std::io::stdout();
                        if let Err(error) = std::io::copy(&mut record.value.reader(), &mut stdout) {
                            if error.kind() == std::io::ErrorKind::BrokenPipe {
                                std::process::exit(0);
                            }
                            return Err(error.to_string());
                        }
                    } else {
                        out!("{}\t{}", render_value(&record.value), record.ts);
                    }
                }
                None => {
                    eprintln!("(not found)");
                    return Ok(ExitCode::from(3));
                }
            }
        }
        "scan" => {
            let from = args
                .value("from")
                .map(|s| parse_bytes(s, hex))
                .transpose()?;
            let to = args.value("to").map(|s| parse_bytes(s, hex)).transpose()?;
            let since = args.u64_flag("since")?;
            let until = args.u64_flag("until")?;
            let limit = args.u64_flag("limit")?.unwrap_or(u64::MAX);
            let snapshot = database.snapshot().map_err(|e| e.to_string())?;
            let Some(snapshot) = snapshot else {
                return Ok(ExitCode::SUCCESS); // empty database
            };
            let mut shown = 0u64;
            for record in snapshot.range(from.as_deref(), to.as_deref()) {
                let record = record.map_err(|e| e.to_string())?;
                if since.is_some_and(|s| record.ts < s) || until.is_some_and(|u| record.ts >= u) {
                    continue;
                }
                if shown >= limit {
                    break;
                }
                out!(
                    "{}\t{}\t{}",
                    render(&record.key),
                    render_value(&record.value),
                    record.ts
                );
                shown += 1;
            }
        }
        "stats" => match database.snapshot().map_err(|e| e.to_string())? {
            Some(snapshot) => {
                out!("version:  {}", snapshot.version);
                out!("manifest: {}", snapshot.path.display());
                out!("runs:     {}", snapshot.runs());
                out!("bytes:    {}", snapshot.total_bytes());
                out!(
                    "raw_recs: {} (incl. tombstones/shadowed)",
                    snapshot.raw_record_count()
                );
                out!("blocks:   {}", snapshot.block_count());
                if let (Some(mn), Some(mx)) = (snapshot.min_key(), snapshot.max_key()) {
                    out!("min_key:  {} (raw bound, may be tombstoned)", render(&mn));
                    out!("max_key:  {} (raw bound, may be tombstoned)", render(&mx));
                }
                for p in snapshot.run_paths(database.directory()) {
                    out!("  run: {}", p.display());
                }
            }
            None => out!("(empty database)"),
        },
        "compact" => {
            let v = database.compact().map_err(|e| e.to_string())?;
            out!("compacted, version {v}");
        }
        "gc" => {
            let mut options = ashdb::Options::default();
            if let Some(secs) = args.u64_flag("grace-seconds")? {
                options.garbage_collection_grace = std::time::Duration::from_secs(secs);
            }
            if let Some(keep) = args.u64_flag("keep")? {
                options.keep_versions = keep.max(1) as usize;
            }
            let database =
                ashdb::Database::open_with(&directory, options).map_err(|e| e.to_string())?;
            let r = database.garbage_collect().map_err(|e| e.to_string())?;
            out!(
                "gc: removed {} old versions, {} invalid files, {} segments, {} tmp files; latest = {:?}{}",
                r.removed_old_versions,
                r.removed_invalid,
                r.removed_segments,
                r.removed_tmp,
                r.latest,
                if r.segment_pass_skipped {
                    " [segment collection SKIPPED: unresolved invalid version files]"
                } else {
                    ""
                }
            );
        }
        "bench" => {
            let n = args.u64_flag("n")?.unwrap_or(5000);
            let batch_size = args.u64_flag("batch")?.unwrap_or(500).max(1);
            let value_size = args.u64_flag("value-size")?.unwrap_or(64) as usize;
            let ts = now_millis();
            let start = Instant::now();
            let mut committed = 0u64;
            let mut version = 0;
            // Deterministic LCG so runs are reproducible; keys land shuffled.
            let mut x: u64 = 0x243F6A8885A308D3;
            while committed < n {
                let mut b = WriteBatch::new();
                for _ in 0..batch_size.min(n - committed) {
                    x = x
                        .wrapping_mul(6364136223846793005)
                        .wrapping_add(1442695040888963407);
                    let key = format!("key{:016x}", x);
                    let value = vec![b'v'; value_size];
                    b.put(key.into_bytes(), value, ts);
                    committed += 1;
                }
                version = database.commit(&b).map_err(|e| e.to_string())?;
            }
            let elapsed = start.elapsed();
            out!(
                "bench: {n} records in {} commits, {:.3}s total ({:.1} ms/commit), final version {version}",
                n.div_ceil(batch_size),
                elapsed.as_secs_f64(),
                elapsed.as_secs_f64() * 1000.0 / n.div_ceil(batch_size) as f64,
            );
        }
        other => return Err(format!("unknown command '{other}'\n{USAGE}")),
    }
    Ok(ExitCode::SUCCESS)
}
