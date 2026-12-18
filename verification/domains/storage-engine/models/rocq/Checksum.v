(** * Checksum --- machine-checked model of ashdb's CRC-32.

    Models [src/checksum.rs] ([crc32_ieee] / [crc32_update]): CRC-32/
    ISO-HDLC, the reflected form with polynomial 0xEDB88320, initial
    register all-ones and a final complement.  The binding to the Rust is
    [extraction-oracle] (the session contract section 3).

    WHY THIS FILE IS WORTH MORE THAN THE VARINT ONE.  A differential can
    only ever say "these two implementations agree on the inputs I tried".
    The property that actually matters for a store designed around
    corruption -- "this class of corruption CANNOT slip through" -- is
    universally quantified over every message and every position, so no
    amount of sampling establishes it.  Those are the theorems below:
    [every_single_bit_flip_is_detected] and friends.

    The Rust computes with a slicing-by-8 table; this model computes the
    bit-at-a-time definition straight from the polynomial.  Keeping them
    structurally different is the point -- the differential is then
    evidence about the fast path, which is where the bugs live. *)

From Stdlib Require Import NArith.NArith.
From Stdlib Require Import Lists.List.
From Stdlib Require Import Arith.PeanoNat.
From Stdlib Require Import Lia.
Import ListNotations.

Local Open Scope N_scope.

(** [byte] and [word] are ABBREVIATIONS, not definitions: as definitions
    the elaborator produces [@last byte ...] on one side of a goal and
    [@last N ...] on the other, and rewrite's keyed matching then fails on
    terms that are convertible but not syntactically equal (learned while
    developing Varint.v). *)
Notation byte := N.
Notation word := N.

Definition word_bits : nat := 32.
Definition word_modulus : N := 2 ^ 32.
Definition all_ones : word := 2 ^ 32 - 1.

(** The reflected IEEE 802.3 polynomial, exactly [src/checksum.rs]'s
    POLYNOMIAL. *)
Definition polynomial : word := 3988292384.   (* 0xEDB88320 *)

(** One shift of the reflected LFSR: [src/checksum.rs]'s inner loop. *)
Definition lfsr_step (register : word) : word :=
  if N.testbit register 0
  then N.lxor (N.shiftr register 1) polynomial
  else N.shiftr register 1.

Fixpoint lfsr_iterate (rounds : nat) (register : word) : word :=
  match rounds with
  | O => register
  | S remaining => lfsr_iterate remaining (lfsr_step register)
  end.

(** [src/checksum.rs]'s TABLES[0][index]. *)
Definition table_entry (index : byte) : word := lfsr_iterate 8 index.

(** [src/checksum.rs]'s remainder path:
      crc = (crc >> 8) ^ TABLES[0][((crc ^ byte) & 0xFF) as usize] *)
Definition absorb_byte (register : word) (b : byte) : word :=
  N.lxor (N.shiftr register 8) (table_entry (N.land (N.lxor register b) 255)).

(** [src/checksum.rs]'s crc32_update, which does NOT complement. *)
Fixpoint raw_update (register : word) (message : list byte) : word :=
  match message with
  | [] => register
  | b :: rest => raw_update (absorb_byte register b) rest
  end.

Definition complement (w : word) : word := N.lxor w all_ones.

(** [src/checksum.rs]'s crc32_ieee. *)
Definition crc32 (message : list byte) : word :=
  complement (raw_update (complement 0) message).

(** ** Published check vectors

    These are the values in [src/checksum.rs]'s own [standard_check_vectors]
    test, recomputed here by an independent definition.  If the model had
    the polynomial reflected the wrong way, or the complement in the wrong
    place, these would not match. *)

Definition ascii_123456789 : list byte := [49; 50; 51; 52; 53; 54; 55; 56; 57].
Definition ascii_abc : list byte := [97; 98; 99].
Definition ascii_a : list byte := [97].

Example check_vector_empty : crc32 [] = 0.
Proof. reflexivity. Qed.

Example check_vector_a : crc32 ascii_a = 3904355907.        (* 0xE8B7BE43 *)
Proof. vm_compute. reflexivity. Qed.

Example check_vector_abc : crc32 ascii_abc = 891568578.     (* 0x352441C2 *)
Proof. vm_compute. reflexivity. Qed.

Example check_vector_123456789 : crc32 ascii_123456789 = 3421780262. (* 0xCBF43926 *)
Proof. vm_compute. reflexivity. Qed.

(** ** Bitwise helpers

    NArith has [N.shiftr_lxor] but no [land]/[lxor] distributivity and no
    "xor of two bounded values is bounded", so those are proved here.  Every
    pure-XOR rearrangement goes through [N.bits_inj] + [btauto] rather than
    a chain of assoc/comm rewrites. *)

From Stdlib Require Import Btauto.

Lemma power_of_two_positive : forall n : N, 0 < 2 ^ n.
Proof. intro n. assert (2 ^ n <> 0) by (apply N.pow_nonzero; discriminate). lia. Qed.

Lemma land_lxor_distribute :
  forall a b c, N.land (N.lxor a b) c = N.lxor (N.land a c) (N.land b c).
Proof.
  intros a b c. apply N.bits_inj; intro i.
  rewrite N.land_spec, !N.lxor_spec, !N.land_spec. btauto.
Qed.

Lemma lxor_cancel_middle :
  forall a b c, N.lxor (N.lxor a b) (N.lxor a c) = N.lxor b c.
Proof.
  intros a b c. apply N.bits_inj; intro i. rewrite !N.lxor_spec. btauto.
Qed.

Lemma lxor_four_regroup :
  forall a b c d, N.lxor (N.lxor a b) (N.lxor c d) = N.lxor (N.lxor a c) (N.lxor b d).
Proof.
  intros a b c d. apply N.bits_inj; intro i. rewrite !N.lxor_spec. btauto.
Qed.

Lemma lxor_bounded :
  forall a b n, a < 2 ^ n -> b < 2 ^ n -> N.lxor a b < 2 ^ n.
Proof.
  intros a b n Ha Hb. pose proof (power_of_two_positive n) as Hp.
  assert (Hsa : N.shiftr a n = 0)
    by (apply N.shiftr_eq_0_iff; destruct (N.eq_dec a 0);
        [left; assumption | right; split; [lia | apply N.log2_lt_pow2; [lia | assumption]]]).
  assert (Hsb : N.shiftr b n = 0)
    by (apply N.shiftr_eq_0_iff; destruct (N.eq_dec b 0);
        [left; assumption | right; split; [lia | apply N.log2_lt_pow2; [lia | assumption]]]).
  assert (Hs : N.shiftr (N.lxor a b) n = 0)
    by (rewrite N.shiftr_lxor, Hsa, Hsb; reflexivity).
  apply N.shiftr_eq_0_iff in Hs. destruct Hs as [Hzero | [Hpos Hlog]]; [rewrite Hzero; lia |].
  apply N.log2_lt_pow2; assumption.
Qed.

Lemma shiftr_bounded : forall a n m, a < 2 ^ n -> N.shiftr a m < 2 ^ n.
Proof.
  intros a n m Ha. rewrite N.shiftr_div_pow2.
  pose proof (power_of_two_positive m) as Hm.
  apply N.le_lt_trans with a; [apply N.Div0.div_le_upper_bound | exact Ha].
  apply N.le_trans with (1 * a); [lia |].
  apply N.mul_le_mono_r. lia.
Qed.

Lemma land_255_bounded : forall a, N.land a 255 < 256.
Proof.
  intro a. replace 255 with (N.ones 8) by reflexivity.
  rewrite N.land_ones. apply N.mod_lt. discriminate.
Qed.

(** ** Well-formedness: nothing ever escapes 32 bits *)

Lemma lfsr_step_bounded : forall r, r < 2 ^ 32 -> lfsr_step r < 2 ^ 32.
Proof.
  intros r Hr. unfold lfsr_step. destruct (N.testbit r 0).
  - apply lxor_bounded; [apply shiftr_bounded; exact Hr | reflexivity].
  - apply shiftr_bounded. exact Hr.
Qed.

Lemma lfsr_iterate_bounded :
  forall k r, r < 2 ^ 32 -> lfsr_iterate k r < 2 ^ 32.
Proof.
  induction k as [| k IH]; intros r Hr; [exact Hr |].
  cbn [lfsr_iterate]. apply IH. apply lfsr_step_bounded. exact Hr.
Qed.

Lemma table_entry_bounded : forall index, index < 2 ^ 32 -> table_entry index < 2 ^ 32.
Proof. intros index H. apply lfsr_iterate_bounded. exact H. Qed.

Lemma table_entry_of_byte_bounded : forall a, table_entry (N.land a 255) < 2 ^ 32.
Proof.
  intro a. apply table_entry_bounded.
  pose proof (land_255_bounded a). lia.
Qed.

Lemma absorb_byte_bounded : forall r b, r < 2 ^ 32 -> absorb_byte r b < 2 ^ 32.
Proof.
  intros r b Hr. unfold absorb_byte.
  apply lxor_bounded; [apply shiftr_bounded; exact Hr |].
  apply table_entry_bounded. pose proof (land_255_bounded (N.lxor r b)). lia.
Qed.

Lemma raw_update_bounded :
  forall message r, r < 2 ^ 32 -> raw_update r message < 2 ^ 32.
Proof.
  induction message as [| b rest IH]; intros r Hr; [exact Hr |].
  cbn [raw_update]. apply IH. apply absorb_byte_bounded. exact Hr.
Qed.

(** ** Linearity over GF(2)

    The reflected LFSR shift is XOR-linear, therefore so is everything
    built from it.  This is the lemma the whole detection theory rests on:
    it is what turns "which corruptions are caught" from a question about
    messages into a question about ERROR PATTERNS alone. *)

Lemma lfsr_step_linear :
  forall a b, lfsr_step (N.lxor a b) = N.lxor (lfsr_step a) (lfsr_step b).
Proof.
  intros a b. unfold lfsr_step.
  rewrite N.lxor_spec, N.shiftr_lxor.
  destruct (N.testbit a 0), (N.testbit b 0); cbn [xorb].
  - apply N.bits_inj; intro i. rewrite !N.lxor_spec. btauto.
  - apply N.bits_inj; intro i. rewrite !N.lxor_spec. btauto.
  - apply N.bits_inj; intro i. rewrite !N.lxor_spec. btauto.
  - reflexivity.
Qed.

Lemma lfsr_iterate_linear :
  forall k a b, lfsr_iterate k (N.lxor a b) = N.lxor (lfsr_iterate k a) (lfsr_iterate k b).
Proof.
  induction k as [| k IH]; intros a b; [reflexivity |].
  cbn [lfsr_iterate]. rewrite lfsr_step_linear. apply IH.
Qed.

Lemma table_entry_linear :
  forall a b, table_entry (N.lxor a b) = N.lxor (table_entry a) (table_entry b).
Proof. intros a b. apply lfsr_iterate_linear. Qed.

Lemma absorb_byte_linear :
  forall c1 b1 c2 b2,
    absorb_byte (N.lxor c1 c2) (N.lxor b1 b2)
      = N.lxor (absorb_byte c1 b1) (absorb_byte c2 b2).
Proof.
  intros c1 b1 c2 b2. unfold absorb_byte.
  rewrite N.shiftr_lxor.
  replace (N.lxor (N.lxor c1 c2) (N.lxor b1 b2))
    with (N.lxor (N.lxor c1 b1) (N.lxor c2 b2))
    by (apply N.bits_inj; intro i; rewrite !N.lxor_spec; btauto).
  rewrite land_lxor_distribute, table_entry_linear.
  apply lxor_four_regroup.
Qed.

(** Pointwise XOR of two messages: the error pattern turning one into the
    other.  Defined only where both have a byte, which is why every
    theorem below carries an equal-length hypothesis. *)
Fixpoint xor_messages (left right : list byte) : list byte :=
  match left, right with
  | b1 :: rest1, b2 :: rest2 => N.lxor b1 b2 :: xor_messages rest1 rest2
  | _, _ => []
  end.

Lemma raw_update_linear :
  forall left right c1 c2,
    length left = length right ->
    raw_update (N.lxor c1 c2) (xor_messages left right)
      = N.lxor (raw_update c1 left) (raw_update c2 right).
Proof.
  induction left as [| b1 rest1 IH]; intros right c1 c2 Hlength.
  - destruct right; [reflexivity | cbn [length] in Hlength; lia].
  - destruct right as [| b2 rest2]; [cbn [length] in Hlength; lia |].
    cbn [xor_messages raw_update].
    rewrite absorb_byte_linear. apply IH. cbn [length] in Hlength. lia.
Qed.

(** ** The reduction: detection is a property of the error pattern alone *)

Lemma complement_lxor_complement :
  forall x y, N.lxor (complement x) (complement y) = N.lxor x y.
Proof.
  intros x y. unfold complement. apply N.bits_inj; intro i.
  rewrite !N.lxor_spec. btauto.
Qed.

Theorem crc32_difference_is_the_error_pattern :
  forall left right,
    length left = length right ->
    N.lxor (crc32 left) (crc32 right) = raw_update 0 (xor_messages left right).
Proof.
  intros left right Hlength. unfold crc32.
  transitivity (raw_update (N.lxor (complement 0) (complement 0)) (xor_messages left right)).
  - rewrite raw_update_linear by exact Hlength. apply complement_lxor_complement.
  - rewrite N.lxor_nilpotent. reflexivity.
Qed.

Theorem crc32_equal_iff_error_pattern_undetected :
  forall left right,
    length left = length right ->
    (crc32 left = crc32 right <-> raw_update 0 (xor_messages left right) = 0).
Proof.
  intros left right Hlength.
  rewrite <- crc32_difference_is_the_error_pattern by exact Hlength.
  split; intro H.
  - rewrite H. apply N.lxor_nilpotent.
  - apply N.lxor_eq_0_iff. exact H.
Qed.

(** ** Absorbing a zero byte is a BIJECTION on 32-bit registers

    This is the structural fact that makes position-independent detection
    theorems possible: trailing zero bytes can never collapse a nonzero
    register to zero, so an error's detectability does not depend on how
    much untouched data follows it.

    Proved by exhibiting the inverse rather than by exhausting 2^32 states:
    for [c < 2^32] the high 24 bits of [c >> 8] are clear, so the top byte
    of [advance c] is exactly the top byte of the table entry selected by
    [c]'s low byte -- and that selection is injective, which IS a finite
    check over 256 values. *)

Definition advance (register : word) : word := absorb_byte register 0.

Definition table_top (index : byte) : word := N.shiftr (table_entry index) 24.

Definition byte_indices : list N := map N.of_nat (seq 0 256).

Definition table_top_is_injective_on_bytes : bool :=
  forallb
    (fun a => forallb (fun b => implb (N.eqb (table_top a) (table_top b)) (N.eqb a b))
                      byte_indices)
    byte_indices.

Lemma table_top_injectivity_computed : table_top_is_injective_on_bytes = true.
Proof. vm_compute. reflexivity. Qed.

Lemma byte_is_in_byte_indices : forall a, a < 256 -> In a byte_indices.
Proof.
  intros a Ha. unfold byte_indices. apply in_map_iff.
  exists (N.to_nat a). split; [apply N2Nat.id |].
  apply in_seq. lia.
Qed.

Lemma table_top_injective :
  forall a b, a < 256 -> b < 256 -> table_top a = table_top b -> a = b.
Proof.
  intros a b Ha Hb Heq.
  pose proof table_top_injectivity_computed as Hcheck.
  unfold table_top_is_injective_on_bytes in Hcheck.
  rewrite forallb_forall in Hcheck.
  specialize (Hcheck a (byte_is_in_byte_indices a Ha)).
  rewrite forallb_forall in Hcheck.
  specialize (Hcheck b (byte_is_in_byte_indices b Hb)).
  rewrite Heq, N.eqb_refl in Hcheck. cbn [implb] in Hcheck.
  apply N.eqb_eq. exact Hcheck.
Qed.

Lemma lxor_cancel_right : forall x y t, N.lxor x t = N.lxor y t -> x = y.
Proof.
  intros x y t H.
  assert (Hx : N.lxor (N.lxor x t) t = x)
    by (apply N.bits_inj; intro i; rewrite !N.lxor_spec; btauto).
  assert (Hy : N.lxor (N.lxor y t) t = y)
    by (apply N.bits_inj; intro i; rewrite !N.lxor_spec; btauto).
  rewrite <- Hx, <- Hy, H. reflexivity.
Qed.

Lemma lxor_self_cancel : forall x y, N.lxor x (N.lxor x y) = y.
Proof.
  intros x y. apply N.bits_inj; intro i. rewrite !N.lxor_spec. btauto.
Qed.

Lemma shiftr_8_is_div : forall c, N.shiftr c 8 = c / 256.
Proof. intro c. rewrite N.shiftr_div_pow2. reflexivity. Qed.

Lemma land_255_is_mod : forall c, N.land c 255 = c mod 256.
Proof.
  intro c. replace 255 with (N.ones 8) by reflexivity. rewrite N.land_ones. reflexivity.
Qed.

Lemma advance_unfold :
  forall c, advance c = N.lxor (N.shiftr c 8) (table_entry (N.land c 255)).
Proof. intro c. unfold advance, absorb_byte. rewrite N.lxor_0_r. reflexivity. Qed.

Lemma high_bits_vanish : forall c, c < 2 ^ 32 -> N.shiftr (N.shiftr c 8) 24 = 0.
Proof.
  intros c Hc. rewrite !N.shiftr_div_pow2, N.Div0.div_div.
  replace (2 ^ 8 * 2 ^ 24) with (2 ^ 32) by reflexivity.
  apply N.div_small. exact Hc.
Qed.

Lemma advance_top_byte :
  forall c, c < 2 ^ 32 -> N.shiftr (advance c) 24 = table_top (N.land c 255).
Proof.
  intros c Hc. rewrite advance_unfold, N.shiftr_lxor, high_bits_vanish by exact Hc.
  rewrite N.lxor_0_l. reflexivity.
Qed.

Lemma advance_injective :
  forall c1 c2, c1 < 2 ^ 32 -> c2 < 2 ^ 32 -> advance c1 = advance c2 -> c1 = c2.
Proof.
  intros c1 c2 H1 H2 Heq.
  assert (Hlow : N.land c1 255 = N.land c2 255).
  { apply table_top_injective; [apply land_255_bounded | apply land_255_bounded |].
    rewrite <- (advance_top_byte c1 H1), <- (advance_top_byte c2 H2), Heq. reflexivity. }
  assert (Hhigh : N.shiftr c1 8 = N.shiftr c2 8).
  { rewrite advance_unfold, advance_unfold, Hlow in Heq.
    exact (lxor_cancel_right _ _ _ Heq). }
  rewrite !shiftr_8_is_div in Hhigh. rewrite !land_255_is_mod in Hlow.
  (* Not lia: it abstracts N's / and mod into opaque atoms and then cannot
     see that the two reconstructions coincide.  Rebuild both explicitly. *)
  pose proof (N.Div0.div_mod c1 256) as D1.
  pose proof (N.Div0.div_mod c2 256) as D2.
  rewrite Hhigh, Hlow in D1.
  transitivity (256 * (c2 / 256) + c2 mod 256); [exact D1 | symmetry; exact D2].
Qed.

Lemma advance_bounded : forall c, c < 2 ^ 32 -> advance c < 2 ^ 32.
Proof. intros c Hc. unfold advance. apply absorb_byte_bounded. exact Hc. Qed.

Lemma advance_of_zero : advance 0 = 0.
Proof. vm_compute. reflexivity. Qed.

Fixpoint advance_iterate (count : nat) (register : word) : word :=
  match count with
  | O => register
  | S remaining => advance_iterate remaining (advance register)
  end.

Lemma advance_iterate_of_zero : forall count, advance_iterate count 0 = 0.
Proof.
  induction count as [| count IH]; [reflexivity |].
  cbn [advance_iterate]. rewrite advance_of_zero. exact IH.
Qed.

Lemma advance_iterate_preserves_nonzero :
  forall count c, c < 2 ^ 32 -> c <> 0 -> advance_iterate count c <> 0.
Proof.
  induction count as [| count IH]; intros c Hc Hnonzero; [exact Hnonzero |].
  cbn [advance_iterate]. apply IH; [apply advance_bounded; exact Hc |].
  intro Hcontra. apply Hnonzero.
  apply advance_injective; [exact Hc | reflexivity | rewrite Hcontra, advance_of_zero; reflexivity].
Qed.

(** ** Single-bit flips *)

Definition zero_bytes (count : nat) : list byte := repeat 0 count.

Lemma raw_update_append :
  forall left right c, raw_update c (left ++ right) = raw_update (raw_update c left) right.
Proof.
  induction left as [| b rest IH]; intros right c; [reflexivity |].
  cbn [app raw_update]. apply IH.
Qed.

Lemma raw_update_zero_bytes :
  forall count c, raw_update c (zero_bytes count) = advance_iterate count c.
Proof.
  induction count as [| count IH]; intros c; [reflexivity |].
  cbn [zero_bytes repeat raw_update advance_iterate]. apply IH.
Qed.

Definition single_bit_error (leading : nat) (bit_index : nat) (trailing : nat) : list byte :=
  zero_bytes leading ++ 2 ^ N.of_nat bit_index :: zero_bytes trailing.

Definition every_bit_has_a_nonzero_table_entry : bool :=
  forallb (fun j => negb (N.eqb (table_entry (2 ^ N.of_nat j)) 0)) (seq 0 8).

Lemma every_bit_has_a_nonzero_table_entry_computed :
  every_bit_has_a_nonzero_table_entry = true.
Proof. vm_compute. reflexivity. Qed.

Lemma bit_value_is_a_byte : forall j, (j < 8)%nat -> 2 ^ N.of_nat j < 256.
Proof.
  intros j Hj.
  apply N.lt_le_trans with (2 ^ 8); [| reflexivity].
  apply N.pow_lt_mono_r; [lia | lia].
Qed.

Lemma table_entry_of_bit_nonzero : forall j, (j < 8)%nat -> table_entry (2 ^ N.of_nat j) <> 0.
Proof.
  intros j Hj.
  pose proof every_bit_has_a_nonzero_table_entry_computed as Hcheck.
  unfold every_bit_has_a_nonzero_table_entry in Hcheck.
  rewrite forallb_forall in Hcheck.
  specialize (Hcheck j ltac:(apply in_seq; lia)).
  apply Bool.negb_true_iff, N.eqb_neq in Hcheck. exact Hcheck.
Qed.

(** [rewrite N.lxor_0_l] is treacherous here: rewrite unifies up to
    conversion, [N.shiftr 0 8] IS convertible to 0, so the pattern matches
    the OUTER xor first and the later rewrites then find nothing.  State the
    whole first-byte step once instead. *)
Lemma absorb_first_byte : forall b, absorb_byte 0 b = table_entry (N.land b 255).
Proof. intro b. unfold absorb_byte. reflexivity. Qed.

Theorem every_single_bit_flip_is_detected :
  forall leading bit_index trailing,
    (bit_index < 8)%nat ->
    raw_update 0 (single_bit_error leading bit_index trailing) <> 0.
Proof.
  intros leading bit_index trailing Hbit.
  unfold single_bit_error.
  rewrite raw_update_append, raw_update_zero_bytes, advance_iterate_of_zero.
  cbn [raw_update]. rewrite raw_update_zero_bytes.
  apply advance_iterate_preserves_nonzero.
  - apply absorb_byte_bounded. reflexivity.
  - rewrite absorb_first_byte, land_255_is_mod.
    rewrite N.mod_small by (apply bit_value_is_a_byte; exact Hbit).
    apply table_entry_of_bit_nonzero. exact Hbit.
Qed.

(** The form an engineer actually wants: flip any one bit of any byte of
    any message, with anything before it and anything after it, and the
    CRC changes.  No length bound, no position bound, no sampling. *)

Lemma xor_messages_self : forall m, xor_messages m m = zero_bytes (length m).
Proof.
  induction m as [| b rest IH]; [reflexivity |].
  cbn [xor_messages length zero_bytes repeat].
  rewrite N.lxor_nilpotent, IH. reflexivity.
Qed.

Lemma xor_messages_append :
  forall a b c d,
    length a = length c ->
    xor_messages (a ++ b) (c ++ d) = xor_messages a c ++ xor_messages b d.
Proof.
  induction a as [| x rest IH]; intros b c d Hlength.
  - destruct c; [reflexivity | cbn [length] in Hlength; lia].
  - destruct c as [| y crest]; [cbn [length] in Hlength; lia |].
    cbn [app xor_messages]. rewrite IH by (cbn [length] in Hlength; lia). reflexivity.
Qed.

Corollary flipping_one_bit_of_any_message_changes_the_crc :
  forall prefix b suffix bit_index,
    (bit_index < 8)%nat ->
    crc32 (prefix ++ b :: suffix)
      <> crc32 (prefix ++ N.lxor b (2 ^ N.of_nat bit_index) :: suffix).
Proof.
  intros prefix b suffix bit_index Hbit Hequal.
  apply crc32_equal_iff_error_pattern_undetected in Hequal;
    [| rewrite !length_app; reflexivity].
  rewrite xor_messages_append in Hequal by reflexivity.
  rewrite xor_messages_self in Hequal.
  cbn [xor_messages] in Hequal.
  rewrite lxor_self_cancel, xor_messages_self in Hequal.
  exact (every_single_bit_flip_is_detected
           (length prefix) bit_index (length suffix) Hbit Hequal).
Qed.

(** ** A limitation, proved rather than hoped away

    CRC-32's final complement makes leading zero bytes visible, but
    NOTHING makes trailing zero bytes visible once the running register
    has reached zero.  The class is exactly the messages whose CRC is
    0xFFFFFFFF, and it is not empty: [absorb_byte] is a bijection on
    4-byte messages, so exactly one 4-byte message is in it.  ashdb never
    relies on the CRC alone for length -- every format carries an explicit
    length (DESIGN.md 3b, 3c) -- and this theorem is why that is load
    bearing rather than belt-and-braces. *)

Theorem trailing_zero_bytes_are_invisible_when_the_register_is_zero :
  forall message count,
    raw_update (complement 0) message = 0 ->
    crc32 (message ++ zero_bytes count) = crc32 message.
Proof.
  intros message count Hzero. unfold crc32.
  rewrite raw_update_append, Hzero, raw_update_zero_bytes, advance_iterate_of_zero.
  reflexivity.
Qed.

(** The limitation is not hypothetical, and its witness is four bytes long:
    [FF FF FF FF] drives the register to zero, so it has CRC 0xFFFFFFFF and
    any amount of zero padding after it is invisible.  Two DIFFERENT byte
    strings, one CRC. *)

Example four_ones_drive_the_register_to_zero :
  raw_update (complement 0) [255; 255; 255; 255] = 0.
Proof. vm_compute. reflexivity. Qed.

Example four_ones_have_the_all_ones_crc : crc32 [255; 255; 255; 255] = all_ones.
Proof. vm_compute. reflexivity. Qed.

Example zero_padding_after_four_ones_is_invisible :
  crc32 ([255; 255; 255; 255] ++ zero_bytes 8) = crc32 [255; 255; 255; 255].
Proof.
  apply trailing_zero_bytes_are_invisible_when_the_register_is_zero.
  vm_compute. reflexivity.
Qed.

(** ** The streaming contract

    [src/checksum.rs]'s doc comment on [crc32_update] promises exactly
    this: "start from !0u32, fold each chunk, finish with !crc".  It is the
    property the vlog footer's fixed-size-read validation depends on
    (DESIGN.md 10, F23), so it is worth a theorem rather than a comment.
    Note it holds for ANY split, not just a convenient one. *)

Theorem chunking_does_not_change_the_checksum :
  forall left right,
    crc32 (left ++ right) = complement (raw_update (raw_update (complement 0) left) right).
Proof. intros left right. unfold crc32. rewrite raw_update_append. reflexivity. Qed.

Theorem crc32_fits_in_32_bits : forall message, crc32 message < 2 ^ 32.
Proof.
  intro message. unfold crc32, complement.
  apply lxor_bounded; [| reflexivity].
  apply raw_update_bounded. apply lxor_bounded; reflexivity.
Qed.

(** ** Linear-algebra facts about the burst windows

    These were computed here long before anything connected them to
    [crc32].  The connection is built further down, in "From independence
    to theorems about crc32", which does NOT trust the Gaussian
    elimination below -- it re-establishes the same facts through a
    checked certificate.  Two independent routes agreeing is worth more
    than either alone, so the elimination stays.  The register at the
    bottom of the file says exactly what is established and what is not. *)

Lemma advance_linear : forall a b, advance (N.lxor a b) = N.lxor (advance a) (advance b).
Proof.
  intros a b. unfold advance.
  replace 0 with (N.lxor 0 0) at 1 by reflexivity.
  apply absorb_byte_linear.
Qed.

(** Gaussian elimination over GF(2) on 32-bit words. *)
Fixpoint reduce_against_pivots (fuel : nat) (w : word) (pivots : list word) : word :=
  match fuel with
  | O => w
  | S remaining =>
      if N.eqb w 0 then w
      else match find (fun p => andb (negb (N.eqb p 0)) (N.eqb (N.log2 p) (N.log2 w))) pivots with
           | Some p => reduce_against_pivots remaining (N.lxor w p) pivots
           | None => w
           end
  end.

Fixpoint gaussian_rank_is_full (fuel : nat) (vectors : list word) (pivots : list word) : bool :=
  match vectors with
  | [] => true
  | w :: rest =>
      let reduced := reduce_against_pivots fuel w pivots in
      if N.eqb reduced 0 then false else gaussian_rank_is_full fuel rest (reduced :: pivots)
  end.

Definition vectors_are_independent (vectors : list word) : bool :=
  gaussian_rank_is_full 64 vectors [].

(** The 32 single-bit error images spanning a window of 32 consecutive bit
    positions whose first bit sits at offset [r] inside a byte.  Trailing
    whole bytes are factored out: [advance] is a bijection, so applying it
    to every vector preserves independence, which is why eight windows
    cover every window. *)
Definition burst_window_vectors (width r : nat) : list word :=
  let last_byte := Nat.div (r + width - 1) 8 in
  map (fun m =>
         let p := (r + m)%nat in
         advance_iterate (last_byte - Nat.div p 8) (table_entry (2 ^ N.of_nat (Nat.modulo p 8))))
      (seq 0 width).

Definition all_burst_windows_are_independent : bool :=
  forallb (fun r => vectors_are_independent (burst_window_vectors 32 r)) (seq 0 8).

Lemma all_burst_windows_are_independent_computed :
  all_burst_windows_are_independent = true.
Proof. vm_compute. reflexivity. Qed.

(** ANTI-VACUITY.  A test that says "independent" for everything would make
    the fact above worthless, and this project has shipped exactly that kind
    of check before.  These four say the elimination discriminates. *)

Example independence_test_accepts_a_basis :
  vectors_are_independent (map (fun i => 2 ^ N.of_nat i) (seq 0 32)) = true.
Proof. vm_compute. reflexivity. Qed.

Example independence_test_rejects_a_dependent_triple :
  vectors_are_independent [1; 2; 3] = false.
Proof. vm_compute. reflexivity. Qed.

Example independence_test_rejects_a_repeated_vector :
  vectors_are_independent [5; 5] = false.
Proof. vm_compute. reflexivity. Qed.

Example independence_test_rejects_the_zero_vector :
  vectors_are_independent [0] = false.
Proof. vm_compute. reflexivity. Qed.

(** And it discriminates on the REAL CRC vectors, not just on toy input:
    widen the window by one bit and the same test says "dependent".  33 is
    not an arbitrary cutoff -- it is the exact width at which a burst can
    slip past a degree-32 generator. *)
Example thirty_three_bit_window_is_dependent :
  vectors_are_independent (burst_window_vectors 33 0) = false.
Proof. vm_compute. reflexivity. Qed.

(** Whether appending [k] zero bytes can leave the register unchanged is
    the question of whether [advance^k + identity] has a nontrivial
    kernel. *)
Definition appending_k_zero_bytes_is_injective (k : nat) : bool :=
  vectors_are_independent
    (map (fun i => N.lxor (advance_iterate k (2 ^ N.of_nat i)) (2 ^ N.of_nat i)) (seq 0 32)).

Definition zero_padding_visible_up_to_64_bytes : bool :=
  forallb (fun k => appending_k_zero_bytes_is_injective (S k)) (seq 0 64).

Lemma zero_padding_visible_up_to_64_bytes_computed :
  zero_padding_visible_up_to_64_bytes = true.
Proof. vm_compute. reflexivity. Qed.

(** ** Does the CHOICE of generator matter, or would anything pass?

    The independence facts above are only interesting if a worse generator
    would fail them.  These definitions re-run the same computation with the
    polynomial as a parameter, so the comparison is a machine-checked fact
    rather than a citation of folklore.  They are used ONLY here; the proved
    development above stays on the real [polynomial]. *)

Definition lfsr_step_for (generator : word) (register : word) : word :=
  if N.testbit register 0
  then N.lxor (N.shiftr register 1) generator
  else N.shiftr register 1.

Fixpoint lfsr_iterate_for (generator : word) (rounds : nat) (register : word) : word :=
  match rounds with
  | O => register
  | S remaining => lfsr_iterate_for generator remaining (lfsr_step_for generator register)
  end.

Definition table_entry_for (generator : word) (index : byte) : word :=
  lfsr_iterate_for generator 8 index.

Definition advance_for (generator : word) (register : word) : word :=
  N.lxor (N.shiftr register 8) (table_entry_for generator (N.land register 255)).

Fixpoint advance_iterate_for (generator : word) (count : nat) (register : word) : word :=
  match count with
  | O => register
  | S remaining => advance_iterate_for generator remaining (advance_for generator register)
  end.

Definition burst_window_vectors_for (generator : word) (width r : nat) : list word :=
  let last_byte := Nat.div (r + width - 1) 8 in
  map (fun m =>
         let p := (r + m)%nat in
         advance_iterate_for generator (last_byte - Nat.div p 8)
           (table_entry_for generator (2 ^ N.of_nat (Nat.modulo p 8))))
      (seq 0 width).

Definition all_burst_windows_independent_for (generator : word) : bool :=
  forallb (fun r => vectors_are_independent (burst_window_vectors_for generator 32 r)) (seq 0 8).

(** Sanity: parameterised at the real generator, it agrees with the
    unparameterised computation.  Without this the comparison below could be
    about a different function than the one the development uses. *)
Example parameterised_agrees_at_the_real_generator :
  all_burst_windows_independent_for polynomial = all_burst_windows_are_independent.
Proof. vm_compute. reflexivity. Qed.

(** 0xA001 is the reflected CRC-16/ARC generator.  Run through the same
    32-bit register it is a degree-16 generator, and 32 window vectors
    cannot be independent in a 16-dimensional image.  So the answer is no:
    the check does not pass for just any polynomial. *)
Example a_degree_sixteen_generator_fails_the_same_check :
  all_burst_windows_independent_for 40961 = false.
Proof. vm_compute. reflexivity. Qed.

(** Nor for a nonsense one. *)
Example the_zero_generator_fails_the_same_check :
  all_burst_windows_independent_for 0 = false.
Proof. vm_compute. reflexivity. Qed.

(** ** From independence to theorems about crc32

    WHAT THIS SECTION IS FOR.  Above, "every burst of at most 32 bits is
    detected" is only a boolean that evaluated to [true], and the step from
    it to a statement about [crc32] rested on three lemmas nobody had
    written -- window decomposition, correctness of the Gaussian
    elimination, and factoring whole bytes out of a window.  This section
    supplies all three, and the middle one is discharged in a way the
    original plan did not consider: the elimination is NOT proved correct,
    it is demoted to a SEARCH whose output is checked.  A search that
    returns a wrong inverse cannot produce a wrong theorem, only a failed
    check.  That trade -- verify the checker, distrust the searcher -- is
    what makes ~450 lines enough where proving Gauss-Jordan correct would
    have taken far more. *)

(* ==================================================================== *)
(*  Part 1: a mask-indexed XOR combination, and its algebra.            *)
(* ==================================================================== *)

(** WHY THE BRANCH IS INSIDE THE XOR AND NOT AROUND THE RECURSION.  The
    obvious shape,

      if N.testbit mask m then N.lxor (vector_at m) (xor_select rest ...)
                          else xor_select rest ...

    mentions the recursive call TWICE.  With a symbolic mask neither
    branch reduces, so a 32-element index list denotes a term with 2^32
    leaves once sharing is lost, and kernel conversion on it does not
    terminate in any useful time (measured: Qed still running after four
    minutes on a lemma whose elaboration took 0.0 s).  Keeping exactly one
    recursive occurrence makes the term linear.  This is a property of the
    DEFINITION, not of the proofs, which is why it is recorded here. *)
Fixpoint xor_select (indices : list nat) (mask : word) (vector_at : nat -> word) : word :=
  match indices with
  | [] => 0
  | m :: rest =>
      N.lxor (if N.testbit mask (N.of_nat m) then vector_at m else 0)
             (xor_select rest mask vector_at)
  end.

Lemma xor_select_app :
  forall left right mask vector_at,
    xor_select (left ++ right) mask vector_at
      = N.lxor (xor_select left mask vector_at) (xor_select right mask vector_at).
Proof.
  induction left as [| m rest IH]; intros right mask vector_at.
  - cbn [app xor_select]. rewrite N.lxor_0_l. reflexivity.
  - cbn [app xor_select]. rewrite IH.
    apply N.bits_inj; intro i. rewrite !N.lxor_spec. btauto.
Qed.

Lemma xor_select_singleton :
  forall m mask vector_at,
    xor_select [m] mask vector_at
      = (if N.testbit mask (N.of_nat m) then vector_at m else 0).
Proof.
  intros m mask vector_at. cbn [xor_select]. apply N.lxor_0_r.
Qed.

Lemma xor_select_linear_in_the_mask :
  forall indices a b vector_at,
    xor_select indices (N.lxor a b) vector_at
      = N.lxor (xor_select indices a vector_at) (xor_select indices b vector_at).
Proof.
  induction indices as [| m rest IH]; intros a b vector_at; [reflexivity |].
  cbn [xor_select]. rewrite N.lxor_spec, IH.
  destruct (N.testbit a (N.of_nat m)), (N.testbit b (N.of_nat m));
    cbn [xorb]; apply N.bits_inj; intro i; rewrite !N.lxor_spec, ?N.bits_0; btauto.
Qed.

Lemma xor_select_of_the_zero_mask :
  forall indices vector_at, xor_select indices 0 vector_at = 0.
Proof.
  induction indices as [| m rest IH]; intro vector_at; [reflexivity |].
  cbn [xor_select]. rewrite N.bits_0, IH. reflexivity.
Qed.

Lemma xor_select_extensional :
  forall indices mask f g,
    (forall m, In m indices -> f m = g m) ->
    xor_select indices mask f = xor_select indices mask g.
Proof.
  induction indices as [| m rest IH]; intros mask f g Hagree; [reflexivity |].
  cbn [xor_select]. rewrite (Hagree m (or_introl eq_refl)).
  rewrite (IH mask f g); [reflexivity |].
  intros k Hin. apply Hagree. right. exact Hin.
Qed.

(** A linear map slides through a selection: this is what lets a fact about
    32 basis vectors decide all 2^32 masks. *)
Lemma xor_select_push_linear :
  forall (h : word -> word) indices mask vector_at,
    h 0 = 0 ->
    (forall a b, h (N.lxor a b) = N.lxor (h a) (h b)) ->
    h (xor_select indices mask vector_at)
      = xor_select indices mask (fun m => h (vector_at m)).
Proof.
  intros h indices mask vector_at Hzero Hlinear.
  induction indices as [| m rest IH]; [exact Hzero |].
  cbn [xor_select]. rewrite Hlinear, IH.
  destruct (N.testbit mask (N.of_nat m)); [reflexivity |].
  rewrite Hzero. reflexivity.
Qed.

(** Linearity alone forces a map to send 0 to 0, so no development below
    has to prove that twice. *)
Lemma a_linear_map_sends_zero_to_zero :
  forall h : word -> word,
    (forall a b, h (N.lxor a b) = N.lxor (h a) (h b)) -> h 0 = 0.
Proof.
  intros h Hlinear. pose proof (Hlinear 0 0) as Hzero.
  change (N.lxor 0 0) with 0 in Hzero.
  rewrite N.lxor_nilpotent in Hzero. exact Hzero.
Qed.

(* ==================================================================== *)
(*  Part 2: every 32-bit word IS the selection of its own bits.         *)
(* ==================================================================== *)

Lemma split_off_the_top_bit :
  forall mask k,
    N.land mask (N.ones (N.succ k))
      = N.lxor (N.land mask (N.ones k)) (if N.testbit mask k then 2 ^ k else 0).
Proof.
  intros mask k. apply N.bits_inj; intro i.
  rewrite N.lxor_spec, !N.land_spec.
  destruct (N.lt_trichotomy i k) as [Hlt | [Heq | Hgt]].
  - rewrite (N.ones_spec_low k i Hlt).
    rewrite (N.ones_spec_low (N.succ k) i) by lia.
    destruct (N.testbit mask k); [rewrite N.pow2_bits_eqb | rewrite N.bits_0].
    + replace (k =? i) with false by (symmetry; apply N.eqb_neq; lia).
      btauto.
    + btauto.
  - subst i. rewrite (N.ones_spec_high k k) by lia.
    rewrite (N.ones_spec_low (N.succ k) k) by lia.
    destruct (N.testbit mask k); [rewrite N.pow2_bits_eqb | rewrite N.bits_0].
    + rewrite N.eqb_refl. btauto.
    + btauto.
  - rewrite (N.ones_spec_high k i) by lia.
    rewrite (N.ones_spec_high (N.succ k) i) by lia.
    destruct (N.testbit mask k); [rewrite N.pow2_bits_eqb | rewrite N.bits_0].
    + replace (k =? i) with false by (symmetry; apply N.eqb_neq; lia).
      btauto.
    + btauto.
Qed.

Lemma xor_select_of_the_powers_of_two :
  forall k mask,
    xor_select (seq 0 k) mask (fun m => 2 ^ N.of_nat m)
      = N.land mask (N.ones (N.of_nat k)).
Proof.
  induction k as [| k IH]; intro mask.
  - cbn [seq xor_select]. cbn [N.of_nat].
    replace (N.ones 0) with 0 by reflexivity.
    rewrite N.land_0_r. reflexivity.
  - rewrite seq_S, Nat.add_0_l, xor_select_app, IH, xor_select_singleton.
    rewrite Nat2N.inj_succ, split_off_the_top_bit. reflexivity.
Qed.

Lemma a_word_is_the_selection_of_its_own_bits :
  forall mask,
    mask < 2 ^ 32 ->
    mask = xor_select (seq 0 32) mask (fun m => 2 ^ N.of_nat m).
Proof.
  intros mask Hbound.
  rewrite xor_select_of_the_powers_of_two.
  replace (N.of_nat 32) with 32 by reflexivity.
  rewrite N.land_ones, N.mod_small by exact Hbound. reflexivity.
Qed.

(** A linear map on 32-bit words is determined by its 32 basis images. *)
Lemma a_linear_map_is_its_basis_images :
  forall (h : word -> word) mask,
    (forall a b, h (N.lxor a b) = N.lxor (h a) (h b)) ->
    mask < 2 ^ 32 ->
    h mask = xor_select (seq 0 32) mask (fun m => h (2 ^ N.of_nat m)).
Proof.
  intros h mask Hlinear Hbound.
  transitivity (h (xor_select (seq 0 32) mask (fun m => 2 ^ N.of_nat m))).
  - f_equal. apply a_word_is_the_selection_of_its_own_bits. exact Hbound.
  - apply xor_select_push_linear;
      [apply a_linear_map_sends_zero_to_zero, Hlinear | exact Hlinear].
Qed.

(* ==================================================================== *)
(*  Part 3: a CHECKED inverse certificate, replacing trust in the       *)
(*  Gaussian elimination.                                               *)
(* ==================================================================== *)

(** [apply_rows mask rows] is the row vector [mask] times the matrix whose
    rows are [rows]: the XOR of the rows the set bits select. *)
Definition apply_rows (mask : word) (rows : list word) : word :=
  xor_select (seq 0 32) mask (fun m => nth m rows 0).

Lemma apply_rows_linear :
  forall a b rows,
    apply_rows (N.lxor a b) rows = N.lxor (apply_rows a rows) (apply_rows b rows).
Proof. intros a b rows. apply xor_select_linear_in_the_mask. Qed.

Lemma apply_rows_of_zero : forall rows, apply_rows 0 rows = 0.
Proof. intro rows. apply xor_select_of_the_zero_mask. Qed.

Lemma nth_of_a_mapped_seq :
  forall (f : nat -> word) k m d,
    (m < k)%nat -> nth m (map f (seq 0 k)) d = f m.
Proof.
  intros f k m d Hm.
  rewrite (nth_indep _ d (f 0%nat)) by (rewrite length_map, length_seq; lia).
  rewrite map_nth, seq_nth by lia. reflexivity.
Qed.

(** The certificate.  [inverse] is a right inverse of [rows], checked on
    all 32 basis vectors -- 32 evaluations, no search trusted.  FINDING an
    inverse is a search (Part 4); this is the CHECK, and only the check is
    load bearing. *)
Definition inverse_certificate_is_valid (rows inverse : list word) : bool :=
  forallb
    (fun i => N.eqb (apply_rows (apply_rows (2 ^ N.of_nat i) rows) inverse) (2 ^ N.of_nat i))
    (seq 0 32).

Definition round_trip_through (rows inverse : list word) (w : word) : word :=
  apply_rows (apply_rows w rows) inverse.

Lemma round_trip_through_linear :
  forall rows inverse a b,
    round_trip_through rows inverse (N.lxor a b)
      = N.lxor (round_trip_through rows inverse a) (round_trip_through rows inverse b).
Proof.
  intros rows inverse a b. unfold round_trip_through.
  rewrite !apply_rows_linear. reflexivity.
Qed.

Lemma a_valid_certificate_fixes_the_basis :
  forall rows inverse m,
    inverse_certificate_is_valid rows inverse = true ->
    In m (seq 0 32) ->
    round_trip_through rows inverse (2 ^ N.of_nat m) = 2 ^ N.of_nat m.
Proof.
  intros rows inverse m Hcertificate Hin.
  apply N.eqb_eq. exact (proj1 (forallb_forall _ _) Hcertificate m Hin).
Qed.

Lemma certified_rows_have_a_trivial_kernel :
  forall rows inverse mask,
    inverse_certificate_is_valid rows inverse = true ->
    mask < 2 ^ 32 ->
    apply_rows mask rows = 0 ->
    mask = 0.
Proof.
  intros rows inverse mask Hcertificate Hbound Hkernel.
  assert (Hidentity : round_trip_through rows inverse mask = mask).
  { transitivity (xor_select (seq 0 32) mask
                    (fun m => round_trip_through rows inverse (2 ^ N.of_nat m))).
    - apply (a_linear_map_is_its_basis_images (round_trip_through rows inverse) mask
               (round_trip_through_linear rows inverse) Hbound).
    - transitivity (xor_select (seq 0 32) mask (fun m => 2 ^ N.of_nat m)).
      + apply xor_select_extensional. intros m Hin.
        apply a_valid_certificate_fixes_the_basis; assumption.
      + symmetry. apply a_word_is_the_selection_of_its_own_bits. exact Hbound. }
  rewrite <- Hidentity. unfold round_trip_through.
  rewrite Hkernel, apply_rows_of_zero. reflexivity.
Qed.

(** The form every use below takes: a linear map whose matrix carries a
    valid certificate is injective on 32-bit words. *)
Lemma a_certified_linear_map_is_injective :
  forall (h : word -> word) inverse mask,
    (forall a b, h (N.lxor a b) = N.lxor (h a) (h b)) ->
    inverse_certificate_is_valid (map (fun i => h (2 ^ N.of_nat i)) (seq 0 32)) inverse = true ->
    mask < 2 ^ 32 ->
    h mask = 0 ->
    mask = 0.
Proof.
  intros h inverse mask Hlinear Hcertificate Hbound Himage.
  apply (certified_rows_have_a_trivial_kernel
           (map (fun i => h (2 ^ N.of_nat i)) (seq 0 32)) inverse mask Hcertificate Hbound).
  unfold apply_rows.
  transitivity (xor_select (seq 0 32) mask (fun m => h (2 ^ N.of_nat m))).
  - apply xor_select_extensional. intros m Hin. apply in_seq in Hin.
    apply nth_of_a_mapped_seq. lia.
  - rewrite <- (a_linear_map_is_its_basis_images h mask Hlinear Hbound). exact Himage.
Qed.

(* ==================================================================== *)
(*  Part 4: the UNVERIFIED search for a certificate.                    *)
(* ==================================================================== *)

(** Gauss-Jordan over GF(2) on 32 rows augmented with the identity.  It is
    NOT proved correct and does not need to be: nothing downstream trusts
    it.  A bug here can only make [inverse_certificate_is_valid] compute to
    [false], which makes the lemmas below fail to compile.  That is the
    whole point -- the debt this file used to register as "correctness of
    the Gaussian elimination" is discharged by REMOVING the trust, not by
    verifying the search. *)

Fixpoint extract_pivot (column : nat) (rows : list (word * word))
  : option ((word * word) * list (word * word)) :=
  match rows with
  | [] => None
  | row :: rest =>
      if N.testbit (fst row) (N.of_nat column)
      then Some (row, rest)
      else match extract_pivot column rest with
           | None => None
           | Some (pivot, others) => Some (pivot, row :: others)
           end
  end.

Definition eliminate_column (column : nat) (pivot row : word * word) : word * word :=
  if N.testbit (fst row) (N.of_nat column)
  then (N.lxor (fst row) (fst pivot), N.lxor (snd row) (snd pivot))
  else row.

Fixpoint forward_eliminate (columns : list nat) (rows : list (word * word))
  : list (nat * (word * word)) :=
  match columns with
  | [] => []
  | column :: rest =>
      match extract_pivot column rows with
      | None => []
      | Some (pivot, others) =>
          (column, pivot)
            :: forward_eliminate rest (map (eliminate_column column pivot) others)
      end
  end.

Fixpoint back_substitute (pivots : list (nat * (word * word)))
  : list (nat * (word * word)) :=
  match pivots with
  | [] => []
  | (column, row) :: rest =>
      let solved := back_substitute rest in
      let reduced :=
        fold_left (fun accumulator entry =>
                     eliminate_column (fst entry) (snd entry) accumulator)
                  solved row in
      (column, reduced) :: solved
  end.

Definition search_for_an_inverse (rows : list word) : list word :=
  let augmented := map (fun i => (nth i rows 0, 2 ^ N.of_nat i)) (seq 0 32) in
  let solved := back_substitute (forward_eliminate (seq 0 32) augmented) in
  map (fun column =>
         match find (fun entry => Nat.eqb (fst entry) column) solved with
         | Some entry => snd (snd entry)
         | None => 0
         end)
      (seq 0 32).

(** ANTI-VACUITY for the CHECKER (not for the search).  A checker that says
    "valid" for everything would make every theorem below empty, and this
    project has shipped exactly that kind of check before. *)

Example the_certificate_check_rejects_a_dependent_matrix :
  inverse_certificate_is_valid [1; 2; 3] (search_for_an_inverse [1; 2; 3]) = false.
Proof. vm_compute. reflexivity. Qed.

Example the_certificate_check_rejects_a_wrong_inverse :
  inverse_certificate_is_valid
    (burst_window_vectors 32 0)
    (map (fun w => N.lxor w 1) (search_for_an_inverse (burst_window_vectors 32 0))) = false.
Proof. vm_compute. reflexivity. Qed.

(* ==================================================================== *)
(*  Part 5: the bytes of a burst, and the image of a burst.             *)
(* ==================================================================== *)

Definition byte_at (value : N) (index : nat) : byte :=
  N.land (N.shiftr value (8 * N.of_nat index)) 255.

(** How many bytes a 32-bit window touches when it starts [r] bits into the
    first one.  This is [burst_window_vectors]'s [last_byte] plus one, and
    the computed check below is what ties the two together. *)
Definition window_byte_count (r : nat) : nat := S (Nat.div (r + 31) 8).

(** The error pattern of a burst: the 32-bit [mask] laid down starting at
    bit [r] of the first byte.  Bit numbering is the CRC's own -- least
    significant bit of each byte first -- which is why placing the mask is
    a plain left shift. *)
Definition bytes_of_width (byte_count : nat) (value : N) : list byte :=
  map (byte_at value) (seq 0 byte_count).

Definition window_bytes (r : nat) (mask : word) : list byte :=
  bytes_of_width (window_byte_count r) (N.shiftl mask (N.of_nat r)).

(** Two concrete windows, so the definition is legible rather than merely
    correct: at offset 0 a 32-bit burst occupies four bytes, and at offset 3
    it straddles five. *)
Example a_burst_at_offset_zero_occupies_four_bytes :
  window_bytes 0 4294967295 = [255; 255; 255; 255].
Proof. vm_compute. reflexivity. Qed.

Example a_burst_at_offset_three_straddles_five_bytes :
  window_bytes 3 (2 ^ 31) = [0; 0; 0; 0; 4].
Proof. vm_compute. reflexivity. Qed.

Lemma window_bytes_length :
  forall r mask, length (window_bytes r mask) = window_byte_count r.
Proof.
  intros r mask. unfold window_bytes, bytes_of_width.
  rewrite length_map, length_seq. reflexivity.
Qed.

Lemma byte_at_linear :
  forall x y index, byte_at (N.lxor x y) index = N.lxor (byte_at x index) (byte_at y index).
Proof.
  intros x y index. unfold byte_at.
  rewrite N.shiftr_lxor, land_lxor_distribute. reflexivity.
Qed.

Lemma xor_messages_of_two_maps :
  forall (f g : nat -> byte) l,
    xor_messages (map f l) (map g l) = map (fun i => N.lxor (f i) (g i)) l.
Proof.
  intros f g l. induction l as [| i rest IH]; [reflexivity |].
  cbn [map xor_messages]. rewrite IH. reflexivity.
Qed.

Lemma window_bytes_linear :
  forall r a b,
    window_bytes r (N.lxor a b)
      = xor_messages (window_bytes r a) (window_bytes r b).
Proof.
  intros r a b. unfold window_bytes, bytes_of_width.
  rewrite xor_messages_of_two_maps, N.shiftl_lxor.
  apply map_ext. intro index. apply byte_at_linear.
Qed.

Definition burst_image (r : nat) (mask : word) : word :=
  raw_update 0 (window_bytes r mask).

Lemma burst_image_linear :
  forall r a b, burst_image r (N.lxor a b) = N.lxor (burst_image r a) (burst_image r b).
Proof.
  intros r a b. unfold burst_image. rewrite window_bytes_linear.
  transitivity (raw_update (N.lxor 0 0)
                  (xor_messages (window_bytes r a) (window_bytes r b))).
  - reflexivity.
  - apply raw_update_linear. rewrite !window_bytes_length. reflexivity.
Qed.

(** The bridge's first link: [burst_window_vectors], whose formula was
    derived by hand, really is the image of the corresponding single-bit
    error under the CRC.  All 8 alignments crossed with all 32 positions,
    machine-checked -- not sampled. *)
Definition the_burst_basis_matches_at (r : nat) : bool :=
  forallb (fun m => N.eqb (burst_image r (2 ^ N.of_nat m))
                          (nth m (burst_window_vectors 32 r) 0))
          (seq 0 32).

Lemma the_burst_basis_matches_everywhere :
  forallb the_burst_basis_matches_at (seq 0 8) = true.
Proof. vm_compute. reflexivity. Qed.

Lemma burst_basis_is_the_window_vector :
  forall r m,
    (r < 8)%nat -> (m < 32)%nat ->
    burst_image r (2 ^ N.of_nat m) = nth m (burst_window_vectors 32 r) 0.
Proof.
  intros r m Hr Hm.
  pose proof the_burst_basis_matches_everywhere as Hcheck.
  rewrite forallb_forall in Hcheck.
  specialize (Hcheck r ltac:(apply in_seq; lia)).
  unfold the_burst_basis_matches_at in Hcheck.
  rewrite forallb_forall in Hcheck.
  specialize (Hcheck m ltac:(apply in_seq; lia)).
  apply N.eqb_eq. exact Hcheck.
Qed.

Lemma burst_image_is_the_window_matrix :
  forall r mask,
    (r < 8)%nat -> mask < 2 ^ 32 ->
    burst_image r mask = apply_rows mask (burst_window_vectors 32 r).
Proof.
  intros r mask Hr Hbound.
  transitivity (xor_select (seq 0 32) mask (fun m => burst_image r (2 ^ N.of_nat m))).
  - apply (a_linear_map_is_its_basis_images (burst_image r) mask
             (burst_image_linear r) Hbound).
  - unfold apply_rows. apply xor_select_extensional.
    intros m Hin. apply in_seq in Hin.
    apply burst_basis_is_the_window_vector; lia.
Qed.

(* ==================================================================== *)
(*  Part 6: burst detection, now a THEOREM about crc32.                 *)
(* ==================================================================== *)

Definition burst_window_inverse (r : nat) : list word :=
  search_for_an_inverse (burst_window_vectors 32 r).

Definition the_burst_window_is_certified_at (r : nat) : bool :=
  inverse_certificate_is_valid (burst_window_vectors 32 r) (burst_window_inverse r).

(** The [forallb] stays in the open here for the same reason as the zero
    padding one below: see the note there. *)
Lemma every_burst_window_is_certified :
  forallb the_burst_window_is_certified_at (seq 0 8) = true.
Proof. vm_compute. reflexivity. Qed.

Lemma the_burst_window_certificate_holds :
  forall r, (r < 8)%nat -> the_burst_window_is_certified_at r = true.
Proof.
  intros r Hr.
  pose proof every_burst_window_is_certified as Hcheck.
  rewrite forallb_forall in Hcheck.
  exact (Hcheck r ltac:(apply in_seq; lia)).
Qed.

(** 32 IS TIGHT, and here that is a WITNESS rather than a rank argument.
    A certificate can only ever speak about 32 rows, so widening the window
    to 33 is outside what this machinery can refute; what it CAN do is hand
    over an undetected 33-bit burst and let [crc32] be evaluated on it.

    The witness is computed, not guessed: the certificate inverts the first
    32 window vectors, so applying it to the 33rd returns the combination
    of the first 32 that equals it.  Setting that combination together with
    bit 32 gives a pattern whose image is zero by construction -- and then
    the [crc32] equality below is checked by evaluation, which owes the
    construction nothing. *)
Definition undetected_thirty_three_bit_pattern : N :=
  let vectors := burst_window_vectors 33 0 in
  N.lxor (apply_rows (nth 32 vectors 0) (search_for_an_inverse (firstn 32 vectors)))
         (2 ^ 32).

Example the_thirty_three_bit_witness_is_a_nonzero_burst :
  undetected_thirty_three_bit_pattern <> 0
  /\ undetected_thirty_three_bit_pattern < 2 ^ 33.
Proof. vm_compute. split; [discriminate | reflexivity]. Qed.

Example a_thirty_three_bit_burst_escapes_detection :
  raw_update 0 (bytes_of_width 5 undetected_thirty_three_bit_pattern) = 0.
Proof. vm_compute. reflexivity. Qed.

Example two_messages_differing_in_thirty_three_bits_share_a_crc :
  crc32 (bytes_of_width 5 0)
    = crc32 (bytes_of_width 5 undetected_thirty_three_bit_pattern).
Proof. vm_compute. reflexivity. Qed.

(** And the generator is load bearing here as well: run the same search and
    check against the reflected CRC-16/ARC polynomial and it fails. *)
Example a_degree_sixteen_generator_has_no_certificate :
  inverse_certificate_is_valid (burst_window_vectors_for 40961 32 0)
                               (search_for_an_inverse (burst_window_vectors_for 40961 32 0))
    = false.
Proof. vm_compute. reflexivity. Qed.

(** An error pattern is a BURST of at most 32 bits when every corrupted bit
    lies inside one window of 32 consecutive bit positions: [leading] whole
    untouched bytes, then [r] untouched bits, then the window, then
    untouched bytes.  [mask] is the corruption inside the window, and it is
    arbitrary -- this is not "one bit" or "two bits", it is any of the
    2^32 - 1 nonzero patterns. *)
Definition burst_error (leading r : nat) (mask : word) (trailing : nat) : list byte :=
  zero_bytes leading ++ window_bytes r mask ++ zero_bytes trailing.

Theorem every_burst_error_of_at_most_32_bits_is_detected :
  forall leading r mask trailing,
    (r < 8)%nat ->
    mask < 2 ^ 32 ->
    mask <> 0 ->
    raw_update 0 (burst_error leading r mask trailing) <> 0.
Proof.
  intros leading r mask trailing Hr Hbound Hnonzero.
  unfold burst_error.
  rewrite raw_update_append, raw_update_zero_bytes, advance_iterate_of_zero.
  rewrite raw_update_append, raw_update_zero_bytes.
  change (raw_update 0 (window_bytes r mask)) with (burst_image r mask).
  apply advance_iterate_preserves_nonzero.
  - unfold burst_image. apply raw_update_bounded. reflexivity.
  - intro Himage. apply Hnonzero.
    apply (certified_rows_have_a_trivial_kernel (burst_window_vectors 32 r)
             (burst_window_inverse r) mask
             (the_burst_window_certificate_holds r Hr) Hbound).
    rewrite <- burst_image_is_the_window_matrix by assumption. exact Himage.
Qed.

(** The form an engineer wants: corrupt ANY message with ANY burst of at
    most 32 bits, anywhere in it, and the CRC changes. *)

Lemma xor_messages_length_of_equals :
  forall a b, length a = length b -> length (xor_messages a b) = length a.
Proof.
  induction a as [| x rest IH]; intros b Hlength; [reflexivity |].
  destruct b as [| y brest]; [cbn [length] in Hlength; lia |].
  cbn [xor_messages length]. rewrite IH; [reflexivity |].
  cbn [length] in Hlength. lia.
Qed.

Lemma xor_messages_is_involutive :
  forall m e, length m = length e -> xor_messages m (xor_messages m e) = e.
Proof.
  induction m as [| x rest IH]; intros e Hlength.
  - destruct e; [reflexivity | cbn [length] in Hlength; lia].
  - destruct e as [| y erest]; [cbn [length] in Hlength; lia |].
    cbn [xor_messages]. rewrite lxor_self_cancel, IH; [reflexivity |].
    cbn [length] in Hlength. lia.
Qed.

Lemma burst_error_length :
  forall leading r mask trailing,
    length (burst_error leading r mask trailing)
      = (leading + (window_byte_count r + trailing))%nat.
Proof.
  intros leading r mask trailing. unfold burst_error, zero_bytes.
  rewrite !length_app, !repeat_length, window_bytes_length. reflexivity.
Qed.

Corollary corrupting_a_message_with_a_burst_of_at_most_32_bits_changes_the_crc :
  forall message leading r mask trailing,
    length message = (leading + (window_byte_count r + trailing))%nat ->
    (r < 8)%nat ->
    mask < 2 ^ 32 ->
    mask <> 0 ->
    crc32 message <> crc32 (xor_messages message (burst_error leading r mask trailing)).
Proof.
  intros message leading r mask trailing Hlength Hr Hbound Hnonzero Hequal.
  assert (Hpattern : length message = length (burst_error leading r mask trailing))
    by (rewrite burst_error_length; exact Hlength).
  apply crc32_equal_iff_error_pattern_undetected in Hequal;
    [| symmetry; apply xor_messages_length_of_equals; exact Hpattern].
  rewrite xor_messages_is_involutive in Hequal by exact Hpattern.
  exact (every_burst_error_of_at_most_32_bits_is_detected
           leading r mask trailing Hr Hbound Hnonzero Hequal).
Qed.

(* ==================================================================== *)
(*  Part 7: zero padding, the positive half of the dichotomy.           *)
(* ==================================================================== *)

Lemma advance_iterate_linear :
  forall k a b,
    advance_iterate k (N.lxor a b) = N.lxor (advance_iterate k a) (advance_iterate k b).
Proof.
  induction k as [| k IH]; intros a b; [reflexivity |].
  cbn [advance_iterate]. rewrite advance_linear. apply IH.
Qed.

(** Appending [k] zero bytes leaves the register alone exactly when this
    map kills it, so "padding is visible" is "this map is injective". *)
Definition zero_padding_defect (k : nat) (register : word) : word :=
  N.lxor (advance_iterate k register) register.

Lemma zero_padding_defect_linear :
  forall k a b,
    zero_padding_defect k (N.lxor a b)
      = N.lxor (zero_padding_defect k a) (zero_padding_defect k b).
Proof.
  intros k a b. unfold zero_padding_defect. rewrite advance_iterate_linear.
  apply N.bits_inj; intro i. rewrite !N.lxor_spec. btauto.
Qed.

Definition zero_padding_rows (k : nat) : list word :=
  map (fun i => zero_padding_defect k (2 ^ N.of_nat i)) (seq 0 32).

Definition zero_padding_inverse (k : nat) : list word :=
  search_for_an_inverse (zero_padding_rows k).

Definition zero_padding_is_certified_at (k : nat) : bool :=
  inverse_certificate_is_valid (zero_padding_rows k) (zero_padding_inverse k).

(** Stated with the [forallb] in the open on purpose.  Hiding it behind a
    named constant makes the kernel, at the moment the constant has to be
    seen through, choose to REDUCE the 64-fold [forallb] with its ordinary
    evaluator instead of unfolding the constant -- 70 seconds of Qed for a
    check [vm_compute] performs in 0.75.  Measured 2026-08-20. *)
Lemma zero_padding_is_certified_up_to_64_bytes :
  forallb (fun k => zero_padding_is_certified_at (S k)) (seq 0 64) = true.
Proof. vm_compute. reflexivity. Qed.

Lemma the_zero_padding_certificate_holds :
  forall k, (1 <= k <= 64)%nat -> zero_padding_is_certified_at k = true.
Proof.
  intros k Hk. destruct k as [| k']; [lia |].
  pose proof zero_padding_is_certified_up_to_64_bytes as Hcheck.
  rewrite forallb_forall in Hcheck.
  exact (Hcheck k' ltac:(apply in_seq; lia)).
Qed.

Theorem appending_up_to_64_zero_bytes_changes_the_register :
  forall k register,
    (1 <= k <= 64)%nat ->
    register < 2 ^ 32 ->
    register <> 0 ->
    advance_iterate k register <> register.
Proof.
  intros k register Hk Hbound Hnonzero Hfixed.
  apply Hnonzero.
  destruct k as [| k']; [lia |].
  apply (a_certified_linear_map_is_injective (zero_padding_defect (S k'))
           (zero_padding_inverse (S k')) register (zero_padding_defect_linear (S k'))).
  - exact (the_zero_padding_certificate_holds (S k') ltac:(lia)).
  - exact Hbound.
  - unfold zero_padding_defect. rewrite Hfixed. apply N.lxor_nilpotent.
Qed.

(** The dichotomy is now complete.  The negative half
    ([trailing_zero_bytes_are_invisible_when_the_register_is_zero]) says
    padding is invisible when the running register has reached zero; this
    says that is the ONLY way it can be, for up to 64 bytes of padding. *)
Corollary appending_up_to_64_zero_bytes_changes_the_crc :
  forall message k,
    (1 <= k <= 64)%nat ->
    raw_update (complement 0) message <> 0 ->
    crc32 (message ++ zero_bytes k) <> crc32 message.
Proof.
  intros message k Hk Hregister Hequal.
  unfold crc32 in Hequal.
  rewrite raw_update_append, raw_update_zero_bytes in Hequal.
  unfold complement in Hequal at 1 2.
  apply lxor_cancel_right in Hequal.
  apply (appending_up_to_64_zero_bytes_changes_the_register k
           (raw_update (complement 0) message) Hk); [| exact Hregister | exact Hequal].
  apply raw_update_bounded. reflexivity.
Qed.

(** ** REGISTER OF WHAT IS *NOT* PROVED

    Stated here, in the artefact itself, rather than left to a reader's
    assumption.  In this project claiming more than was established is a
    worse failure than establishing less: a differential that samples is
    honest about sampling, but a theorem name that promises a universal and
    delivers a spot check corrupts every later decision that leans on it.

    PROVED, universally quantified, no sampling:
      - crc32_difference_is_the_error_pattern / ..._equal_iff_...:
        for equal-length messages, detection depends ONLY on the XOR
        difference, never on the underlying data.
      - every_single_bit_flip_is_detected and
        flipping_one_bit_of_any_message_changes_the_crc: ANY single bit,
        ANY byte, ANY message length, ANY amount of data before or after.
      - every_burst_error_of_at_most_32_bits_is_detected and
        corrupting_a_message_with_a_burst_of_at_most_32_bits_changes_the_crc:
        ANY corruption confined to 32 consecutive bit positions, at ANY
        alignment, anywhere in ANY message, is detected.  This was
        "COMPUTED but NOT BRIDGED" until 2026-08-20; the three lemmas that
        were missing are burst_image_is_the_window_matrix (decomposition),
        certified_rows_have_a_trivial_kernel (which REPLACES correctness of
        the Gaussian elimination with a checked certificate) and
        advance_iterate_preserves_nonzero applied in
        every_burst_error_of_at_most_32_bits_is_detected (factoring whole
        trailing bytes out).  The independence checker above is now
        corroboration, not evidence: nothing depends on it.
      - appending_up_to_64_zero_bytes_changes_the_register and
        appending_up_to_64_zero_bytes_changes_the_crc: for 1..64 zero
        bytes, padding is invisible ONLY when the running register has
        already reached zero.  Together with the negative theorem below
        this is a dichotomy, not two one-sided remarks.
      - advance_injective: absorbing a zero byte is a bijection on 32-bit
        registers, so trailing data can never mask an error.
      - trailing_zero_bytes_are_invisible_when_the_register_is_zero: a
        NEGATIVE result, see below.

    32 IS TIGHT, and by witness rather than by rank argument:
    two_messages_differing_in_thirty_three_bits_share_a_crc exhibits two
    five-byte messages whose difference spans 33 consecutive bit positions
    and whose CRCs are equal.  The witness is CONSTRUCTED by the same
    certificate machinery and then CHECKED by evaluating crc32, so the
    construction is not trusted.

    COMPUTED but NOT BRIDGED to a theorem about crc32:
      - nothing in the burst family any more.  What remains computed-only
        is the independence checker's own verdicts
        (all_burst_windows_are_independent,
        zero_padding_visible_up_to_64_bytes and the generator comparisons),
        kept as a second opinion produced by a different algorithm.  No
        theorem below depends on them.

    NOT ATTEMPTED, and why:
      - Zero padding beyond 64 bytes.  The certificate is checked for
        1..64 only; k = 65 is neither proved nor disproved here.  Nothing
        in ashdb pads beyond a footer, and every structure carries an
        explicit length.
      - The 2^-32 counting statement ("an error pattern that is not a
        burst still escapes with probability 2^-32").  The machinery for it
        now exists -- it needs surjectivity of the last four bytes onto the
        register, which is the same certificate argument -- but it is a
        statement about a DISTRIBUTION of corruptions, and this file has no
        distribution in it.  Left undone deliberately.
      - Two-bit errors / Hamming distance bounds.  True for CRC-32 only
        below a message-length threshold; establishing the threshold needs
        the polynomial factorisation, which this development does not build.
      - Block reordering, duplication, replay.  The difference between the
        original and the corrupted message is not confined to a burst, so
        no structural guarantee applies.
      - Truncation.  Shortening a message changes its length, so the
        equal-length reduction does not apply at all and there is no CRC-
        only guarantee to prove.  What IS proved is the negative result
        above: for the messages whose running register reaches zero,
        appending zero bytes is INVISIBLE.  ashdb does not depend on the
        CRC for this -- every on-disk structure carries an explicit length
        (DESIGN.md 3b, 3c) -- and that theorem is why the length field is
        load-bearing rather than redundant. *)
