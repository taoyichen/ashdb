(* Model M6 of distributed/ARCHITECTURE.md (sections 9, 16, 17).

   Mechanization of the clock-window arithmetic that the engine's liveness
   design rests on (engine DESIGN.md sections 4 and 6c) and that the
   distributed layer inherits per shard-clock domain (ARCHITECTURE.md
   section 9.1).  Every theorem cites the spec sentence it mechanizes.

   Budget vocabulary (all in one clock domain -- axiom A8 forbids any
   cross-domain comparison, so one integer scale suffices):
     quarter                  = grace/4: the heartbeat period, the
                                single-jump budget in either direction,
                                and the reaper's single-harvest window.
     compliant true silence  <= 2 * quarter (one period + one missed beat).

   Evidence discipline (R3):
     - premises_are_satisfiable proves the hypothesis space of the main
       soundness theorem is non-empty (no vacuous-truth theater).
     - the *_is_tight theorems are in-file falsification witnesses: they
       prove the budgets have no slack, i.e. weakening a budget by one
       step admits a counterexample.
     - the harness additionally compiles a mutated copy in which a budget
       hypothesis is widened; coqc itself must then REJECT the proof
       (the observed red for a prover). *)

From Stdlib Require Import ZArith.
From Stdlib Require Import Lia.
Open Scope Z_scope.

Section ClockWindowArithmeticBudgets.

  Variable quarter : Z.
  Hypothesis quarter_is_positive : quarter > 0.

  Definition grace : Z := 4 * quarter.
  Definition compliant_true_silence_bound : Z := 2 * quarter.

  (* DESIGN.md section 6c: "心跳周期 grace/4；容忍丢一次心跳（真实静默 <=
     grace/2）+ 时钟单次前跳 <= grace/4 => 表观年龄 <= 3·grace/4，对
     age >= grace 的过期判定留 grace/4 减 mtime 粒度的安全边际"

     A garbage collector that reaps only at apparent age >= grace can
     never reap a compliant live owner's file: the apparent age of such a
     file stays strictly below grace even after a maximal forward clock
     jump and maximal mtime-granularity loss. *)
  Theorem garbage_collector_soundness :
    forall true_silence forward_jump_error mtime_granularity_loss,
      0 <= true_silence <= compliant_true_silence_bound ->
      0 <= forward_jump_error <= quarter ->        (* MUTATION:M6-A widen-forward-jump-budget *)
      0 <= mtime_granularity_loss < quarter ->
      true_silence + forward_jump_error + mtime_granularity_loss < grace.
  Proof.
    intros true_silence forward_jump_error mtime_granularity_loss
           silence_bounds jump_bounds granularity_bounds.
    unfold grace, compliant_true_silence_bound in *.
    lia.
  Qed.

  (* Non-vacuity witness: the hypothesis space above is inhabited. *)
  Theorem premises_are_satisfiable :
    exists true_silence forward_jump_error mtime_granularity_loss,
      0 <= true_silence <= compliant_true_silence_bound /\
      0 <= forward_jump_error <= quarter /\
      0 <= mtime_granularity_loss < quarter.
  Proof.
    exists (2 * quarter), quarter, 0.
    unfold compliant_true_silence_bound.
    lia.
  Qed.

  (* DESIGN.md section 4 rule 2 derivation: "GC 起收需表观年龄 >= grace
     （其 stat 必早于我们的 touch）=> 真实静默 >= grace − 前跳预算 =
     3·grace/4；写者 touch 后读数 >= GC 读数 − 回跳预算 >= grace/2 =
     触发阈"

     Every file any reaper could act on is caught by the writer's
     grace/2 trigger: reapable implies true silence >= 3 * quarter, and
     the writer's own reading, degraded by at most one backward jump,
     still reaches the 2 * quarter trigger threshold. *)
  Theorem writer_trigger_completeness :
    forall true_silence writer_observed_quiescence,
      true_silence >= 3 * quarter ->
      writer_observed_quiescence >= true_silence - quarter ->
      writer_observed_quiescence >= 2 * quarter.
  Proof.
    intros true_silence writer_observed_quiescence
           reapable_bound backward_jump_degradation.
    lia.
  Qed.

  (* DESIGN.md section 4 rule 2 + section 6: "按单调时钟等待 grace/4
     （= 6 给 GC 的单次收割窗口上界），再重 stat" / "GC 在每个候选的
     「重查 -> rename」之间用单调时钟自计时，超过 grace/4 即放弃"

     The writer's monotonic grace/4 wait outlives any reaper harvest
     window that was already running when the writer sampled: after the
     wait, the reaper has either renamed (visible to the re-stat) or
     abandoned the candidate. *)
  Theorem reaper_window_exhausted_by_wait :
    forall reaper_recheck_instant writer_wait_start window_deadline,
      window_deadline <= reaper_recheck_instant + quarter ->
      writer_wait_start >= reaper_recheck_instant ->
      writer_wait_start + quarter >= window_deadline.
  Proof.
    intros reaper_recheck_instant writer_wait_start window_deadline
           window_bound wait_starts_after_recheck.
    lia.
  Qed.

  (* Tightness: doubling the forward-jump budget admits a compliant live
     owner whose file looks expired -- the budget has no slack. *)
  Theorem forward_jump_budget_is_tight :
    exists true_silence forward_jump_error,
      0 <= true_silence <= compliant_true_silence_bound /\
      0 <= forward_jump_error <= 2 * quarter /\
      true_silence + forward_jump_error >= grace.
  Proof.
    exists (2 * quarter), (2 * quarter).
    unfold grace, compliant_true_silence_bound.
    lia.
  Qed.

  (* Tightness: raising the writer trigger threshold from 2 * quarter to
     3 * quarter lets a reapable file slip past the pre-publish wait. *)
  Theorem trigger_threshold_is_tight :
    exists true_silence writer_observed_quiescence,
      true_silence >= 3 * quarter /\
      writer_observed_quiescence >= true_silence - quarter /\
      writer_observed_quiescence < 3 * quarter.
  Proof.
    exists (3 * quarter), (2 * quarter).
    lia.
  Qed.

End ClockWindowArithmeticBudgets.
