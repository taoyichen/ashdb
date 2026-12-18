(** Extraction of the verified varint codec to OCaml.

    Only [encode] and [decode_efficient] are extracted.  [decode_efficient]
    -- not the specification [decode] -- because the specification
    recomputes [2 ^ (7 * index)] per byte; [Varint.decode_efficient_equals_decode]
    is the machine-checked proof that the oracle therefore computes exactly
    what every theorem in Varint.v is about.

    Nothing is realised by [Extract Constant]: [N] and [nat] keep their
    Rocq representations, so no unverified OCaml arithmetic enters the
    oracle.  The int64 <-> N and int <-> nat conversions live in
    oracle.ml, outside the extracted code, and are exercised by the
    differential itself (a wrong conversion shows up as a mismatch). *)

From Stdlib Require Extraction.
Require Import Varint.

Set Extraction Output Directory ".".
Extraction "varint_model.ml" Varint.encode Varint.decode_efficient.
