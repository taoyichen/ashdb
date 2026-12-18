(** Extraction of the verified CRC-32 model to OCaml.

    [crc32] and [raw_update] are extracted as defined -- bit-at-a-time,
    eight LFSR shifts per byte.  No [Extract Constant] realisation: [N] and
    [nat] keep their Rocq representations, so no unverified OCaml
    arithmetic enters the oracle.  The slicing-by-8 table in
    [src/checksum.rs] has no counterpart here on purpose; the differential
    is evidence about that table. *)

From Stdlib Require Extraction.
Require Import Checksum.

Set Extraction Output Directory ".".
Extraction "checksum_model.ml" Checksum.crc32 Checksum.raw_update.
