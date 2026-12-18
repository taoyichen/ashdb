//! chronicle — content-addressed version control built on ashdb, and the
//! database's first production application: it stores this repository's own
//! history. Every operation exercises the database for real — transactional
//! commits (tree + commit record + ref in one OCC batch), range scans (log),
//! and large values (whole-file blobs the engine externalizes to its vlog
//! substrate — chronicle itself is a pure semantic layer, DESIGN.md §10g).

mod fsops;
mod repository;
mod sha256;

use std::collections::BTreeSet;
use std::path::Path;
use std::process::ExitCode;
use std::time::{SystemTime, UNIX_EPOCH};

use ashdb::Database;
use repository::{DiffLine, DynError};

const USAGE: &str = "\
chronicle — content-addressed version control on ashdb

USAGE:
  chronicle -d <DB_DIR> <COMMAND> [ARGS]      (or env CHRONICLE_DIR)

COMMANDS:
  snapshot <PATH> [-m MSG] [--timestamp MS] [--exclude NAME]...
                                commit the directory tree as a new version
  log                           list commits, newest first
  show <SEQ|latest>             commit details
  diff <SEQ|latest> <SEQ|latest>  changed paths between two commits
  restore <SEQ|latest> <OUT_DIR>  materialize a commit into a directory
  verify                        re-hash every blob of every commit

Default excludes: .git .chronicle target tmp node_modules
";

fn main() -> ExitCode {
    match run() {
        Ok(code) => code,
        Err(error) => {
            eprintln!("error: {error}");
            ExitCode::from(1)
        }
    }
}

fn now_milliseconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0)
}

fn format_timestamp(milliseconds: u64) -> String {
    // Days-from-civil inverse (Howard Hinnant's algorithm), UTC.
    let seconds = milliseconds / 1000;
    let days = (seconds / 86_400) as i64;
    let secs_of_day = seconds % 86_400;
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let day_of_era = z.rem_euclid(146_097);
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let year = year_of_era + era * 400;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_prime = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_prime + 2) / 5 + 1;
    let month = if month_prime < 10 {
        month_prime + 3
    } else {
        month_prime - 9
    };
    let year = if month <= 2 { year + 1 } else { year };
    format!(
        "{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02} UTC",
        secs_of_day / 3600,
        (secs_of_day % 3600) / 60,
        secs_of_day % 60
    )
}

fn short_hex(hash: &[u8; 32]) -> String {
    sha256::to_hex(hash)[..12].to_string()
}

fn run() -> Result<ExitCode, DynError> {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    if arguments.is_empty() {
        print!("{USAGE}");
        return Ok(ExitCode::from(2));
    }

    let mut database_directory = std::env::var("CHRONICLE_DIR").ok();
    let mut positional: Vec<String> = Vec::new();
    let mut message = String::new();
    let mut timestamp = None;
    let mut excludes: BTreeSet<String> = [".git", ".chronicle", "target", "tmp", "node_modules"]
        .into_iter()
        .map(String::from)
        .collect();

    let mut index = 0;
    while index < arguments.len() {
        match arguments[index].as_str() {
            "-d" | "--database" => {
                index += 1;
                database_directory =
                    Some(arguments.get(index).ok_or("-d requires a value")?.clone());
            }
            "-m" | "--message" => {
                index += 1;
                message = arguments.get(index).ok_or("-m requires a value")?.clone();
            }
            "--timestamp" => {
                index += 1;
                timestamp = Some(
                    arguments
                        .get(index)
                        .ok_or("--timestamp requires a value")?
                        .parse::<u64>()?,
                );
            }
            "--exclude" => {
                index += 1;
                excludes.insert(
                    arguments
                        .get(index)
                        .ok_or("--exclude requires a value")?
                        .clone(),
                );
            }
            other => positional.push(other.to_string()),
        }
        index += 1;
    }

    let Some(command) = positional.first().map(String::as_str) else {
        print!("{USAGE}");
        return Ok(ExitCode::from(2));
    };
    let database_directory =
        database_directory.ok_or("no database: pass -d <DB_DIR> or set CHRONICLE_DIR")?;
    // Chronicle's workload is 1MB content chunks and prefix scans — larger
    // blocks cost little read amplification here and quarter the block-index
    // memory, which is what keeps a multi-GB repository inside the 16MB pod
    // budget (DESIGN.md §4c: block size trades index residency vs point-get
    // read amplification).
    let database = Database::open_with(
        &database_directory,
        ashdb::Options {
            block_target_bytes: 256 << 10,
            ..ashdb::Options::default()
        },
    )?;
    let rest = &positional[1..];

    match command {
        "snapshot" => {
            let [path] = rest else {
                return Err("usage: snapshot <PATH> [-m MSG]".into());
            };
            let outcome = repository::snapshot_directory(
                &database,
                Path::new(path),
                &message,
                timestamp.unwrap_or_else(now_milliseconds),
                &excludes,
            )?;
            println!(
                "committed #{}: {} files, {} bytes, {} new blobs{}",
                outcome.sequence,
                outcome.file_count,
                outcome.total_bytes,
                outcome.new_blob_count,
                if outcome.unchanged {
                    " (tree unchanged)"
                } else {
                    ""
                }
            );
        }
        "log" => {
            repository::for_each_commit_newest_first(&database, |commit| {
                println!(
                    "#{:<5} {}  tree {}  {}",
                    commit.sequence,
                    format_timestamp(commit.timestamp_milliseconds),
                    short_hex(&commit.tree_hash),
                    commit.message.lines().next().unwrap_or("")
                );
                Ok(true)
            })?;
        }
        "show" => {
            let [spec] = rest else {
                return Err("usage: show <SEQ|latest>".into());
            };
            let sequence = repository::resolve_sequence(&database, spec)?;
            let commit = repository::load_commit(&database, sequence)?;
            let snapshot = database.snapshot()?.ok_or("empty repository")?;
            let mut tree = repository::TreeReader::open(&snapshot, &commit.tree_hash)?;
            let mut file_count = 0u64;
            let mut total_bytes = 0u64;
            while let Some(entry) = tree.next_entry()? {
                file_count += 1;
                total_bytes += entry.content_length;
            }
            println!("commit   #{sequence}");
            println!("parent   #{}", commit.parent_sequence);
            println!(
                "date     {}",
                format_timestamp(commit.timestamp_milliseconds)
            );
            println!("tree     {}", sha256::to_hex(&commit.tree_hash));
            println!("files    {file_count} ({total_bytes} bytes)");
            println!("message  {}", commit.message);
        }
        "diff" => {
            let [older_spec, newer_spec] = rest else {
                return Err("usage: diff <SEQ|latest> <SEQ|latest>".into());
            };
            let older_commit = repository::load_commit(
                &database,
                repository::resolve_sequence(&database, older_spec)?,
            )?;
            let newer_commit = repository::load_commit(
                &database,
                repository::resolve_sequence(&database, newer_spec)?,
            )?;
            let snapshot = database.snapshot()?.ok_or("empty repository")?;
            let mut older = repository::TreeReader::open(&snapshot, &older_commit.tree_hash)?;
            let mut newer = repository::TreeReader::open(&snapshot, &newer_commit.tree_hash)?;
            repository::diff_tree_readers(&mut older, &mut newer, &mut |line| match line {
                DiffLine::Added(path) => println!("A {path}"),
                DiffLine::Removed(path) => println!("D {path}"),
                DiffLine::Modified(path) => println!("M {path}"),
            })?;
        }
        "restore" => {
            let [spec, output] = rest else {
                return Err("usage: restore <SEQ|latest> <OUT_DIR>".into());
            };
            let sequence = repository::resolve_sequence(&database, spec)?;
            let count = repository::restore(&database, sequence, Path::new(output))?;
            println!("restored #{sequence}: {count} files into {output}");
        }
        "verify" => {
            let outcome = repository::verify(&database)?;
            println!(
                "verified {} commits, {} tree entries, {} blobs, {} bytes — all hashes match",
                outcome.commit_count, outcome.entry_count, outcome.blob_count, outcome.total_bytes
            );
        }
        other => return Err(format!("unknown command '{other}'\n{USAGE}").into()),
    }
    Ok(ExitCode::SUCCESS)
}
