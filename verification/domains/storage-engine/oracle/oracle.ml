(* Differential oracle for ashdb's varint codec.

   Two jobs, deliberately in one binary so there is exactly one place that
   defines the on-disk corpus format:

     corpus <out> <encode_random> <decode_random> <exhaustive3:0|1> <seed>
         Generate the input corpus.  Uses its OWN plain-OCaml LEB128
         encoder for the "derived" cases, never the extracted model: the
         corpus must not be shaped by the thing under test.

     run <corpus> <out>
         Run the EXTRACTED Rocq model over the corpus and write results.

   Nothing here is verified; it is plumbing.  A bug in the plumbing shows
   up as a differential mismatch, not as a false pass, because the Rust
   side reads the same corpus through independent plumbing.

   Formats (all little-endian):
     corpus  "ASHVARC1" | u32 encode_count | encode_count * u64
                        | u32 decode_count | decode_count * (u8 len, len bytes)
     result  "ASHVARR1" | u32 encode_count | encode_count * (u8 len, len bytes)
                        | u32 decode_count | decode_count * (u8 tag, u64 value, u8 consumed)
             tag 0 = Decoded, 1 = TruncatedInput, 2 = OverflowedU64 *)

(* NOT [open Varint_model]: the extracted module defines its own [list],
   [bool] and [nat]; opening it shadows OCaml's own list constructors. *)
module Model = Varint_model

let corpus_magic = "ASHVARC1"
let result_magic = "ASHVARR1"
let maximum_decode_input_length = 16

(* ---- Rocq <-> OCaml conversions ------------------------------------- *)

let rec positive_of_int64 (x : int64) : Model.positive =
  if Int64.equal x 1L then Model.XH
  else if Int64.equal (Int64.logand x 1L) 0L
  then Model.XO (positive_of_int64 (Int64.shift_right_logical x 1))
  else Model.XI (positive_of_int64 (Int64.shift_right_logical x 1))

let n_of_int64 (x : int64) : Model.n =
  if Int64.equal x 0L then Model.N0 else Model.Npos (positive_of_int64 x)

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
  | Model.Cons (head, tail) -> Int64.to_int (int64_of_n head) :: list_of_model tail

let rec model_of_bytes (bytes : int list) : Model.n Model.list =
  match bytes with
  | [] -> Model.Nil
  | b :: rest -> Model.Cons (n_of_int64 (Int64.of_int b), model_of_bytes rest)

(* ---- binary IO ------------------------------------------------------- *)

let write_u32 out value =
  for shift = 0 to 3 do output_byte out ((value lsr (8 * shift)) land 0xff) done

let read_u32 input =
  let accumulator = ref 0 in
  for shift = 0 to 3 do
    accumulator := !accumulator lor (input_byte input lsl (8 * shift))
  done;
  !accumulator

let write_u64 out value =
  for shift = 0 to 7 do
    output_byte out (Int64.to_int (Int64.logand (Int64.shift_right_logical value (8 * shift)) 0xffL))
  done

let read_u64 input =
  let accumulator = ref 0L in
  for shift = 0 to 7 do
    accumulator :=
      Int64.logor !accumulator (Int64.shift_left (Int64.of_int (input_byte input)) (8 * shift))
  done;
  !accumulator

let expect_magic input magic =
  let actual = really_input_string input (String.length magic) in
  if not (String.equal actual magic) then failwith ("bad magic: " ^ actual)

(* ---- deterministic pseudo-random source ------------------------------ *)

let state = ref 0L

let next_u64 () =
  let x = !state in
  let x = Int64.logxor x (Int64.shift_left x 13) in
  let x = Int64.logxor x (Int64.shift_right_logical x 7) in
  let x = Int64.logxor x (Int64.shift_left x 17) in
  state := x;
  x

let next_int bound = Int64.to_int (Int64.unsigned_rem (next_u64 ()) (Int64.of_int bound))

(* ---- independent plain-OCaml LEB128 encoder (corpus shaping only) ----- *)

let reference_encode (value : int64) : int list =
  let rec go v accumulator =
    let low = Int64.to_int (Int64.logand v 0x7fL) in
    let higher = Int64.shift_right_logical v 7 in
    if Int64.equal higher 0L then List.rev (low :: accumulator)
    else go higher ((low lor 0x80) :: accumulator)
  in
  go value []

(* ---- corpus generation ----------------------------------------------- *)

(* Callbacks, not returned lists: the exhaustive three-byte block is
   16.7 M inputs and materialising it would cost gigabytes for nothing. *)
let iterate_fixed_encode_values push =
  for small = 0 to 65535 do push (Int64.of_int small) done;
  for bit = 0 to 63 do
    let one_shifted = Int64.shift_left 1L bit in
    push (Int64.sub one_shifted 1L);
    push one_shifted;
    push (Int64.add one_shifted 1L)
  done;
  let group = ref 1L in
  for _ = 0 to 9 do
    push (Int64.sub !group 1L);
    push !group;
    push (Int64.add !group 1L);
    group := Int64.mul !group 128L
  done;
  push (-1L) (* u64::MAX as raw bits *);
  push (-2L)

let fixed_encode_count = 65536 + (64 * 3) + (10 * 3) + 2

let iterate_fixed_decode_inputs exhaustive3 push =
  for b = 0 to 255 do push [ b ] done;
  for a = 0 to 255 do for b = 0 to 255 do push [ a; b ] done done;
  if exhaustive3 then
    for a = 0 to 255 do
      for b = 0 to 255 do
        for c = 0 to 255 do push [ a; b; c ] done
      done
    done;
  for length = 1 to 12 do
    for final = 0 to 255 do
      push (List.init (length - 1) (fun _ -> 0x80) @ [ final ]);
      push (List.init (length - 1) (fun _ -> 0xff) @ [ final ])
    done
  done

let fixed_decode_count exhaustive3 =
  256 + 65536 + (if exhaustive3 then 16777216 else 0) + (12 * 256 * 2)

let derived_cases_per_base = 5

let derived_decode_inputs base_value =
  let encoded = reference_encode base_value in
  let length = List.length encoded in
  let without_last = if length > 1 then List.filteri (fun i _ -> i < length - 1) encoded else [] in
  let non_canonical =
    List.mapi (fun i b -> if i = length - 1 then b lor 0x80 else b) encoded @ [ 0x00 ]
  in
  [ encoded; without_last; encoded @ [ 0x80 ]; non_canonical; encoded @ [ 0x42 ] ]

let random_value () =
  let raw = next_u64 () in
  let width = next_int 65 in
  if width >= 64 then raw
  else Int64.logand raw (Int64.sub (Int64.shift_left 1L width) 1L)

let random_decode_input () =
  let length = next_int (maximum_decode_input_length + 1) in
  List.init length (fun index ->
      let raw = next_int 256 in
      if index = length - 1 then raw
      else if next_int 100 < 85 then raw lor 0x80
      else raw land 0x7f)

let generate_corpus path encode_random decode_random exhaustive3 seed =
  state := (if Int64.equal seed 0L then 0x9e3779b97f4a7c15L else seed);
  let out = open_out_bin path in
  output_string out corpus_magic;
  let derived_bases = decode_random / 4 in
  let encode_count = fixed_encode_count + encode_random in
  let decode_count =
    fixed_decode_count exhaustive3 + (derived_bases * derived_cases_per_base) + decode_random
  in
  write_u32 out encode_count;
  let encode_written = ref 0 in
  iterate_fixed_encode_values (fun value -> incr encode_written; write_u64 out value);
  if !encode_written <> fixed_encode_count then
    failwith (Printf.sprintf "fixed encode count %d <> declared %d" !encode_written fixed_encode_count);
  for _ = 1 to encode_random do write_u64 out (random_value ()) done;
  write_u32 out decode_count;
  let write_input bytes =
    let length = List.length bytes in
    if length > 255 then failwith "decode input too long";
    output_byte out length;
    List.iter (output_byte out) bytes
  in
  let decode_written = ref 0 in
  iterate_fixed_decode_inputs exhaustive3 (fun bytes -> incr decode_written; write_input bytes);
  if !decode_written <> fixed_decode_count exhaustive3 then
    failwith
      (Printf.sprintf "fixed decode count %d <> declared %d" !decode_written
         (fixed_decode_count exhaustive3));
  for _ = 1 to derived_bases do
    List.iter write_input (derived_decode_inputs (random_value ()))
  done;
  for _ = 1 to decode_random do write_input (random_decode_input ()) done;
  close_out out;
  Printf.eprintf "corpus: %d encode cases, %d decode cases -> %s\n%!" encode_count decode_count path

(* ---- running the extracted model ------------------------------------- *)

let run_oracle corpus_path out_path =
  let input = open_in_bin corpus_path in
  expect_magic input corpus_magic;
  let out = open_out_bin out_path in
  output_string out result_magic;
  let encode_count = read_u32 input in
  write_u32 out encode_count;
  for _ = 1 to encode_count do
    let value = read_u64 input in
    let encoded = list_of_model (Model.encode (n_of_int64 value)) in
    output_byte out (List.length encoded);
    List.iter (output_byte out) encoded
  done;
  let decode_count = read_u32 input in
  write_u32 out decode_count;
  for _ = 1 to decode_count do
    let length = input_byte input in
    let bytes = List.init length (fun _ -> input_byte input) in
    (match Model.decode_efficient (model_of_bytes bytes) with
     | Model.Decoded (value, consumed) ->
         output_byte out 0;
         write_u64 out (int64_of_n value);
         output_byte out (int_of_nat consumed)
     | Model.TruncatedInput consumed ->
         output_byte out 1;
         write_u64 out 0L;
         output_byte out (int_of_nat consumed)
     | Model.OverflowedU64 consumed ->
         output_byte out 2;
         write_u64 out 0L;
         output_byte out (int_of_nat consumed))
  done;
  close_in input;
  close_out out;
  Printf.eprintf "oracle: %d encode cases, %d decode cases -> %s\n%!" encode_count decode_count
    out_path

let () =
  match Array.to_list Sys.argv with
  | _ :: "corpus" :: path :: encode_random :: decode_random :: exhaustive3 :: seed :: [] ->
      generate_corpus path (int_of_string encode_random) (int_of_string decode_random)
        (String.equal exhaustive3 "1") (Int64.of_string seed)
  | _ :: "run" :: corpus :: out :: [] -> run_oracle corpus out
  | _ ->
      prerr_endline
        "usage: oracle corpus <out> <encode_random> <decode_random> <exhaustive3:0|1> <seed>\n\
        \       oracle run <corpus> <out>";
      exit 2
