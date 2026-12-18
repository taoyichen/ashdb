#!/usr/bin/env python3
"""Closure hook for a domain's model propositions (constitution R1).

R1: a cross-cutting table is only closed if its row set is mechanically tied
to the instance set.  Here the "table" is the set of propositions defined in
a signatures module, and the "instances" are the commands that exercise
them.  Without this, adding a `pred` and forgetting to check it costs
nothing and is invisible -- the model looks richer than it is.

Asserted, in both directions:

  * every proposition in the signatures module is referenced by the module
    that checks it against the real facts AND by the refutability probe;
  * every `pred` defined in those two modules is either a bare ALIAS of a
    shared proposition (Alloy's `run` takes a predicate, not an assertion,
    so the satisfiability half of a probe needs one wrapper each) or is
    listed in --exempt with a reason.  A local predicate with a body of its
    own is rejected: that is how a check quietly starts verifying a weaker
    formula than the model claims.

PARAMETERISED predicates (`pred Name[args] {...}`) are HELPERS, not
propositions: Alloy cannot `check` them directly.  They are not required to
be checked, but each must be REFERENCED by at least one of the two consuming
modules -- an unused helper is dead model text, and a helper that only the
signatures module mentions is not exercised by anything.

Used by more than one domain; each passes its own paths.  (This lives under
the architecture domain for now because that is where it was first needed;
verification/domains/architecture/a cross-domain proposal asks for it to be
relocated to verification/scripts/ as shared infrastructure.)
"""

import argparse
import re
import sys
from pathlib import Path

PREDICATE_DEFINITION = re.compile(
    r"^\s*pred\s+([A-Za-z_][A-Za-z0-9_]*)\s*(\[[^\]]*\])?",
    re.MULTILINE,
)

# `pred Name { OtherName }` -- a body that is a single bare identifier.
PREDICATE_WITH_BODY = re.compile(
    r"^\s*pred\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{([^{}]*)\}",
    re.MULTILINE,
)


def predicate_bodies(text):
    """Name -> body text, by brace matching (bodies nest, so regex will not do)."""
    bodies = {}
    # 2026-08-20 (s3): `fun` bodies are traversal nodes too.  Walking only
    # `pred` bodies made a helper reached solely through functions look
    # unreachable -- a FALSE RED any domain hits once a proposition reaches a
    # helper via a function.  `[^{]*` absorbs a fun's return type.  Only
    # traversal changed: the "must be checked" requirement still applies to
    # `pred` alone, so `propositions`/`helpers` collection is untouched.
    for match in re.finditer(
        r"^\s*(?:pred|fun)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\[[^\]]*\])?[^{]*\{",
        text,
        re.MULTILINE,
    ):
        name = match.group(1)
        depth = 0
        index = match.end() - 1
        while index < len(text):
            if text[index] == "{":
                depth += 1
            elif text[index] == "}":
                depth -= 1
                if depth == 0:
                    break
            index += 1
        bodies[name] = text[match.end() : index]
    return bodies


def exercised_closure(seed, bodies):
    """Predicates reachable from `seed` through the bodies of predicates.

    A proposition may be defined COMPOSITIONALLY -- the two garbage
    collection theorems are stated in terms of CollectionOnlyDeletes and
    CollectionKeepsEverythingReachable.  Those sub-formulas are exercised by
    the theorem that names them, so requiring each to appear literally in
    the consuming module would force meaningless top-level checks.  Follow
    references transitively instead; that is still closed, because a
    predicate reachable from nothing checked stays outside the set.
    """
    reached = set(seed)
    changed = True
    while changed:
        changed = False
        for name in list(reached):
            for referenced in re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", bodies.get(name, "")):
                if referenced in bodies and referenced not in reached:
                    reached.add(referenced)
                    changed = True
    return reached


def alias_targets(text):
    """Local predicates whose body is exactly one shared proposition name."""
    aliases = {}
    for name, body in PREDICATE_WITH_BODY.findall(text):
        stripped = re.sub(r"//[^\n]*", "", body).strip()
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", stripped):
            aliases[name] = stripped
    return aliases


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--signatures", required=True)
    parser.add_argument("--checked", required=True)
    parser.add_argument("--probe", required=True)
    parser.add_argument(
        "--exempt",
        action="append",
        default=[],
        metavar="NAME=REASON",
        help="a local predicate that is neither a proposition nor an alias; "
        "the reason is mandatory and the row is checked for staleness",
    )
    arguments = parser.parse_args()

    exemptions = {}
    for item in arguments.exempt:
        name, separator, reason = item.partition("=")
        if not separator or not reason.strip():
            print(f"--exempt {item!r} has no reason", file=sys.stderr)
            return 2
        exemptions[name] = reason.strip()

    signatures = Path(arguments.signatures)
    checked = Path(arguments.checked)
    probe = Path(arguments.probe)
    for path in (signatures, checked, probe):
        if not path.exists():
            print(f"FAIL: {path} is missing", file=sys.stderr)
            return 1

    signatures_text = signatures.read_text()
    propositions = set()
    helpers = set()
    for name, parameters in PREDICATE_DEFINITION.findall(signatures_text):
        (helpers if parameters else propositions).add(name)

    if not propositions:
        print(
            f"FAIL: {signatures} defines no parameterless `pred` at all -- the "
            "proposition set is empty and this closure check would pass "
            "vacuously",
            file=sys.stderr,
        )
        return 1

    checked_text = checked.read_text()
    probe_text = probe.read_text()

    failures = []
    bodies = predicate_bodies(signatures_text)
    named_in_checked = {name for name in bodies if re.search(rf"\b{name}\b", checked_text)}
    named_in_probe = {name for name in bodies if re.search(rf"\b{name}\b", probe_text)}
    exercised_by_checked = exercised_closure(named_in_checked, bodies)
    exercised_by_probe = exercised_closure(named_in_probe, bodies)

    for name in sorted(propositions | helpers):
        kind = "proposition" if name in propositions else "parameterised helper"
        if name not in exercised_by_checked:
            failures.append(
                f"{name}: {kind} defined but not reachable from anything checked in {checked.name}",
            )
        if name not in exercised_by_probe:
            failures.append(
                f"{name}: {kind} defined but not reachable from anything probed in {probe.name}",
            )

    for path, text in ((checked, checked_text), (probe, probe_text)):
        aliases = alias_targets(text)
        for name, parameters in PREDICATE_DEFINITION.findall(text):
            if name in propositions or name in helpers:
                failures.append(
                    f"{name}: redefined in {path.name}, shadowing the shared definition",
                )
            elif name in aliases:
                if aliases[name] not in propositions:
                    failures.append(
                        f"{name}: in {path.name} it aliases {aliases[name]!r}, "
                        "which is not a shared proposition",
                    )
            elif name not in exemptions:
                failures.append(
                    f"{name}: defined in {path.name} with a body of its own -- "
                    "it is neither a bare alias of a shared proposition nor "
                    "passed via --exempt with a reason",
                )

    for name in sorted(exemptions):
        if not re.search(rf"\bpred\s+{name}\b", checked_text + probe_text):
            failures.append(f"--exempt names {name!r}, which no longer exists (stale row)")

    if failures:
        print("FAIL: proposition set is not closed:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1

    print(
        f"  all {len(propositions)} proposition(s) and {len(helpers)} helper(s) are "
        f"reachable from both the checked module and the probe",
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
