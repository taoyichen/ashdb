# Declarative dev-tool manifest (Homebrew Bundle). Reconstruct the toolchain
# on any machine with `brew bundle` (or scripts/setup-dev-env.sh).
#
# These are DEVELOPMENT tools only — they are NOT crate dependencies and do
# not appear in `cargo tree`; the zero-external-dependency rule governs the
# shipped artifact, not the dev environment (same status as OrbStack/docker).

# check.sh lints every gate script with shellcheck; a machine without it
# fails check.sh loudly by design.
brew "shellcheck"

# GNU coreutils provides `gtimeout` (macOS ships no `timeout`), used by the
# scripts to bound network/container probes without hanging.
brew "coreutils"

# --- distributed/ campaign: formal-verification toolchain (2026-08) ---
# Normative tool list + rationale: distributed/TOOLING.md. Non-brew tools
# (tla2tools.jar, CommunityModules, Apalache) are pinned + checksummed in
# distributed/scripts/install-formal-verification-toolchain.sh.
brew "spin"            # Promela model checker (Medium session/wire protocol)
brew "rocq"            # Rocq prover, formerly Coq (clock-window arithmetic proofs)
brew "alloy-analyzer"  # Alloy 6 (relational invariants: GC reference sets, leases)
cask "isabelle"        # Isabelle proof assistant (reserve; see TOOLING.md)

# --- 2026-08-20: maximum-strictness linting for every language ----------
# Configuration lives in .shellcheckrc, .ruff.toml, mypy.ini,
# .markdownlint-cli2.yaml, .editorconfig, _typos.toml and deny.toml, each
# the single normative surface for its tool.  check.sh runs all of them and
# verification/scripts/assert-lint-strictness-is-maximal.sh proves the
# settings have not been quietly relaxed.
brew "shfmt"                 # shell formatting (-i 4 -ci)
brew "ruff"                  # Python lint + format, select = ["ALL"]
brew "mypy"                  # Python types, strict
brew "markdownlint-cli2"     # Markdown, default: true (every rule)
brew "taplo"                 # TOML syntax + formatting
brew "yamllint"              # YAML, strict
brew "typos-cli"             # spelling, whole repository
brew "lychee"                # markdown link resolution
brew "editorconfig-checker"  # EVERY tracked file: encoding, EOL, final newline, trailing space
brew "gitleaks"              # secret scanning

# --- OCaml: the extraction half of the storage-engine binding chain -----
# Rocq models extract to OCaml and are compiled into an oracle that the
# Rust is differentially tested against (30.9M varint cases, 59.5M checksum
# bytes).  Without these the strongest binding form cannot be built.
# NOTE: `ocamlformat` is NOT a brew formula -- it ships via opam, and the
# two extracted .ml files are consequently the one source type with no
# formatter.  Registered in lint-exceptions.txt as an uncovered surface.
brew "ocaml"
brew "ocaml-findlib"
