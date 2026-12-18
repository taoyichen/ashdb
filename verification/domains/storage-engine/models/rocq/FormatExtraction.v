(** Extraction of the record-layer test-vector corpus to OCaml.

    Unlike Varint/Checksum this is NOT an oracle: nothing here answers
    questions the Rust asks.  The model has already decided both the inputs
    and the expected outcomes, and [corpus_extended] IS that decision.
    Extracting it means the corpus the Rust consumes is computed by the
    verified definitions rather than transcribed from them.

    Coverage of the outcome classes is proved over [corpus_core] inside
    Format.v ([corpus_covers_every_outcome_class_computed]); the extended
    corpus adds every buffer of length two on top. *)

From Stdlib Require Extraction.
Require Import Format.

Set Extraction Output Directory ".".
Extraction "format_model.ml" Format.corpus_extended.
