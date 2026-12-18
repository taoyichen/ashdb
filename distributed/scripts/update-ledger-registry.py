#!/usr/bin/env python3
"""Rewrite the ledger's generated check-registry block from stdin.

Called only by assert-ledger-inventory-matches-run.sh --update.  Kept as a
separate file so the shell script has exactly one code path per mode (an
earlier draft nested two heredocs, which is not valid shell -- the kind of
cleverness that hides bugs).
"""

import pathlib
import sys

# The ledger's own section heading, byte for byte -- it already stands at
# these exact bytes in VERIFICATION-LEDGER.md, and an ASCII substitute would
# make this generator rewrite the heading, i.e. produce drift in the one file
# it exists to keep in sync.  The fullwidth punctuation is therefore written
# as codepoint escapes and not as glyphs: ruff's rule on ambiguous characters
# exists to catch a fullwidth character typed where ASCII was meant, and an
# escape cannot be typed by accident, so this removes the rule's reason
# instead of silencing it.  U+FF08 and U+FF09 are the fullwidth parentheses,
# U+FF0C the comma, U+FF1B the semicolon.
GENERATED_SECTION_HEADING = (
    "## 检查清单\uff08生成块\uff0c勿手改\uff1b由 "
    "assert-ledger-inventory-matches-run.sh --update 写入\uff09"
)

ledger_path, begin, end = sys.argv[1], sys.argv[2], sys.argv[3]
actual = sys.stdin.read().strip()
text = pathlib.Path(ledger_path).read_text()
# The fence carries a language because markdownlint requires one; it is
# emitted HERE as well as living in the ledger, so that regenerating the
# block cannot quietly revert the file to an unlabelled fence.
block = f"{begin}\n```text\n{actual}\n```\n{end}"
if begin in text and end in text:
    text = text.split(begin)[0] + block + text.split(end, 1)[1]
else:
    text = text.rstrip() + "\n\n" + GENERATED_SECTION_HEADING + "\n\n" + block + "\n"
pathlib.Path(ledger_path).write_text(text)
print("ledger registry updated")
