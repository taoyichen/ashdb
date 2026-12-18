//! Writer races: many threads and many OS processes committing to the same
//! directory. The `link()` CAS must serialize them — every commit lands,
//! exactly one version per successful commit, no lost updates.

mod common;

use std::sync::Arc;

use ashdb::{Database, WriteBatch};
use common::TestDir;

#[test]
fn concurrent_threads_no_lost_updates() {
    const THREADS: u64 = 8;
    const COMMITS_PER_THREAD: u64 = 20;

    let t = TestDir::new("threads");
    let database = Arc::new(Database::open(&t.0).unwrap());

    let handles: Vec<_> = (0..THREADS)
        .map(|tid| {
            let database = Arc::clone(&database);
            std::thread::spawn(move || {
                for i in 0..COMMITS_PER_THREAD {
                    let mut b = WriteBatch::new();
                    b.put(
                        format!("t{tid:02}/c{i:04}").into_bytes(),
                        format!("{tid}:{i}").into_bytes(),
                        i,
                    );
                    database.commit(&b).unwrap();
                }
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }

    let snapshot = database.snapshot().unwrap().unwrap();
    // Exactly one version per successful commit: no burned numbers on
    // conflicts (losers link nothing), no lost updates.
    assert_eq!(snapshot.version, THREADS * COMMITS_PER_THREAD);
    assert_eq!(
        snapshot.iter_all().count() as u64,
        THREADS * COMMITS_PER_THREAD
    );
    for tid in 0..THREADS {
        for i in 0..COMMITS_PER_THREAD {
            let key = format!("t{tid:02}/c{i:04}");
            assert!(
                snapshot.get(key.as_bytes()).unwrap().is_some(),
                "lost update: {key}"
            );
        }
    }
}

#[test]
fn two_db_handles_same_process_no_tmp_collision() {
    // Regression (review finding): two Database handles share a pid, and both tmp
    // sequence counters start at 0. With O_TRUNC naming they would truncate
    // each other's in-flight tmp files — publishing torn data or losing an
    // acked commit. O_EXCL arbitration must keep every commit intact.
    const COMMITS: u64 = 30;

    let t = TestDir::new("twohandles");
    let db1 = Arc::new(Database::open(&t.0).unwrap());
    let db2 = Arc::new(Database::open(&t.0).unwrap());

    let handles: Vec<_> = [db1, db2]
        .into_iter()
        .enumerate()
        .map(|(h, database)| {
            std::thread::spawn(move || {
                for i in 0..COMMITS {
                    let mut b = WriteBatch::new();
                    b.put(format!("h{h}/c{i:04}").into_bytes(), vec![b'x'; 64], i);
                    database.commit(&b).unwrap();
                }
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }

    let database = Database::open(&t.0).unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.version, 2 * COMMITS);
    assert_eq!(snapshot.iter_all().count() as u64, 2 * COMMITS);
    for h in 0..2 {
        for i in 0..COMMITS {
            let key = format!("h{h}/c{i:04}");
            assert!(
                snapshot.get(key.as_bytes()).unwrap().is_some(),
                "lost: {key}"
            );
        }
    }
}

#[test]
fn concurrent_processes_no_lost_updates() {
    const PROCS: usize = 6;

    let t = TestDir::new("procs");
    let bin = env!("CARGO_BIN_EXE_ashdb");

    let children: Vec<_> = (0..PROCS)
        .map(|p| {
            std::process::Command::new(bin)
                .args([
                    "-d",
                    t.0.to_str().unwrap(),
                    "put",
                    &format!("proc{p}"),
                    &format!("value{p}"),
                    "--ts",
                    "1",
                ])
                .stdout(std::process::Stdio::null())
                .spawn()
                .unwrap()
        })
        .collect();
    for mut c in children {
        assert!(c.wait().unwrap().success());
    }

    let database = Database::open(&t.0).unwrap();
    let snapshot = database.snapshot().unwrap().unwrap();
    assert_eq!(snapshot.version, PROCS as u64);
    for p in 0..PROCS {
        assert_eq!(
            snapshot
                .get(format!("proc{p}").as_bytes())
                .unwrap()
                .unwrap()
                .value
                .to_vec()
                .unwrap(),
            format!("value{p}").into_bytes()
        );
    }
}
