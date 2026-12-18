(** * Varint --- machine-checked model of ashdb's LEB128 varint codec.

    Models [src/varint.rs] ([encode_u64] / [decode_u64]).  The binding to
    the Rust implementation is [extraction-oracle]
    (the session contract section 3): this file is extracted to OCaml,
    the extracted code is compiled into an oracle executable, and the
    oracle is diffed byte-for-byte against the Rust on a large corpus by
    [tests/varint_differential.rs].  The theorems below are therefore
    properties OF THE FORMAT; the differential is what makes them
    properties of the code.

    Deliberate modelling choice: the Rust computes with bitwise operators
    ([&], [|], [<<], [>>]) while this model computes with division,
    modulo, addition and multiplication.  The two are pointwise equal, but
    stating the model arithmetically (a) makes the proofs arithmetic
    rather than bit-fiddling and (b) keeps the oracle an INDEPENDENT
    implementation, so a shared mistake is much less likely than it would
    be with a transliteration.  Independence is the whole value of a
    differential. *)

From Stdlib Require Import NArith.NArith.
From Stdlib Require Import Lists.List.
From Stdlib Require Import Arith.PeanoNat.
From Stdlib Require Import Lia.
Import ListNotations.

Local Open Scope N_scope.

(** ** Bytes and groups *)

(** [byte] is an ABBREVIATION, not a definition: as a [Definition] the
    elaborator produces [@last byte ...] on one side of a goal and
    [@last N ...] on the other, and [rewrite]'s keyed matching then fails
    on terms that are convertible but not syntactically equal. *)
Notation byte := N.

(** Every varint byte carries a 7-bit payload plus a continuation bit. *)
Definition payload_of (b : byte) : N := b mod 128.

(** Exactly the Rust [b & 0x80 != 0]: bit 7 of [b]. *)
Definition has_continuation (b : byte) : bool := negb (N.eqb ((b / 128) mod 2) 0).

(** Rust caps the encoding at ten bytes; see [rejects_as_overflow]. *)
Definition maximum_encoded_length : nat := 10.

(** ** Encoder *)

(** Fuel is a proof device only: [encode_length_le_maximum] shows ten is
    never reached for a value below 2^64, and [encode] always passes ten. *)
Fixpoint encode_with_fuel (fuel : nat) (value : N) : list byte :=
  match fuel with
  | O => []
  | S remaining_fuel =>
      let low_group := value mod 128 in
      let higher := value / 128 in
      if N.eqb higher 0
      then [low_group]
      else (128 + low_group) :: encode_with_fuel remaining_fuel higher
  end.

Definition encode (value : N) : list byte :=
  encode_with_fuel maximum_encoded_length value.

(** ** Decoder *)

(** [shift_of_index i] is the Rust [shift] variable at loop iteration [i]. *)
Definition shift_of_index (index : nat) : nat := Nat.mul 7 index.

(** [weight i = 2 ^ shift_of_index i]: the place value of group [i]. *)
Definition weight (index : nat) : N := 2 ^ N.of_nat (shift_of_index index).

(** Transliterated from the Rust guard
      [if shift > 63 || (shift == 63 && (b & 0x7f) > 1)]. *)
Definition rejects_as_overflow (index : nat) (b : byte) : bool :=
  orb (Nat.ltb 63 (shift_of_index index))
      (andb (Nat.eqb (shift_of_index index) 63) (N.ltb 1 (payload_of b))).

(** The three observable outcomes of [decode_u64], with the number of
    bytes the cursor advanced.  The Rust advances [pos] BEFORE the
    overflow check and does NOT advance it when the buffer is exhausted,
    so [consumed] is part of the observable behaviour and is diffed. *)
Inductive decode_outcome : Type :=
  | Decoded (value : N) (consumed : nat)
  | TruncatedInput (consumed : nat)
  | OverflowedU64 (consumed : nat).

Fixpoint decode_from (bytes : list byte) (index : nat) (accumulator : N)
  : decode_outcome :=
  match bytes with
  | [] => TruncatedInput index
  | b :: remaining =>
      if rejects_as_overflow index b
      then OverflowedU64 (S index)
      else
        let accumulated := accumulator + payload_of b * weight index in
        if has_continuation b
        then decode_from remaining (S index) accumulated
        else Decoded accumulated (S index)
  end.

Definition decode (bytes : list byte) : decode_outcome := decode_from bytes 0 0.

(** ** Elementary facts *)

Lemma payload_lt_128 : forall b, payload_of b < 128.
Proof. intros b. unfold payload_of. apply N.mod_lt. discriminate. Qed.

Lemma has_continuation_low : forall b, b < 128 -> has_continuation b = false.
Proof.
  intros b Hb. unfold has_continuation.
  rewrite (N.div_small b 128) by exact Hb.
  reflexivity.
Qed.

Lemma div_128_of_middle_byte : forall b, 128 <= b -> b < 256 -> b / 128 = 1.
Proof.
  intros b Hlow Hhigh.
  replace b with (1 * 128 + (b - 128)) by lia.
  rewrite N.div_add_l by discriminate.
  rewrite N.div_small by lia.
  reflexivity.
Qed.

Lemma has_continuation_high :
  forall b, 128 <= b -> b < 256 -> has_continuation b = true.
Proof.
  intros b Hlow Hhigh. unfold has_continuation.
  rewrite div_128_of_middle_byte by assumption.
  reflexivity.
Qed.

Lemma continuation_byte_shape :
  forall b, b < 256 -> has_continuation b = true -> b = 128 + payload_of b.
Proof.
  intros b Hb Hc.
  destruct (N.le_gt_cases 128 b) as [Hge | Hlt].
  - unfold payload_of. replace b with ((b - 128) + 1 * 128) at 2 by lia.
    rewrite N.Div0.mod_add. rewrite N.mod_small by lia. lia.
  - rewrite has_continuation_low in Hc by exact Hlt. discriminate.
Qed.

Lemma terminal_byte_shape :
  forall b, b < 256 -> has_continuation b = false -> b = payload_of b.
Proof.
  intros b Hb Hc.
  destruct (N.le_gt_cases 128 b) as [Hge | Hlt].
  - rewrite has_continuation_high in Hc by assumption. discriminate.
  - unfold payload_of. rewrite N.mod_small by exact Hlt. reflexivity.
Qed.

Lemma weight_zero : weight 0 = 1.
Proof. reflexivity. Qed.

Lemma weight_succ : forall index, weight (S index) = weight index * 128.
Proof.
  intros index. unfold weight, shift_of_index.
  replace (Nat.mul 7 (S index)) with (Nat.add (Nat.mul 7 index) 7) by lia.
  rewrite Nat2N.inj_add. rewrite N.pow_add_r. reflexivity.
Qed.

Lemma weight_positive : forall index, 0 < weight index.
Proof.
  intros index. unfold weight.
  assert (Hnz : 2 ^ N.of_nat (shift_of_index index) <> 0)
    by (apply N.pow_nonzero; discriminate).
  lia.
Qed.

(** Unfolding equations.  Used instead of [simpl]/[cbn], which reduce
    [128 + value mod 128] into a match on the binary representation of
    [value] and bury the goal (observed while developing this file). *)

Lemma encode_with_fuel_step :
  forall fuel value,
    encode_with_fuel (S fuel) value =
      if N.eqb (value / 128) 0
      then [value mod 128]
      else (128 + value mod 128) :: encode_with_fuel fuel (value / 128).
Proof. reflexivity. Qed.

Lemma decode_from_step :
  forall b remaining index accumulator,
    decode_from (b :: remaining) index accumulator =
      if rejects_as_overflow index b
      then OverflowedU64 (S index)
      else if has_continuation b
           then decode_from remaining (S index) (accumulator + payload_of b * weight index)
           else Decoded (accumulator + payload_of b * weight index) (S index).
Proof. reflexivity. Qed.

Lemma decode_from_nil :
  forall index accumulator, decode_from [] index accumulator = TruncatedInput index.
Proof. reflexivity. Qed.

Lemma continuation_byte_in_range :
  forall g, g < 128 -> 128 <= 128 + g /\ 128 + g < 256.
Proof. intros g Hg. split; lia. Qed.

Lemma continuation_byte_nonzero : forall g : N, 128 + g <> 0.
Proof. intros g. lia. Qed.

Lemma payload_of_continuation_byte : forall g, g < 128 -> payload_of (128 + g) = g.
Proof.
  intros g Hg. unfold payload_of.
  replace (128 + g) with (g + 1 * 128) by lia.
  rewrite N.Div0.mod_add. apply N.mod_small. exact Hg.
Qed.

(** ** Encoder: length bound and byte well-formedness *)

Lemma encode_with_fuel_length_le_fuel :
  forall fuel value, (length (encode_with_fuel fuel value) <= fuel)%nat.
Proof.
  induction fuel as [| fuel IH]; intros value; [reflexivity |].
  rewrite encode_with_fuel_step.
  destruct (N.eqb (value / 128) 0); cbn [length]; [lia |].
  specialize (IH (value / 128)). lia.
Qed.

Theorem encode_length_le_maximum :
  forall value, (length (encode value) <= maximum_encoded_length)%nat.
Proof. intros value. apply encode_with_fuel_length_le_fuel. Qed.

Lemma encode_with_fuel_nonempty :
  forall fuel value, (0 < fuel)%nat -> encode_with_fuel fuel value <> [].
Proof.
  intros fuel value Hfuel. destruct fuel as [| fuel]; [lia |].
  rewrite encode_with_fuel_step. destruct (N.eqb (value / 128) 0); discriminate.
Qed.

Theorem encode_length_ge_one : forall value, (1 <= length (encode value))%nat.
Proof.
  intros value.
  destruct (encode value) eqn:He; cbn [length]; [| lia].
  exfalso. revert He. apply encode_with_fuel_nonempty. unfold maximum_encoded_length. lia.
Qed.

Theorem encode_bytes_are_bytes :
  forall value b, In b (encode value) -> b < 256.
Proof.
  unfold encode. generalize maximum_encoded_length as fuel. intro fuel.
  induction fuel as [| fuel IH]; intros value b Hin.
  - simpl in Hin. contradiction.
  - rewrite encode_with_fuel_step in Hin.
    pose proof (payload_lt_128 value) as Hp. unfold payload_of in Hp.
    destruct (N.eqb (value / 128) 0).
    + cbn [In] in Hin. destruct Hin as [Heq | []]. lia.
    + cbn [In] in Hin. destruct Hin as [Heq | Hin]; [lia | exact (IH _ _ Hin)].
Qed.

(** ** Roundtrip *)

(** [capacity i] is how much value may remain once [i] groups have been
    emitted: 2 ^ (64 - 7 i).  At [i = 9] it is 2, which is exactly the
    Rust's "the tenth byte's payload must be 0 or 1". *)
Definition capacity (index : nat) : N :=
  2 ^ N.of_nat (Nat.sub 64 (shift_of_index index)).

Lemma capacity_succ :
  forall index, (index <= 8)%nat -> capacity index = capacity (S index) * 128.
Proof.
  intros index Hindex. unfold capacity, shift_of_index.
  replace (Nat.sub 64 (Nat.mul 7 index))
    with (Nat.add (Nat.sub 64 (Nat.mul 7 (S index))) 7) by lia.
  rewrite Nat2N.inj_add, N.pow_add_r. reflexivity.
Qed.

Lemma capacity_at_nine : capacity 9 = 2.
Proof. reflexivity. Qed.

Lemma no_overflow_rejection :
  forall index b,
    (index <= 8)%nat \/ (index = 9%nat /\ payload_of b < 2) ->
    rejects_as_overflow index b = false.
Proof.
  intros index b [Hle | [Heq Hpayload]]; unfold rejects_as_overflow, shift_of_index.
  - replace (Nat.ltb 63 (Nat.mul 7 index)) with false by (symmetry; apply Nat.ltb_ge; lia).
    replace (Nat.eqb (Nat.mul 7 index) 63) with false by (symmetry; apply Nat.eqb_neq; lia).
    reflexivity.
  - subst index. simpl.
    replace (N.ltb 1 (payload_of b)) with false by (symmetry; apply N.ltb_ge; lia).
    reflexivity.
Qed.

Lemma decode_from_encode_with_fuel :
  forall fuel index value accumulator suffix,
    (Nat.add index fuel = 10)%nat ->
    (index <= 9)%nat ->
    value < capacity index ->
    decode_from (encode_with_fuel fuel value ++ suffix) index accumulator
      = Decoded (accumulator + value * weight index)
                (Nat.add index (length (encode_with_fuel fuel value))).
Proof.
  induction fuel as [| fuel IH];
    intros index value accumulator suffix Hsum Hindex Hvalue; [lia |].
  rewrite encode_with_fuel_step.
  destruct (N.eqb (value / 128) 0) eqn:Hquotient.
  - (* final group: the whole remaining value fits in seven bits *)
    apply N.eqb_eq, N.div_small_iff in Hquotient; [| discriminate].
    assert (Hmod : value mod 128 = value) by (apply N.mod_small; exact Hquotient).
    assert (Hrej : rejects_as_overflow index (value mod 128) = false).
    { apply no_overflow_rejection.
      destruct (Nat.eq_dec index 9) as [Heq | Hne]; [| left; lia].
      right. split; [exact Heq |].
      subst index. rewrite capacity_at_nine in Hvalue.
      unfold payload_of. rewrite Hmod, Hmod. exact Hvalue. }
    cbn [app]. rewrite decode_from_step. rewrite Hrej.
    rewrite has_continuation_low by (rewrite Hmod; exact Hquotient).
    unfold payload_of. rewrite Hmod. cbn [length]. f_equal; lia.
  - (* more groups follow *)
    assert (Hbig : 128 <= value).
    { destruct (N.lt_ge_cases value 128) as [Hlt | Hge]; [| exact Hge].
      exfalso. rewrite (proj2 (N.div_small_iff value 128 ltac:(discriminate)) Hlt) in Hquotient.
      discriminate. }
    assert (Hindex8 : (index <= 8)%nat).
    { destruct (Nat.eq_dec index 9) as [Heq | Hne]; [| lia].
      exfalso. subst index. rewrite capacity_at_nine in Hvalue. lia. }
    assert (Hcap : capacity index = capacity (S index) * 128) by (apply capacity_succ; exact Hindex8).
    assert (Hnext : value / 128 < capacity (S index)).
    { apply N.Div0.div_lt_upper_bound. rewrite Hcap in Hvalue. lia. }
    pose proof (payload_lt_128 value) as Hp. unfold payload_of in Hp.
    assert (Hrej : rejects_as_overflow index (128 + value mod 128) = false)
      by (apply no_overflow_rejection; left; exact Hindex8).
    cbn [app]. rewrite decode_from_step. rewrite Hrej.
    pose proof (continuation_byte_in_range _ Hp) as [Hlow Hhigh].
    rewrite has_continuation_high by assumption.
    rewrite (IH (S index) (value / 128)) by (try exact Hnext; lia).
    rewrite payload_of_continuation_byte by exact Hp.
    rewrite weight_succ.
    cbn [length]. f_equal; [| lia].
    remember (value / 128) as quotient eqn:Hq.
    remember (value mod 128) as residue eqn:Hr.
    assert (Hdm : value = 128 * quotient + residue) by (subst quotient residue; apply N.Div0.div_mod).
    rewrite Hdm. ring.
Qed.

Theorem roundtrip :
  forall value suffix,
    value < 2 ^ 64 ->
    decode (encode value ++ suffix) = Decoded value (length (encode value)).
Proof.
  intros value suffix Hvalue. unfold decode, encode, maximum_encoded_length.
  rewrite (decode_from_encode_with_fuel 10 0 value 0 suffix) by (try lia; exact Hvalue).
  rewrite weight_zero. f_equal; lia.
Qed.

Theorem roundtrip_exact :
  forall value, value < 2 ^ 64 -> decode (encode value) = Decoded value (length (encode value)).
Proof.
  intros value Hvalue.
  rewrite <- (app_nil_r (encode value)) at 1. apply roundtrip. exact Hvalue.
Qed.

Theorem encode_injective :
  forall a b, a < 2 ^ 64 -> b < 2 ^ 64 -> encode a = encode b -> a = b.
Proof.
  intros a b Ha Hb Heq.
  pose proof (roundtrip_exact a Ha) as Ra.
  pose proof (roundtrip_exact b Hb) as Rb.
  rewrite Heq in Ra. rewrite Ra in Rb. injection Rb. auto.
Qed.

(** ** Decoder: totality and bounds

    Rocq functions are total by construction, so "decode does not panic"
    is not a theorem one states -- what IS worth stating is that every
    input lands in one of the three classified outcomes, that a decoded
    value always fits in 64 bits, and that the cursor never runs past
    eleven bytes.  Those are the properties the Rust's [Result] and its
    [shift > 63] guard are there to provide. *)

Theorem decode_is_total :
  forall bytes,
    (exists value consumed, decode bytes = Decoded value consumed)
    \/ (exists consumed, decode bytes = TruncatedInput consumed)
    \/ (exists consumed, decode bytes = OverflowedU64 consumed).
Proof. intros bytes. destruct (decode bytes) as [v c | c | c]; eauto. Qed.

Lemma rejection_false_bounds :
  forall index b,
    rejects_as_overflow index b = false ->
    (index <= 9)%nat /\ (index = 9%nat -> payload_of b < 2).
Proof.
  intros index b Hrej. unfold rejects_as_overflow, shift_of_index in Hrej.
  apply Bool.orb_false_elim in Hrej as [Hshift Hten].
  apply Nat.ltb_ge in Hshift.
  split; [lia |]. intros Hnine. subst index.
  apply Bool.andb_false_elim in Hten as [Hbad | Hpayload].
  - cbn in Hbad. discriminate.
  - apply N.ltb_ge in Hpayload. lia.
Qed.

Lemma weight_le_of_index : forall index, (index <= 9)%nat -> weight index <= 2 ^ 63.
Proof.
  intros index Hindex. unfold weight, shift_of_index.
  apply N.pow_le_mono_r; [discriminate |].
  replace 63 with (N.of_nat 63) by reflexivity.
  apply N.compare_ge_iff. rewrite <- Nat2N.inj_compare. apply Nat.compare_ge_iff. lia.
Qed.

Lemma weight_nine : weight 9 = 2 ^ 63.
Proof. reflexivity. Qed.

Lemma decode_from_decoded_bound :
  forall bytes index accumulator value consumed,
    accumulator < weight index ->
    decode_from bytes index accumulator = Decoded value consumed ->
    value < 2 ^ 64 /\ (index < consumed)%nat /\ (consumed <= 10)%nat
    /\ (consumed <= Nat.add index (length bytes))%nat.
Proof.
  induction bytes as [| b rest IH];
    intros index accumulator value consumed Haccumulator Hdecode.
  - rewrite decode_from_nil in Hdecode. discriminate.
  - rewrite decode_from_step in Hdecode.
    destruct (rejects_as_overflow index b) eqn:Hrej; [discriminate |].
    apply rejection_false_bounds in Hrej as [Hindex Hnine].
    pose proof (payload_lt_128 b) as Hp.
    destruct (has_continuation b) eqn:Hcontinuation.
    + assert (Hnext : accumulator + payload_of b * weight index < weight (S index)).
      { apply N.le_lt_trans with (payload_of b * weight index + accumulator);
          [lia |].
        rewrite weight_succ.
        apply N.lt_le_trans with (payload_of b * weight index + weight index);
          [lia |].
        replace (payload_of b * weight index + weight index)
          with ((payload_of b + 1) * weight index) by ring.
        replace (weight index * 128) with (128 * weight index) by ring.
        apply N.mul_le_mono_r. lia. }
      specialize (IH _ _ _ _ Hnext Hdecode) as (Hv & Hlt & Hle & Hcons).
      cbn [length]. repeat split; try lia.
    + injection Hdecode as Hvalue Hconsumed. subst value consumed.
      cbn [length].
      assert (Hbound : accumulator + payload_of b * weight index < 2 ^ 64).
      { destruct (Nat.eq_dec index 9) as [Heq | Hne].
        - specialize (Hnine Heq). subst index.
          rewrite weight_nine in *.
          apply N.lt_le_trans with (2 ^ 63 + payload_of b * 2 ^ 63); [lia |].
          replace (2 ^ 64) with (2 ^ 63 + 1 * 2 ^ 63) by reflexivity.
          apply N.add_le_mono_l. apply N.mul_le_mono_r. lia.
        - assert (Hle8 : (index <= 8)%nat) by lia.
          apply N.lt_le_trans with (weight (S index)).
          + apply N.le_lt_trans with (payload_of b * weight index + accumulator);
              [lia |].
            rewrite weight_succ.
            apply N.lt_le_trans with (payload_of b * weight index + weight index);
              [lia |].
            replace (payload_of b * weight index + weight index)
              with ((payload_of b + 1) * weight index) by ring.
            replace (weight index * 128) with (128 * weight index) by ring.
            apply N.mul_le_mono_r. lia.
          + apply N.le_trans with (2 ^ 63); [apply weight_le_of_index; lia |].
            replace (2 ^ 64) with (2 * 2 ^ 63) by reflexivity. lia. }
      repeat split; try lia.
Qed.

Theorem decoded_value_fits_in_u64 :
  forall bytes value consumed, decode bytes = Decoded value consumed -> value < 2 ^ 64.
Proof.
  intros bytes value consumed Hdecode. unfold decode in Hdecode.
  pose proof (decode_from_decoded_bound bytes 0%nat 0 value consumed
                ltac:(rewrite weight_zero; lia) Hdecode) as (Hfits & _ & _ & _).
  exact Hfits.
Qed.

Theorem decode_consumes_at_most_maximum :
  forall bytes value consumed,
    decode bytes = Decoded value consumed ->
    (1 <= consumed <= maximum_encoded_length)%nat /\ (consumed <= length bytes)%nat.
Proof.
  intros bytes value consumed Hdecode. unfold decode in Hdecode.
  pose proof (decode_from_decoded_bound bytes 0%nat 0 value consumed
                ltac:(rewrite weight_zero; lia) Hdecode) as (_ & H1 & H2 & H3).
  unfold maximum_encoded_length. lia.
Qed.

(** ** Decoder: truncated input is reported, never guessed *)

Lemma multi_group_facts :
  forall index value,
    (index <= 9)%nat -> value < capacity index -> N.eqb (value / 128) 0 = false ->
    (index <= 8)%nat /\ value / 128 < capacity (S index) /\ 128 <= value.
Proof.
  intros index value Hindex Hvalue Hquotient.
  assert (Hbig : 128 <= value).
  { destruct (N.lt_ge_cases value 128) as [Hlt | Hge]; [| exact Hge].
    exfalso. rewrite (proj2 (N.div_small_iff value 128 ltac:(discriminate)) Hlt) in Hquotient.
    discriminate. }
  assert (Hindex8 : (index <= 8)%nat).
  { destruct (Nat.eq_dec index 9) as [Heq | Hne]; [| lia].
    exfalso. subst index. rewrite capacity_at_nine in Hvalue. lia. }
  assert (Hcap : capacity index = capacity (S index) * 128)
    by (apply capacity_succ; exact Hindex8).
  repeat split; [exact Hindex8 | | exact Hbig].
  apply N.Div0.div_lt_upper_bound. rewrite Hcap in Hvalue. lia.
Qed.

Lemma decode_from_encode_prefix :
  forall fuel index value accumulator k,
    (Nat.add index fuel = 10)%nat ->
    (index <= 9)%nat ->
    value < capacity index ->
    (k < length (encode_with_fuel fuel value))%nat ->
    decode_from (firstn k (encode_with_fuel fuel value)) index accumulator
      = TruncatedInput (Nat.add index k).
Proof.
  induction fuel as [| fuel IH];
    intros index value accumulator k Hsum Hindex Hvalue Hk; [lia |].
  rewrite encode_with_fuel_step in *.
  destruct (N.eqb (value / 128) 0) eqn:Hquotient.
  - cbn [length] in Hk. assert (Hzero : k = 0%nat) by lia. subst k.
    cbn [firstn]. rewrite decode_from_nil. f_equal. lia.
  - pose proof (multi_group_facts index value Hindex Hvalue Hquotient)
      as (Hindex8 & Hnext & Hbig).
    destruct k as [| k].
    + cbn [firstn]. rewrite decode_from_nil. f_equal. lia.
    + cbn [firstn]. cbn [length] in Hk.
      pose proof (payload_lt_128 value) as Hp. unfold payload_of in Hp.
      assert (Hrej : rejects_as_overflow index (128 + value mod 128) = false)
        by (apply no_overflow_rejection; left; exact Hindex8).
      rewrite decode_from_step. rewrite Hrej.
      pose proof (continuation_byte_in_range _ Hp) as [Hlow Hhigh].
      rewrite has_continuation_high by assumption.
      rewrite (IH (S index) (value / 128)) by (try exact Hnext; lia).
      f_equal. lia.
Qed.

Theorem decode_of_truncated_encoding :
  forall value k,
    value < 2 ^ 64 ->
    (k < length (encode value))%nat ->
    decode (firstn k (encode value)) = TruncatedInput k.
Proof.
  intros value k Hvalue Hk. unfold decode, encode, maximum_encoded_length in *.
  rewrite (decode_from_encode_prefix 10 0 value 0 k) by (try exact Hvalue; try lia).
  reflexivity.
Qed.

(** ** Canonicity

    A caveat worth stating precisely, because the obvious phrasing of
    "one number has only one legal encoding" is FALSE for this codec:
    the ENCODER is canonical, but the DECODER is permissive and accepts
    redundant encodings (see [decoder_accepts_redundant_encoding] below).
    What holds is the conditional version: among byte strings that are
    canonical (no redundant final zero group), the encoding of a value is
    unique and equals [encode value].  That is [canonical_decoding_is_the_encoding]. *)

Fixpoint value_of_groups (groups : list N) : N :=
  match groups with
  | [] => 0
  | g :: rest => g + 128 * value_of_groups rest
  end.

Lemma value_of_groups_cons :
  forall g groups, value_of_groups (g :: groups) = g + 128 * value_of_groups groups.
Proof. reflexivity. Qed.

(** Re-attach continuation bits to all but the final group. *)
Fixpoint with_continuations (groups : list N) : list byte :=
  match groups with
  | [] => []
  | [g] => [g]
  | g :: rest => (128 + g) :: with_continuations rest
  end.

Lemma with_continuations_cons :
  forall g groups,
    groups <> [] ->
    with_continuations (g :: groups) = (128 + g) :: with_continuations groups.
Proof. intros g groups H. destruct groups; [contradiction | reflexivity]. Qed.

Lemma last_cons_nonempty :
  forall (d a : N) l, l <> [] -> last (a :: l) d = last l d.
Proof. intros d a l H. destruct l; [contradiction | reflexivity]. Qed.

Lemma with_continuations_nonempty :
  forall groups, groups <> [] -> with_continuations groups <> [].
Proof.
  intros groups H. destruct groups as [| g gs]; [contradiction |].
  destruct gs; discriminate.
Qed.

Lemma length_with_continuations :
  forall groups, length (with_continuations groups) = length groups.
Proof.
  induction groups as [| g groups IH]; [reflexivity |].
  destruct groups as [| x xs]; [reflexivity |].
  rewrite with_continuations_cons by discriminate.
  cbn [length] in *. lia.
Qed.

Lemma last_with_continuations :
  forall groups, last (with_continuations groups) 0 = last groups 0.
Proof.
  induction groups as [| g groups IH]; [reflexivity |].
  destruct groups as [| x xs]; [reflexivity |].
  rewrite with_continuations_cons by discriminate.
  rewrite (last_cons_nonempty 0 g (x :: xs)) by discriminate.
  rewrite (last_cons_nonempty 0 (128 + g) (with_continuations (x :: xs)))
    by (apply with_continuations_nonempty; discriminate).
  exact IH.
Qed.

Lemma firstn_cons_succ :
  forall (b : byte) l n, firstn (S n) (b :: l) = b :: firstn n l.
Proof. reflexivity. Qed.

Lemma decode_from_shape :
  forall bytes index accumulator value consumed,
    Forall (fun b => b < 256) bytes ->
    decode_from bytes index accumulator = Decoded value consumed ->
    value = accumulator
            + value_of_groups (map payload_of (firstn (Nat.sub consumed index) bytes)) * weight index
    /\ with_continuations (map payload_of (firstn (Nat.sub consumed index) bytes))
       = firstn (Nat.sub consumed index) bytes
    /\ (index < consumed)%nat.
Proof.
  induction bytes as [| b rest IH];
    intros index accumulator value consumed Hbytes Hdecode.
  - rewrite decode_from_nil in Hdecode. discriminate.
  - inversion Hbytes as [| head tail Hb Hrest Heq]; subst.
    rewrite decode_from_step in Hdecode.
    destruct (rejects_as_overflow index b) eqn:Hrej; [discriminate |].
    destruct (has_continuation b) eqn:Hcontinuation.
    + destruct rest as [| b2 rest2];
        [rewrite decode_from_nil in Hdecode; discriminate |].
      specialize (IH (S index) (accumulator + payload_of b * weight index)
                     value consumed Hrest Hdecode) as (Hvalue & Hshape & Hlt).
      assert (Hsub : Nat.sub consumed index = S (Nat.sub consumed (S index))) by lia.
      assert (Hinner : firstn (Nat.sub consumed (S index)) (b2 :: rest2) <> []).
      { assert (Hpos : (0 < Nat.sub consumed (S index))%nat) by lia.
        destruct (Nat.sub consumed (S index)) as [| m]; [lia | discriminate]. }
      assert (Hgroups : map payload_of (firstn (Nat.sub consumed (S index)) (b2 :: rest2)) <> []).
      { destruct (firstn (Nat.sub consumed (S index)) (b2 :: rest2));
          [contradiction | discriminate]. }
      rewrite Hsub, firstn_cons_succ. cbn [map].
      repeat split.
      * rewrite value_of_groups_cons, Hvalue, weight_succ. ring.
      * rewrite with_continuations_cons by exact Hgroups.
        rewrite Hshape. f_equal. symmetry.
        apply continuation_byte_shape; assumption.
      * lia.
    + injection Hdecode as Hvalue Hconsumed. subst value consumed.
      assert (Hsub : Nat.sub (S index) index = 1%nat) by lia.
      rewrite Hsub. cbn [firstn map value_of_groups with_continuations].
      repeat split; [| | lia].
      * replace (payload_of b + 128 * 0) with (payload_of b) by lia. reflexivity.
      * f_equal. symmetry. apply terminal_byte_shape; assumption.
Qed.

Lemma value_of_groups_nonzero :
  forall groups, groups <> [] -> last groups 0 <> 0 -> value_of_groups groups <> 0.
Proof.
  induction groups as [| g groups IH]; [contradiction |].
  intros _ Hlast. destruct groups as [| x xs].
  - cbn [value_of_groups last] in *. lia.
  - rewrite last_cons_nonempty in Hlast by discriminate.
    specialize (IH ltac:(discriminate) Hlast).
    rewrite value_of_groups_cons. lia.
Qed.

Lemma encode_of_groups :
  forall groups fuel,
    (length groups <= fuel)%nat ->
    groups <> [] ->
    Forall (fun g => g < 128) groups ->
    (length groups = 1%nat \/ last groups 0 <> 0) ->
    encode_with_fuel fuel (value_of_groups groups) = with_continuations groups.
Proof.
  induction groups as [| g groups IH]; [contradiction |].
  intros fuel Hfuel _ Hsmall Hcanonical.
  destruct fuel as [| fuel]; [cbn [length] in Hfuel; lia |].
  inversion Hsmall as [| head tail Hg Hgroups Heq]; subst.
  destruct groups as [| x xs].
  - rewrite value_of_groups_cons. cbn [value_of_groups with_continuations].
    rewrite encode_with_fuel_step.
    replace (g + 128 * 0) with g by lia.
    rewrite (proj2 (N.div_small_iff g 128 ltac:(discriminate)) Hg).
    cbn [N.eqb]. rewrite N.mod_small by exact Hg. reflexivity.
  - assert (Hlast : last (x :: xs) 0 <> 0).
    { destruct Hcanonical as [Hone | Hnz]; [cbn [length] in Hone; lia |].
      rewrite last_cons_nonempty in Hnz by discriminate. exact Hnz. }
    pose proof (value_of_groups_nonzero (x :: xs) ltac:(discriminate) Hlast) as Hnonzero.
    remember (value_of_groups (x :: xs)) as higher eqn:Hhigher.
    rewrite value_of_groups_cons, <- Hhigher.
    rewrite encode_with_fuel_step.
    assert (Hdiv : (g + 128 * higher) / 128 = higher).
    { replace (g + 128 * higher) with (higher * 128 + g) by ring.
      rewrite N.div_add_l by discriminate.
      rewrite N.div_small by exact Hg. lia. }
    assert (Hmod : (g + 128 * higher) mod 128 = g).
    { replace (g + 128 * higher) with (g + higher * 128) by ring.
      rewrite N.Div0.mod_add. apply N.mod_small. exact Hg. }
    rewrite Hdiv, Hmod.
    replace (N.eqb higher 0) with false by (symmetry; apply N.eqb_neq; exact Hnonzero).
    rewrite with_continuations_cons by discriminate.
    f_equal. apply IH.
    + cbn [length] in Hfuel |- *. lia.
    + discriminate.
    + exact Hgroups.
    + right. exact Hlast.
Qed.

Theorem canonical_decoding_is_the_encoding :
  forall bytes value consumed,
    Forall (fun b => b < 256) bytes ->
    decode bytes = Decoded value consumed ->
    (consumed = 1%nat \/ last (firstn consumed bytes) 0 <> 0) ->
    firstn consumed bytes = encode value.
Proof.
  intros bytes value consumed Hbytes Hdecode Hcanonical.
  pose proof (decode_consumes_at_most_maximum bytes value consumed Hdecode)
    as [[Hone Hten] Hle].
  unfold maximum_encoded_length in Hten.
  unfold decode in Hdecode.
  pose proof (decode_from_shape bytes 0%nat 0 value consumed Hbytes Hdecode)
    as (Hvalue & Hshape & Hpos).
  rewrite Nat.sub_0_r in Hvalue, Hshape. rewrite weight_zero in Hvalue.
  remember (map payload_of (firstn consumed bytes)) as groups eqn:Hgroups.
  assert (Hlen : length groups = consumed).
  { rewrite <- (length_with_continuations groups), Hshape.
    apply firstn_length_le. lia. }
  assert (Hne : groups <> []).
  { intros Hcontra. rewrite Hcontra in Hlen. cbn [length] in Hlen. lia. }
  assert (Hsmall : Forall (fun g => g < 128) groups).
  { rewrite Hgroups. apply Forall_forall. intros x Hx.
    apply in_map_iff in Hx as [y [Hy _]]. subst x. apply payload_lt_128. }
  assert (Hlast : (length groups = 1%nat) \/ last groups 0 <> 0).
  { destruct Hcanonical as [Hcase | Hcase]; [left; lia | right].
    rewrite <- last_with_continuations, Hshape. exact Hcase. }
  rewrite <- Hshape, Hvalue.
  replace (0 + value_of_groups groups * 1) with (value_of_groups groups) by lia.
  unfold encode, maximum_encoded_length. symmetry.
  apply encode_of_groups; try assumption. lia.
Qed.

(** The encoder's own output is canonical: continuation bits are set on
    exactly the non-final bytes, and (above one byte) the final group is
    nonzero.  Together with [canonical_decoding_is_the_encoding] this is
    the real "one number, one canonical encoding" statement. *)

Theorem encode_has_canonical_continuation_bits :
  forall value,
    value < 2 ^ 64 ->
    with_continuations (map payload_of (encode value)) = encode value.
Proof.
  intros value Hvalue.
  pose proof (roundtrip_exact value Hvalue) as Hdecode.
  unfold decode in Hdecode.
  assert (Hbytes : Forall (fun b => b < 256) (encode value))
    by (apply Forall_forall; intros x Hx; exact (encode_bytes_are_bytes value x Hx)).
  pose proof (decode_from_shape (encode value) 0%nat 0 value
                (length (encode value)) Hbytes Hdecode) as (_ & Hshape & _).
  rewrite Nat.sub_0_r, firstn_all in Hshape. exact Hshape.
Qed.

Lemma encode_with_fuel_last_nonzero :
  forall fuel value,
    (0 < fuel)%nat -> value <> 0 -> last (encode_with_fuel fuel value) 0 <> 0.
Proof.
  induction fuel as [| fuel IH]; intros value Hfuel Hvalue; [lia |].
  rewrite encode_with_fuel_step.
  destruct (N.eqb (value / 128) 0) eqn:Hquotient.
  - apply N.eqb_eq, N.div_small_iff in Hquotient; [| discriminate].
    cbn [last]. rewrite N.mod_small by exact Hquotient. exact Hvalue.
  - assert (Hnonzero : value / 128 <> 0)
      by (intros Hcontra; rewrite Hcontra in Hquotient; discriminate).
    destruct (encode_with_fuel fuel (value / 128)) as [| x xs] eqn:Hrest.
    + cbn [last]. apply continuation_byte_nonzero.
    + rewrite last_cons_nonempty by discriminate.
      rewrite <- Hrest. apply IH; [| exact Hnonzero].
      destruct fuel as [| fuel]; [| lia].
      exfalso. cbn [encode_with_fuel] in Hrest. discriminate.
Qed.

Theorem encode_final_group_is_nonzero :
  forall value, value <> 0 -> last (encode value) 0 <> 0.
Proof.
  intros value Hvalue. unfold encode.
  apply encode_with_fuel_last_nonzero; [unfold maximum_encoded_length; lia | exact Hvalue].
Qed.

(** ** Concrete, machine-checked witnesses *)

Example encode_of_zero : encode 0 = [0].
Proof. reflexivity. Qed.

Example encode_of_300 : encode 300 = [172; 2].
Proof. reflexivity. Qed.

Example maximum_u64_uses_ten_bytes :
  encode (2 ^ 64 - 1) = [255; 255; 255; 255; 255; 255; 255; 255; 255; 1].
Proof. reflexivity. Qed.

Example maximum_u64_roundtrips :
  decode (encode (2 ^ 64 - 1)) = Decoded (2 ^ 64 - 1) 10.
Proof. reflexivity. Qed.

(** The tenth byte may only carry a payload of 0 or 1; 2 overflows, and
    the cursor has already advanced past the offending byte. *)
Example tenth_byte_payload_two_overflows :
  decode [128; 128; 128; 128; 128; 128; 128; 128; 128; 2] = OverflowedU64 10.
Proof. reflexivity. Qed.

(** An eleventh byte is refused even when every payload is zero. *)
Example eleventh_byte_overflows :
  decode [128; 128; 128; 128; 128; 128; 128; 128; 128; 129; 0] = OverflowedU64 11.
Proof. reflexivity. Qed.

Example truncated_input_is_reported : decode [128; 128] = TruncatedInput 2.
Proof. reflexivity. Qed.

Example empty_input_is_truncated : decode [] = TruncatedInput 0.
Proof. reflexivity. Qed.

(** Trailing bytes are not consumed: the decoder stops at the first byte
    without a continuation bit. *)
Example trailing_bytes_are_left_alone : decode [1; 99; 99] = Decoded 1 1.
Proof. reflexivity. Qed.

(** The honest half of "canonicity": the DECODER is not injective on byte
    strings.  [0] and [128; 0] both decode to zero, so byte-level equality
    of two records is guaranteed only because the ENCODER is canonical
    ([encode_final_group_is_nonzero]) -- not by any check on the read path. *)
Theorem decoder_accepts_redundant_encoding :
  decode [128; 0] = Decoded 0 2 /\ decode [0] = Decoded 0 1 /\ [128; 0] <> [0].
Proof. repeat split; discriminate. Qed.

(** ** An extraction-efficient decoder, proved equal to the specification

    [decode_from] recomputes [weight index = 2 ^ (7 * index)] for every
    byte.  That is the right SPECIFICATION (the place value of a group
    does not depend on how you got there) but it extracts to a [Pos.pow]
    call per byte, which is linear in the exponent -- fatal for a
    differential run of tens of millions of cases.  [decode_carrying]
    threads the place value instead, and [decode_efficient_equals_decode]
    is what lets the oracle run the fast one while every theorem above
    talks about the slow one. *)

(** [rejects_as_overflow] is written the way the Rust is written, in
    terms of [shift = 7 * index].  Extracted, that builds a unary [nat]
    of size up to 70 for every byte decoded.  This is the same predicate
    stated on the index, with the equality proved rather than asserted. *)
Definition rejects_as_overflow_by_index (index : nat) (b : byte) : bool :=
  orb (Nat.ltb 9 index) (andb (Nat.eqb index 9) (N.ltb 1 (payload_of b))).

Lemma rejects_as_overflow_by_index_agrees :
  forall index b, rejects_as_overflow_by_index index b = rejects_as_overflow index b.
Proof.
  intros index b. unfold rejects_as_overflow_by_index, rejects_as_overflow, shift_of_index.
  f_equal.
  - destruct (Nat.ltb 9 index) eqn:Hleft; destruct (Nat.ltb 63 (Nat.mul 7 index)) eqn:Hright;
      try reflexivity.
    + apply Nat.ltb_lt in Hleft. apply Nat.ltb_ge in Hright. lia.
    + apply Nat.ltb_ge in Hleft. apply Nat.ltb_lt in Hright. lia.
  - f_equal.
    destruct (Nat.eqb index 9) eqn:Hleft; destruct (Nat.eqb (Nat.mul 7 index) 63) eqn:Hright;
      try reflexivity.
    + apply Nat.eqb_eq in Hleft. apply Nat.eqb_neq in Hright. lia.
    + apply Nat.eqb_neq in Hleft. apply Nat.eqb_eq in Hright. lia.
Qed.

Fixpoint decode_carrying (bytes : list byte) (index : nat) (accumulator : N)
                         (place_value : N) : decode_outcome :=
  match bytes with
  | [] => TruncatedInput index
  | b :: remaining =>
      if rejects_as_overflow_by_index index b
      then OverflowedU64 (S index)
      else
        let accumulated := accumulator + payload_of b * place_value in
        if has_continuation b
        then decode_carrying remaining (S index) accumulated (place_value * 128)
        else Decoded accumulated (S index)
  end.

Definition decode_efficient (bytes : list byte) : decode_outcome :=
  decode_carrying bytes 0 0 1.

Lemma decode_carrying_equals_decode_from :
  forall bytes index accumulator,
    decode_carrying bytes index accumulator (weight index)
      = decode_from bytes index accumulator.
Proof.
  induction bytes as [| b remaining IH]; intros index accumulator; [reflexivity |].
  cbn [decode_carrying]. rewrite decode_from_step.
  rewrite rejects_as_overflow_by_index_agrees.
  destruct (rejects_as_overflow index b); [reflexivity |].
  destruct (has_continuation b); [| reflexivity].
  rewrite <- weight_succ. apply IH.
Qed.

Theorem decode_efficient_equals_decode :
  forall bytes, decode_efficient bytes = decode bytes.
Proof.
  intros bytes. unfold decode_efficient, decode.
  rewrite <- (decode_carrying_equals_decode_from bytes 0 0).
  rewrite weight_zero. reflexivity.
Qed.
