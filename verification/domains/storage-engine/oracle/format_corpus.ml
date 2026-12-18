(* Writer for the record-layer test-vector corpus.

   This is the [test-vector-corpus] binding, not an oracle: the model has
   already decided the inputs AND the expected outcomes, and this program
   only serialises that decision so tests/format_corpus.rs can replay it
   against src/format.rs.

   Format (little-endian):
     "ASHFMTC1" | u32 vector_count | vector_count * record
   record:
     u32 input_len | input bytes | u32 position | u8 tag
     tag 0 (parsed):  u8 flags | u32 key_len | key | u32 value_len | value
                      | u64 timestamp | u32 consumed
     tag 2 (unknown flags): u8 flags
     tags 1,3,4,5,6,7: nothing further
   tags: 0 parsed, 1 record-truncated, 2 unknown-flags,
         3 length-varint-truncated, 4 length-varint-overflow,
         5 length-overflow, 6 bad-tail-length, 7 bad-tail-magic *)

(* NOT [open Format_model]: the extracted module defines its own list and
   nat, and opening it shadows OCaml's own list constructors. *)
module Model = Format_model

let corpus_magic = "ASHFMTC1"

let rec int_of_positive (p : Model.positive) : int =
  match p with
  | Model.XH -> 1
  | Model.XO q -> int_of_positive q lsl 1
  | Model.XI q -> (int_of_positive q lsl 1) lor 1

let int_of_n (v : Model.n) : int =
  match v with Model.N0 -> 0 | Model.Npos p -> int_of_positive p

let rec int64_of_positive (p : Model.positive) : int64 =
  match p with
  | Model.XH -> 1L
  | Model.XO q -> Int64.shift_left (int64_of_positive q) 1
  | Model.XI q -> Int64.logor (Int64.shift_left (int64_of_positive q) 1) 1L

let int64_of_n (v : Model.n) : int64 =
  match v with Model.N0 -> 0L | Model.Npos p -> int64_of_positive p

let rec int_of_nat (k : Model.nat) : int =
  match k with Model.O -> 0 | Model.S k' -> 1 + int_of_nat k'

let rec list_of_model (l : Model.n Model.list) : int list =
  match l with
  | Model.Nil -> []
  | Model.Cons (head, tail) -> int_of_n head :: list_of_model tail

let rec fold_model f accumulator (l : 'a Model.list) =
  match l with
  | Model.Nil -> accumulator
  | Model.Cons (head, tail) -> fold_model f (f accumulator head) tail

let write_u32 out value =
  for shift = 0 to 3 do output_byte out ((value lsr (8 * shift)) land 0xff) done

let write_u64 out value =
  for shift = 0 to 7 do
    output_byte out
      (Int64.to_int (Int64.logand (Int64.shift_right_logical value (8 * shift)) 0xffL))
  done

let write_bytes out bytes =
  write_u32 out (List.length bytes);
  List.iter (output_byte out) bytes

let () =
  match Array.to_list Sys.argv with
  | _ :: "write" :: path :: [] ->
      let out = open_out_bin path in
      output_string out corpus_magic;
      let count = fold_model (fun n _ -> n + 1) 0 Model.corpus_extended in
      write_u32 out count;
      let classes = Array.make 8 0 in
      fold_model
        (fun () (vector : Model.test_vector) ->
          write_bytes out (list_of_model vector.Model.vector_input);
          write_u32 out (int_of_nat vector.Model.vector_position);
          (match vector.Model.vector_outcome with
          | Model.RecordParsed (flags, key, value, timestamp, consumed) ->
              classes.(0) <- classes.(0) + 1;
              output_byte out 0;
              output_byte out (int_of_n flags);
              write_bytes out (list_of_model key);
              write_bytes out (list_of_model value);
              write_u64 out (int64_of_n timestamp);
              write_u32 out (int_of_nat consumed)
          | Model.RecordFailed reason ->
              let tag =
                match reason with
                | Model.RecordTruncated -> 1
                | Model.UnknownRecordFlags _ -> 2
                | Model.LengthVarintTruncated -> 3
                | Model.LengthVarintOverflow -> 4
                | Model.LengthOverflow -> 5
                | Model.BadTailLength -> 6
                | Model.BadTailMagic -> 7
              in
              classes.(tag) <- classes.(tag) + 1;
              output_byte out tag;
              (match reason with
              | Model.UnknownRecordFlags flags -> output_byte out (int_of_n flags)
              | _ -> ())))
        () Model.corpus_extended;
      close_out out;
      Printf.eprintf "corpus: %d vectors -> %s\n" count path;
      Printf.eprintf
        "classes: parsed=%d truncated=%d unknown-flags=%d varint-truncated=%d \
         varint-overflow=%d length-overflow=%d\n%!"
        classes.(0) classes.(1) classes.(2) classes.(3) classes.(4) classes.(5)
  | _ ->
      prerr_endline "usage: format_corpus write <out>";
      exit 2
