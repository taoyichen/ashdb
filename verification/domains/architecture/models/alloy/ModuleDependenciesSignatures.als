module ModuleDependenciesSignatures

/*
 * Vocabulary and propositions for the ashdb module dependency graph.
 *
 * This file contains NO facts about ashdb.  Every atom and tuple lives in
 * ModuleDependenciesFacts.als, which is regenerated from the real source
 * tree by verification/domains/architecture/scripts/extract-module-graph.py
 * on every gate run.
 *
 * The propositions are defined HERE, once, and referenced from two places:
 *
 *   ModuleDependencies.als             -- checks them against the real
 *                                         graph; every check must be UNSAT
 *                                         (no counterexample).
 *   ModuleDependenciesRefutability.als -- checks them over an OPEN universe;
 *                                         every check must be SAT (a
 *                                         counterexample exists).
 *
 * The second file is the anti-vacuity probe.  A proposition that no graph
 * can violate is a tautology, and a check of a tautology is decorative --
 * it is green for a reason that has nothing to do with ashdb.  Sharing one
 * definition site is what makes the probe evidence about the SAME formula
 * the gate checks; two copies would drift (this repository's most frequent
 * defect generator).
 */

abstract sig Layer {}
one sig EngineLayer, ChronicleLayer, CommandLineLayer extends Layer {}

abstract sig Module {
  // A references B: a `use` path or an inline scoped path in A resolves to
  // a module B.  Root-level re-exports are followed to the defining module.
  dependsOn : set Module,

  // Parent-child from `mod x;` declarations.  Containment, not dependency.
  contains : set Module,

  // Which crate target the module belongs to, read off Cargo.toml.
  layer : one Layer,

  // Subset of dependsOn registered in acknowledged-back-edges.txt as
  // permitted to close a cycle.
  acknowledgedBackEdge : set Module
}

// Crate roots (src/lib.rs and each [[bin]] path).
sig CrateRoot in Module {}

// Modules sanctioned to call the filesystem primitives listed in
// scripts/choke-primitives.txt: the `fsops` module of each crate.
sig ChokeModule in Module {}

// Modules clippy actually reports calling one of those primitives, with
// `--force-warn clippy::disallowed_methods` overriding every suppression.
sig CallsFilesystemPrimitive in Module {}

// One atom per crate outside this package: any `[*dependencies]` entry, any
// Cargo.lock package, and any `use` path head that names neither the
// standard library nor a first-party crate nor a module in scope.
abstract sig ForeignCrate {}

fun crateMembers[root: Module]: set Module { root + root.contains }

// --- propositions ---------------------------------------------------------

// CHARTER "模块环": the dependency graph is acyclic, except for edges the
// registry acknowledges.
pred ModuleGraphHasNoUnregisteredCycle {
  no aModule: Module | aModule in aModule.^(dependsOn - acknowledgedBackEdge)
}

// The registry may only name edges that exist.  (The extractor also dies on
// a stale row; this states it inside the model, so a hand-edited facts file
// cannot buy itself an exemption for an edge it invented.)
pred AcknowledgedBackEdgesAreRealEdges {
  acknowledgedBackEdge in dependsOn
}

// CHARTER "分层方向": the engine is the bottom layer.  No engine module may
// depend on anything outside the engine -- the reverse-dependency count from
// chronicle (or the CLI) into the engine's own graph must be zero.
pred EngineDependsOnNothingAbove {
  no aModule: Module |
    aModule.layer = EngineLayer and some (aModule.dependsOn.layer - EngineLayer)
}

// Applications sit above the engine and beside each other: an application
// module may depend on the engine and on its own layer, never on a sibling
// application.
pred ApplicationsDependOnlyOnEngineOrThemselves {
  all aModule: Module |
    aModule.layer != EngineLayer implies
      aModule.dependsOn.layer in (EngineLayer + aModule.layer)
}

// CHARTER "咽喉点唯一性" / constitution R5: the filesystem primitives have
// ONE implementation site.  Two halves, both needed: nothing outside a choke
// module may call them, and a crate that touches the filesystem at all has
// exactly one such module (two would be two implementation sites).
pred FilesystemPrimitivesOnlyViaChokeModules {
  CallsFilesystemPrimitive in ChokeModule
}

pred ChokeModuleIsUniquePerCrate {
  all root: CrateRoot |
    some (crateMembers[root] & CallsFilesystemPrimitive) implies
      one (crateMembers[root] & ChokeModule)
}

// CHARTER "零外部依赖".
pred NoExternalCrates {
  no ForeignCrate
}

// Containment is a forest rooted at the crate roots.
pred ContainmentIsAForest {
  no aModule: Module | aModule in aModule.^contains
  all aModule: Module | lone contains.aModule
  all aModule: Module | one root: CrateRoot | aModule in crateMembers[root]
}
