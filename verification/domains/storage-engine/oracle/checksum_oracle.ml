(* Differential oracle for ashdb's CRC-32.

   Same two-job shape as oracle.ml (corpus generator + extracted-model
   runner) so there is exactly one place that defines each on-disk format.

     corpus <out> <message_random> <chain_random> <seed>
     run <corpus> <out>

   Formats (little-endian):
     corpus "ASHCRCC1" | u32 message_count | message_count * (u32 len, len bytes)
                       | u32 chain_count   | chain_count * (u32 initial, u32 len, len bytes)
     result "ASHCRCR1" | u32 message_count | message_count * u32 crc32
                       | u32 chain_count   | chain_count * u32 raw_update initial

   The chain section is the point of this corpus: crc32 alone can never
   drive the register from an ARBITRARY starting value, and an arbitrary
   starting value is exactly what src/checksum.rs's slicing-by-8 path sees
   on every chunk after the first. *)

(* NOT [open Checksum_model]: the extracted module defines its own list and
   nat, and opening it shadows OCaml's own list constructors. *)
module Model = Checksum_model

let corpus_magic = "ASHCRCC1"
let result_magic = "ASHCRCR1"

(* ---- Rocq <-> OCaml conversions ------------------------------------- *)

let rec positive_of_int (x : int) : Model.positive =
  if x = 1 then Model.XH
  else if x land 1 = 0 then Model.XO (positive_of_int (x lsr 1))
  else Model.XI (positive_of_int (x lsr 1))

let n_of_int (x : int) : Model.n =
  if x = 0 then Model.N0 else Model.Npos (positive_of_int x)

let rec int_of_positive (p : Model.positive) : int =
  match p with
  | Model.XH -> 1
  | Model.XO q -> int_of_positive q lsl 1
  | Model.XI q -> (int_of_positive q lsl 1) lor 1

let int_of_n (v : Model.n) : int = match v with Model.N0 -> 0 | Model.Npos p -> int_of_positive p

let rec model_of_bytes (bytes : int list) : Model.n Model.list =
  match bytes with
  | [] -> Model.Nil
  | b :: rest -> Model.Cons (n_of_int b, model_of_bytes rest)

(* ---- binary IO ------------------------------------------------------- *)

let write_u32 out value =
  for shift = 0 to 3 do output_byte out ((value lsr (8 * shift)) land 0xff) done

let read_u32 input =
  let accumulator = ref 0 in
  for shift = 0 to 3 do accumulator := !accumulator lor (input_byte input lsl (8 * shift)) done;
  !accumulator

let expect_magic input magic =
  let actual = really_input_string input (String.length magic) in
  if not (String.equal actual magic) then failwith ("bad magic: " ^ actual)

(* ---- deterministic pseudo-random source ------------------------------ *)

let state = ref 0x9e3779b97f4a7c15L

let next_u64 () =
  let x = !state in
  let x = Int64.logxor x (Int64.shift_left x 13) in
  let x = Int64.logxor x (Int64.shift_right_logical x 7) in
  let x = Int64.logxor x (Int64.shift_left x 17) in
  state := x;
  x

let next_int bound = Int64.to_int (Int64.unsigned_rem (next_u64 ()) (Int64.of_int bound))

(* ---- corpus generation ----------------------------------------------- *)

let boundary_length_limit = 80
let boundary_repeats = 64
let chain_dense_length_limit = 24
let chain_dense_repeats = 32

let ascii_vectors =
  [ [];
    [ 97 ];
    [ 97; 98; 99 ];
    [ 49; 50; 51; 52; 53; 54; 55; 56; 57 ];
    List.init 43 (fun i ->
        Char.code "The quick brown fox jumps over the lazy dog".[i]) ]

let fixed_message_count =
  256 + 65536
  + ((boundary_length_limit + 1) * boundary_repeats)
  + ((boundary_length_limit + 1) * 2)
  + List.length ascii_vectors

let iterate_fixed_messages push =
  for b = 0 to 255 do push [ b ] done;
  for a = 0 to 255 do
    for b = 0 to 255 do push [ a; b ] done
  done;
  (* Every length across the slicing-by-8 boundary, with fresh content each
     time so a length-dependent bug cannot hide behind one lucky payload. *)
  for length = 0 to boundary_length_limit do
    for _ = 1 to boundary_repeats do
      push (List.init length (fun _ -> next_int 256))
    done
  done;
  for length = 0 to boundary_length_limit do
    push (List.init length (fun _ -> 0x00));
    push (List.init length (fun _ -> 0xff))
  done;
  List.iter push ascii_vectors

let fixed_chain_count = (chain_dense_length_limit + 1) * chain_dense_repeats

let iterate_fixed_chains push =
  for length = 0 to chain_dense_length_limit do
    for _ = 1 to chain_dense_repeats do
      push (next_int 0x40000000 * 4 + next_int 4, List.init length (fun _ -> next_int 256))
    done
  done

let generate_corpus path message_random chain_random seed =
  state := (if Int64.equal seed 0L then 0x9e3779b97f4a7c15L else seed);
  let out = open_out_bin path in
  output_string out corpus_magic;
  let message_count = fixed_message_count + message_random in
  let chain_count = fixed_chain_count + chain_random in
  let write_message bytes =
    write_u32 out (List.length bytes);
    List.iter (output_byte out) bytes
  in
  write_u32 out message_count;
  let written = ref 0 in
  iterate_fixed_messages (fun bytes -> incr written; write_message bytes);
  if !written <> fixed_message_count then
    failwith (Printf.sprintf "fixed message count %d <> declared %d" !written fixed_message_count);
  for _ = 1 to message_random do
    write_message (List.init (next_int 257) (fun _ -> next_int 256))
  done;
  write_u32 out chain_count;
  let chain_written = ref 0 in
  iterate_fixed_chains (fun (initial, bytes) ->
      incr chain_written;
      write_u32 out initial;
      write_message bytes);
  if !chain_written <> fixed_chain_count then
    failwith (Printf.sprintf "fixed chain count %d <> declared %d" !chain_written fixed_chain_count);
  for _ = 1 to chain_random do
    write_u32 out ((next_int 0x40000000 * 4) + next_int 4);
    write_message (List.init (next_int 41) (fun _ -> next_int 256))
  done;
  close_out out;
  Printf.eprintf "corpus: %d messages, %d chain cases -> %s\n%!" message_count chain_count path

(* ---- running the extracted model ------------------------------------- *)

let read_message input =
  let length = read_u32 input in
  List.init length (fun _ -> input_byte input)

let run_oracle corpus_path out_path =
  let input = open_in_bin corpus_path in
  expect_magic input corpus_magic;
  let out = open_out_bin out_path in
  output_string out result_magic;
  let message_count = read_u32 input in
  write_u32 out message_count;
  let total_bytes = ref 0 in
  for _ = 1 to message_count do
    let bytes = read_message input in
    total_bytes := !total_bytes + List.length bytes;
    write_u32 out (int_of_n (Model.crc32 (model_of_bytes bytes)))
  done;
  let chain_count = read_u32 input in
  write_u32 out chain_count;
  for _ = 1 to chain_count do
    let initial = read_u32 input in
    let bytes = read_message input in
    total_bytes := !total_bytes + List.length bytes;
    write_u32 out (int_of_n (Model.raw_update (n_of_int initial) (model_of_bytes bytes)))
  done;
  close_in input;
  close_out out;
  Printf.eprintf "oracle: %d messages, %d chain cases, %d message bytes -> %s\n%!" message_count
    chain_count !total_bytes out_path

let () =
  match Array.to_list Sys.argv with
  | _ :: "corpus" :: path :: message_random :: chain_random :: seed :: [] ->
      generate_corpus path (int_of_string message_random) (int_of_string chain_random)
        (Int64.of_string seed)
  | _ :: "run" :: corpus :: out :: [] -> run_oracle corpus out
  | _ ->
      prerr_endline
        "usage: checksum_oracle corpus <out> <message_random> <chain_random> <seed>\n\
        \       checksum_oracle run <corpus> <out>";
      exit 2
