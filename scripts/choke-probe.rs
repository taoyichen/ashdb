// POSITIVE CONTROL for the R5 choke (scripts/choke-selftest.sh). This file
// is NOT part of the crate: the selftest copies it into a throwaway crate
// that carries the repo's clippy.toml and [lints] verbatim, then asserts
// clippy flags EVERY primitive in scripts/choke-primitives.txt.
//
// It must call each banned path exactly the way engine code would. A path
// listed in choke-primitives.txt but not called here fails the selftest —
// that is the mechanism keeping this file complete.
use std::fs::{self, DirBuilder, File, OpenOptions, Permissions};
use std::os::unix::fs::{symlink, OpenOptionsExt};
use std::path::Path;
use std::time::SystemTime;

#[allow(dead_code, deprecated, unused_must_use)]
fn probe(p: &Path, q: &Path, f: &File, permissions: Permissions, times: fs::FileTimes) {
    fs::copy(p, q);
    fs::create_dir(p);
    fs::create_dir_all(p);
    fs::hard_link(p, q);
    fs::remove_dir(p);
    fs::remove_dir_all(p);
    fs::remove_file(p);
    fs::rename(p, q);
    fs::set_permissions(p, permissions.clone());
    fs::soft_link(p, q);
    fs::write(p, b"");
    File::create(p);
    File::create_new(p);
    f.set_len(0);
    f.set_modified(SystemTime::now());
    f.set_permissions(permissions);
    f.set_times(times);
    OpenOptions::new().append(true);
    OpenOptions::new().create(true);
    OpenOptions::new().create_new(true);
    OpenOptions::new().truncate(true);
    DirBuilder::new().create(p);
    symlink(p, q);
    OpenOptions::new().custom_flags(0);
    OpenOptions::new().mode(0o644);
    File::options();
}

fn main() {}
