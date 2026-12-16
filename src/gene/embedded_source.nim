## Gene source modules embedded in the Gene executable.
##
## One table serves both the VM (which registers each module as a standard
## library namespace) and the web backend (which compiles the same source into
## a browser bundle). The two therefore read the same bytes, and a module that
## has a native half cannot drift from the half the browser runs.
##
## The sources stay private to this module and are reached through procs, never
## through an exported `const`: a `const` string is inlined into every importer,
## and the incremental compiler's interface tracking does not see a changed
## *value* behind an unchanged declaration. The VM would then keep compiling the
## previous text of a module while the new text sat unused in this object file.
## A proc's body lives in this object file, so a rebuild always publishes the
## current text and callers need no recompilation.

import std/strutils

const outputKindSource = staticRead("lib/output_kind.gene")
const pathLibSource = staticRead("lib/path_lib.gene")

const embeddedModulePaths* = [
  "gene/output_kind",
  "gene/path_lib"]
const embeddedModuleSources = [
  outputKindSource,
  pathLibSource]

proc embeddedModuleSource*(path: string): string =
  ## The source of an embedded module, by its portable module path, or "".
  for index, candidate in embeddedModulePaths:
    if candidate == path: return embeddedModuleSources[index]
  ""

const embeddedModuleKeyPrefix* = "gene-module-"
  ## A web module graph keys every module by a path it could read. An embedded
  ## module has no file, so its key is a stable name that cannot collide with
  ## an authored file in the same graph, and the emitted artifact gets a base
  ## name of its own from it.

proc embeddedModuleKey*(path: string): string =
  ## The graph key under which the embedded module `path` is loaded.
  embeddedModuleKeyPrefix & path.replace("/", "-") & ".gene"

proc embeddedModuleSourceByKey*(key: string): string =
  ## The source of the embedded module a graph key names, or "".
  for index, candidate in embeddedModulePaths:
    if embeddedModuleKey(candidate) == key: return embeddedModuleSources[index]
  ""
