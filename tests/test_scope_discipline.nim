## Source lint for the rarely used `Scope` state kept in `ScopeExtras`.
##
## Those fields are read through `lent` getters (`scope.vars`, `scope.impls`,
## ...). Nim copies a getter expression used as an iterator argument, and a
## call on `scope` inside a loop over `scope.slotNames` stops Nim treating the
## loop variable as a borrow, so it copies each name. Both compile, pass every
## functional test, and cost a few percent (`event_replay` +7.9% when
## `slotIndex` had the second form) or add owners that the retirement walks
## count. This test names the two shapes so a new one fails here instead.
##
## Fix a hit by binding the view first, outside the loop:
##   let scopeImpls {.cursor.} = scope.impls
##   for impl in scopeImpls: ...
## and, for a loop over `slotNames`, by binding what the body needs before it
## and taking each name as a cursor in an index loop (see `slotIndex`).

import std/[os, strutils, unittest]

const
  # Every field `scopeExtraField` exposes on `Scope` (types.nim).
  accessors = ["actorFailureStrategy", "actorMaxRestarts",
               "actorRestartWindowMs", "compilerMacros", "corePendingTypes",
               "exportExcludedNames", "implAssembly",
               "implValidationEpoch", "impls", "managedBindingPins",
               "ownedActors", "ownedCleanupTasks", "ownedTasks", "privateSlots",
               "requiredImplTypes", "runtimeMacroSlots", "slotDefinedOverflow",
               "slotTypes", "strictErrorLease", "supervisorDeadLetters",
               "supervisorEvents", "typeBoundaryToken", "varTypes", "vars",
               "wildcardFallbacks"]
  adaptors = [".keys", ".values", ".pairs", ".items", ".mpairs", ".mvalues"]
  # Values that merely share a field name with a Scope: the cursor views the
  # code in types.nim reads through, results of `recomposeImplSets`, a Chunk
  # (which has its own `exportExcludedNames`) and the web backend's module
  # record.
  notScopes = ["extra", "extras", "update", "module", "chunk"]
  skippedFiles = ["web_backend.nim"]

proc indentOf(line: string): int =
  line.len - line.strip(trailing = false).len

proc iterated(line: string): string =
  ## The expression after `in` of a one-line `for` header, or "".
  let t = line.strip
  if not t.startsWith("for ") or not t.endsWith(":"): return ""
  let at = t.find(" in ")
  if at < 0: return ""
  t[at + 4 ..< t.len - 1].strip

proc accessorReceiver(expr: string): string =
  ## For `x.vars`, `x.vars.keys` and the like: the text before the accessor,
  ## or "" when the expression does not end in a `Scope` accessor.
  var e = expr
  for a in adaptors:
    if e.endsWith(a):
      e = e[0 ..< e.len - a.len]
      break
  for name in accessors:
    if e.endsWith("." & name):
      return e[0 ..< e.len - name.len - 1]
  ""

proc lastSegment(receiver: string): string =
  let at = receiver.rfind('.')
  if at < 0: receiver else: receiver[at + 1 .. ^1]

proc usesAccessor(line: string): bool =
  if "writableScopeExtras" in line or "hasScopeExtras" in line: return true
  for name in accessors:
    var at = line.find("." & name)
    while at >= 0:
      let after = at + 1 + name.len
      if after >= line.len or line[after] notin IdentChars:
        return true
      at = line.find("." & name, after)
  false

suite "scope discipline":
  let root = currentSourcePath().parentDir.parentDir / "src" / "gene"
  var files: seq[string]
  for path in walkFiles(root / "*.nim"):
    if path.extractFilename notin skippedFiles:
      files.add path

  test "a loop never iterates a Scope accessor expression directly":
    var hits: seq[string]
    for path in files:
      let lines = readFile(path).splitLines
      for i, line in lines:
        let receiver = accessorReceiver(line.iterated)
        if receiver.len > 0 and receiver.lastSegment notin notScopes:
          hits.add path.extractFilename & ":" & $(i + 1) & ": " & line.strip
    checkpoint "bind `let view {.cursor.} = <scope>.<field>` before the loop:\n" &
      hits.join("\n")
    check hits.len == 0

  test "a loop over slotNames calls no Scope accessor in its body":
    var hits: seq[string]
    for path in files:
      let lines = readFile(path).splitLines
      for i, line in lines:
        let target = line.iterated
        if not target.endsWith(".slotNames"): continue
        let base = line.indentOf
        var j = i + 1
        while j < lines.len and
            (lines[j].strip.len == 0 or lines[j].indentOf > base):
          if lines[j].usesAccessor:
            hits.add path.extractFilename & ":" & $(j + 1) & ": " &
              lines[j].strip & "   (loop at line " & $(i + 1) & ")"
          inc j
    checkpoint "bind what the body reads before the loop and take each name " &
      "as a cursor in an index loop (see slotIndex):\n" & hits.join("\n")
    check hits.len == 0
