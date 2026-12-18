module ModuleDependencies

/*
 * The ashdb architecture checked against the REAL module graph.
 *
 * ModuleDependenciesFacts.als is machine-generated from the source tree on
 * every gate run (never read from a checked-in stale copy -- a model that
 * checks yesterday's graph is green for a reason unrelated to today's code).
 *
 * Every command below must come out UNSAT: no counterexample.  A SAT verdict
 * means the assertion has a counterexample in the real graph, i.e. the code
 * violates the architecture.
 *
 * Each assertion conjoins CorpusIsNonVacuous.  If the extractor ever emits an
 * empty or degenerate graph, the conjunction is false and every check turns
 * SAT -- a broken generator reddens instead of making the propositions hold
 * vacuously.  (The corresponding lower bounds are also asserted inside the
 * extractor, which refuses to write a file it cannot defend.)
 */

open ModuleDependenciesFacts

pred CorpusIsNonVacuous {
  // A real corpus, not an empty universe that satisfies everything.
  #Module >= 15
  some CrateRoot
  some dependsOn
  some contains
  // fsops itself calls the banned primitives, so this set is never empty in
  // a working extraction; if it is, the choke assertion below would hold for
  // the wrong reason.
  some CallsFilesystemPrimitive
  some ChokeModule
}

assert ArchitectureA1_ModuleGraphHasNoUnregisteredCycle {
  CorpusIsNonVacuous and ModuleGraphHasNoUnregisteredCycle
}
check ArchitectureA1_ModuleGraphHasNoUnregisteredCycle for 64 but 10 int

assert ArchitectureA2_AcknowledgedBackEdgesAreRealEdges {
  CorpusIsNonVacuous and AcknowledgedBackEdgesAreRealEdges
}
check ArchitectureA2_AcknowledgedBackEdgesAreRealEdges for 64 but 10 int

assert ArchitectureA3_EngineDependsOnNothingAbove {
  CorpusIsNonVacuous and EngineDependsOnNothingAbove
}
check ArchitectureA3_EngineDependsOnNothingAbove for 64 but 10 int

assert ArchitectureA4_ApplicationsDependOnlyOnEngineOrThemselves {
  CorpusIsNonVacuous and ApplicationsDependOnlyOnEngineOrThemselves
}
check ArchitectureA4_ApplicationsDependOnlyOnEngineOrThemselves for 64 but 10 int

assert ArchitectureA5_FilesystemPrimitivesOnlyViaChokeModules {
  CorpusIsNonVacuous and FilesystemPrimitivesOnlyViaChokeModules
}
check ArchitectureA5_FilesystemPrimitivesOnlyViaChokeModules for 64 but 10 int

assert ArchitectureA6_ChokeModuleIsUniquePerCrate {
  CorpusIsNonVacuous and ChokeModuleIsUniquePerCrate
}
check ArchitectureA6_ChokeModuleIsUniquePerCrate for 64 but 10 int

assert ArchitectureA7_NoExternalCrates {
  CorpusIsNonVacuous and NoExternalCrates
}
check ArchitectureA7_NoExternalCrates for 64 but 10 int

assert ArchitectureA8_ContainmentIsAForest {
  CorpusIsNonVacuous and ContainmentIsAForest
}
check ArchitectureA8_ContainmentIsAForest for 64 but 10 int
