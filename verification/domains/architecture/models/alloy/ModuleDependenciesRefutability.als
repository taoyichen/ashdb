module ModuleDependenciesRefutability

/*
 * ANTI-VACUITY PROBE.  Nothing about ashdb is asserted here.
 *
 * ModuleDependencies.als checks eight propositions against the real graph
 * and expects every one to be UNSAT.  A proposition that NO graph can
 * violate would also be UNSAT -- green for a reason that has nothing to do
 * with this codebase.  The lesson this repository keeps relearning is
 * "when you add a check to a check, ask what reddens when it idles";
 * for a model checker the idling failure mode is exactly a tautology.
 *
 * So: check the SAME predicates (imported from the same file the gate uses,
 * so they cannot drift apart) over an OPEN universe of up to 12 modules with
 * no ashdb facts loaded.  Every command below must come out SAT: a
 * counterexample must exist.  If any turns UNSAT, that predicate is a
 * tautology and its green in ModuleDependencies.als proves nothing.
 *
 * The `run` commands are the opposite polarity: each predicate must also be
 * SATISFIABLE, i.e. it is not a contradiction.  A contradictory predicate
 * would redden the gate forever for a reason unrelated to the code.
 *
 * The universe is forced non-trivial (RichUniverse) so a counterexample
 * cannot be the empty graph, which would refute nothing interesting.
 */

open ModuleDependenciesSignatures

sig ProbeModule extends Module {}

fact RichUniverse {
  #ProbeModule >= 12
  some dependsOn
  some contains
  some CrateRoot
  some ChokeModule
  some CallsFilesystemPrimitive
  // Every layer is populated, so layering counterexamples are about
  // direction and not about a missing layer.
  all aLayer: Layer | some layer.aLayer
}

// --- refutability: each proposition must have a counterexample ------------

assert RefutableA1 { ModuleGraphHasNoUnregisteredCycle }
check RefutableA1 for 24 but 10 int

assert RefutableA2 { AcknowledgedBackEdgesAreRealEdges }
check RefutableA2 for 24 but 10 int

assert RefutableA3 { EngineDependsOnNothingAbove }
check RefutableA3 for 24 but 10 int

assert RefutableA4 { ApplicationsDependOnlyOnEngineOrThemselves }
check RefutableA4 for 24 but 10 int

assert RefutableA5 { FilesystemPrimitivesOnlyViaChokeModules }
check RefutableA5 for 24 but 10 int

assert RefutableA6 { ChokeModuleIsUniquePerCrate }
check RefutableA6 for 24 but 10 int

assert RefutableA7 { NoExternalCrates }
check RefutableA7 for 24 but 10 int

assert RefutableA8 { ContainmentIsAForest }
check RefutableA8 for 24 but 10 int

// --- consistency: each proposition must also be satisfiable ---------------

pred SatisfiableA1 { ModuleGraphHasNoUnregisteredCycle }
run SatisfiableA1 for 24 but 10 int

pred SatisfiableA2 { AcknowledgedBackEdgesAreRealEdges }
run SatisfiableA2 for 24 but 10 int

pred SatisfiableA3 { EngineDependsOnNothingAbove }
run SatisfiableA3 for 24 but 10 int

pred SatisfiableA4 { ApplicationsDependOnlyOnEngineOrThemselves }
run SatisfiableA4 for 24 but 10 int

pred SatisfiableA5 { FilesystemPrimitivesOnlyViaChokeModules }
run SatisfiableA5 for 24 but 10 int

pred SatisfiableA6 { ChokeModuleIsUniquePerCrate }
run SatisfiableA6 for 24 but 10 int

pred SatisfiableA7 { NoExternalCrates }
run SatisfiableA7 for 24 but 10 int

pred SatisfiableA8 { ContainmentIsAForest }
run SatisfiableA8 for 24 but 10 int
