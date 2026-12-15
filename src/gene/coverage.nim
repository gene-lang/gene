## Opt-in VM loop coverage counters.
##
## The counter code is compiled only in a diagnostic build
## (`-d:geneVmCoverage`). Enable it at startup with
## `GENE_VM_COUNTERS=loops,calls,scopes` (or `1`/`all`); the report goes to
## stderr at exit, or to `GENE_VM_COUNTERS_OUT`. The ordinary release build
## never compiles these counters. The types are visible in every build so that
## the labels in the unchecked coverage calls compile without the define; no
## instance is created there.
type
  CoverageGroup* = enum
    cgLoops, cgCalls, cgScopes

  ExitReason* = enum
    erNaturalEnd, erControl, erUnsupportedOp, erUnderflow, erShape,
    erUndefinedSlot, erHeapValue, erTypedMismatch, erNotSmallInt,
    erNotNumber, erCallArgs, erCallBudget, erCallDisabled,
    erCallEligibility, erCallResult, erCallNotFunction, erForSource,
    erBindingState, erFieldRead, erSelector, erOther

  CallMiss* = enum
    cmNotFunction, cmErrorLease, cmArgs, cmBudget, cmNotEligible,
    cmNativeResult, cmTypedArgs, cmReturnKind, cmDisabled, cmOther

  CoverageSite* = ref object
    sourceName*, owner*: string
    line*, col*, ip*: int
    # Loop sites (opLoopEnter, or opForEach for framed loops).
    scanned*: bool
    verdict*: int8          # 1 plain, 3 calls, 4 verified, 5 rejected, 6 forFrame,
                            # 7 partial, 8 partial with calls
    rejectReason*: string
    entryAttempts*, entriesPlain*, entriesCalls*, entriesVerified*: int
    entriesPartial*: int    # first entries of a partial region
    resumes*: int           # re-entries of a partial region after a miss
    skippedDisabled*, skippedBudget*, skippedRejected*: int
    iterations*, productiveEntries*: int
    interpretedIterations*: int  # back edges runLoop took for this loop
    exits*: int
    exitReasons*: array[ExitReason, int]
    exitOp*: string
    forEntries*, forItems*: int
    # For-loop iteration scope reuse.
    reusePlain*, reuseReset*, reuseFresh*: int
    reuseNotReusable*, reuseClosureHeld*, reuseNotOwned*, reuseDisabled*: int
    # Call sites inside a fast loop.
    callAttempts*, callSmallInt*, callNative*, callInline*: int
    callMisses*: array[CallMiss, int]

when defined(geneVmCoverage):
  import std/[algorithm, exitprocs, locks, os, strutils]
  import ./types
  import ./gir

  type
    CoverageKeeper = ref object
      ## The state the exit hook needs. `std/exitprocs` runs after Nim has
      ## destroyed managed globals, so the keeper is pinned with `GC_ref` and
      ## the site strings stay alive until the report is written.
      sites: seq[CoverageSite]
      outPath: string

  var
    gGroups: set[CoverageGroup] = {}
    gInited = false
    gKeeper: pointer
    gLock: Lock
    gLockReady = false

  proc ensureKeeper(): CoverageKeeper {.inline.} =
    if gKeeper == nil:
      let keeper = CoverageKeeper(sites: @[nil])
      GC_ref(keeper)
      gKeeper = cast[pointer](keeper)
    cast[CoverageKeeper](gKeeper)

  proc coverageLoopsOn*(): bool {.inline.} = cgLoops in gGroups
  proc coverageCallsOn*(): bool {.inline.} = cgCalls in gGroups
  proc coverageScopesOn*(): bool {.inline.} = cgScopes in gGroups
  proc coverageAnyOn*(): bool {.inline.} = gGroups != {}

  proc ensureLock() {.inline.} =
    if not gLockReady:
      initLock(gLock)
      gLockReady = true

  proc newSite(chunk: Chunk, ip: int): CoverageSite =
    var loc = SourceLoc()
    if ip >= 0 and ip < chunk.instructionLocs.len:
      loc = chunk.instructionLocs[ip]
    result = CoverageSite(ip: ip,
      sourceName: (if loc.sourceName.len > 0: loc.sourceName else: chunk.sourceName),
      line: loc.line, col: loc.col)
    if chunk.owner != nil:
      result.owner = chunk.owner.name

  proc coverageSiteFor*(chunk: Chunk, ip: int): CoverageSite =
    ## The site id is stored per instruction in the chunk, so a hot site is an
    ## index, not a hash. A site is created the first time it is needed. Every
    ## lookup holds the lock: another worker may be growing `coverageSites` or
    ## the keeper's table, and an unlocked read could see freed storage. This
    ## is the diagnostic build, so attribution matters more than speed here.
    if chunk == nil or ip < 0 or ip >= chunk.instructions.len:
      return nil
    ensureLock()
    let keeper = ensureKeeper()
    acquire(gLock)
    try:
      if chunk.coverageSites.len != chunk.instructions.len:
        let old = chunk.coverageSites.len
        chunk.coverageSites.setLen(chunk.instructions.len)
        for i in old ..< chunk.coverageSites.len:
          chunk.coverageSites[i] = 0
      var id = chunk.coverageSites[ip]
      if id == 0:
        keeper.sites.add newSite(chunk, ip)
        id = int32(keeper.sites.len - 1)
        chunk.coverageSites[ip] = id
      result = keeper.sites[int(id)]
    finally:
      release(gLock)

  proc coverageInterpretedBackEdge*(chunk: Chunk, target: int) =
    ## A jump runLoop took to the head of a loop: the instruction just after
    ## its opLoopEnter, where fastLoop counts its own back edges. Together with
    ## `iterations` this is every iteration the loop completed.
    if cgLoops notin gGroups or chunk == nil or target < 1 or
        target > chunk.instructions.len or
        chunk.instructions[target - 1].op != opLoopEnter:
      return
    let site = coverageSiteFor(chunk, target - 1)
    if site != nil: inc site.interpretedIterations

  proc coverageLoopScanned*(site: CoverageSite, verdict: int8, reason: string) =
    if site == nil: return
    site.scanned = true
    site.verdict = verdict
    if reason.len > 0: site.rejectReason = reason

  proc coverageNoteEntry*(site: CoverageSite, disabled, budget: bool) =
    if site == nil: return
    inc site.entryAttempts
    if disabled: inc site.skippedDisabled
    elif budget: inc site.skippedBudget

  proc coverageNoteSkippedRejected*(site: CoverageSite) =
    if site != nil: inc site.skippedRejected

  proc coverageNoteEntered*(site: CoverageSite, mode: int) =
    if site == nil: return
    case mode
    of 3: inc site.entriesCalls
    of 4: inc site.entriesVerified
    of 7: inc site.entriesPartial
    else: inc site.entriesPlain

  proc coverageNoteExit*(loopSite, exitSite: CoverageSite,
                         reason: ExitReason, opName: string) =
    if loopSite != nil:
      inc loopSite.exits
      inc loopSite.exitReasons[reason]
      if loopSite.exitOp.len == 0: loopSite.exitOp = opName
    if exitSite != nil and exitSite != loopSite and
        (exitSite.sourceName != loopSite.sourceName or
         exitSite.line != loopSite.line or exitSite.col != loopSite.col):
      # A separate row only when the exit is at a different source location;
      # an opLoopLeave shares the loop's location and stays rolled up there.
      inc exitSite.exits
      inc exitSite.exitReasons[reason]
      if exitSite.exitOp.len == 0: exitSite.exitOp = opName

  proc coverageNoteCallMiss*(site: CoverageSite, miss: CallMiss) =
    if site != nil: inc site.callMisses[miss]

  # -- configuration ---------------------------------------------------------

  proc coverageExitHook() {.nimcall.}

  proc configureCoverage*(groups: set[CoverageGroup], outPath = "") =
    ensureLock()
    gGroups = groups
    ensureKeeper().outPath = outPath

  proc initCoverageEnv*() =
    if gInited: return
    gInited = true
    let spec = getEnv("GENE_VM_COUNTERS", "").strip().toLowerAscii
    let outPath = getEnv("GENE_VM_COUNTERS_OUT", "")
    if spec.len == 0 or spec in ["0", "off", "none", "false"]:
      return
    var groups: set[CoverageGroup] = {}
    if spec in ["1", "on", "all", "true"]:
      groups = {cgLoops, cgCalls, cgScopes}
    else:
      for part in spec.split({',', ' ', ';'}):
        case part.strip().toLowerAscii
        of "loops", "loop": groups.incl cgLoops
        of "calls", "call": groups.incl cgCalls
        of "scopes", "scope", "reuse": groups.incl cgScopes
        of "all": groups = {cgLoops, cgCalls, cgScopes}
        else: discard
    gGroups = groups
    if gGroups != {}:
      ensureKeeper().outPath = outPath
      addExitProc(coverageExitHook)

  # -- report ----------------------------------------------------------------

  proc siteKey(site: CoverageSite): string =
    let file = if site.sourceName.len > 0: site.sourceName else: "<unknown>"
    $file & ":" & $site.line & ":" & $site.col

  proc active(site: CoverageSite): bool =
    site != nil and (site.scanned or site.entryAttempts > 0 or site.exits > 0 or
      site.iterations > 0 or site.interpretedIterations > 0 or
      site.productiveEntries > 0 or site.resumes > 0 or site.callAttempts > 0 or
      site.callSmallInt + site.callNative + site.callInline > 0 or
      site.reusePlain + site.reuseReset + site.reuseFresh +
        site.reuseNotReusable + site.reuseClosureHeld + site.reuseNotOwned > 0 or
      site.forEntries + site.forItems > 0)

  proc entries(site: CoverageSite): int =
    site.entriesPlain + site.entriesCalls + site.entriesVerified +
      site.entriesPartial

  proc sortedRows(): seq[CoverageSite] =
    ## The active sites in source order, read under the lock that guards the
    ## table's growth.
    ensureLock()
    let keeper = ensureKeeper()
    acquire(gLock)
    try:
      for i in 1 ..< keeper.sites.len:
        if active(keeper.sites[i]): result.add keeper.sites[i]
    finally:
      release(gLock)
    result.sort(proc (a, b: CoverageSite): int =
      result = cmp(a.sourceName, b.sourceName)
      if result == 0: result = cmp(a.line, b.line)
      if result == 0: result = cmp(a.col, b.col)
      if result == 0: result = cmp(a.owner, b.owner)
      if result == 0: result = cmp(a.ip, b.ip))

  proc exitSummary(site: CoverageSite): string =
    for r in ExitReason:
      if site.exitReasons[r] > 0:
        if result.len > 0: result.add ","
        result.add $r & "=" & $site.exitReasons[r]

  proc missSummary(site: CoverageSite): string =
    for m in CallMiss:
      if site.callMisses[m] > 0:
        if result.len > 0: result.add ","
        result.add $m & "=" & $site.callMisses[m]

  proc coverageReport*(): string =
    let rows = sortedRows()
    var totalEntries, totalIterations, totalInterpreted, totalExits: int
    var totalCalls, totalForEntries, totalForItems, totalResumes: int
    var enteredLoops, verifiedLoops, partialLoops, rejectedLoops: int
    var callsSmall, callsNative, callsInline: int
    for site in rows:
      if site.verdict > 0 or site.entryAttempts > 0 or site.forEntries > 0 or
          site.interpretedIterations > 0:
        totalEntries += site.entries
        totalIterations += site.iterations
        totalInterpreted += site.interpretedIterations
        totalExits += site.exits
        totalResumes += site.resumes
        totalForEntries += site.forEntries
        totalForItems += site.forItems
        if site.verdict == 5: inc rejectedLoops
        if site.verdict in {7'i8, 8'i8}: inc partialLoops
        if site.entries > 0: inc enteredLoops
        if site.entriesVerified > 0: inc verifiedLoops
      totalCalls += site.callAttempts
      callsSmall += site.callSmallInt
      callsNative += site.callNative
      callsInline += site.callInline
    result = "VM loop coverage\n"
    result.add "  fast loops entries=" & $totalEntries & " iterations=" &
      $totalIterations & " exits=" & $totalExits & " resumes=" & $totalResumes &
      "  interpreted iterations=" & $totalInterpreted &
      "  for loops entries=" & $totalForEntries & " items=" & $totalForItems &
      "  callAttempts=" & $totalCalls & "\n"
    result.add "  specialization: loops entered=" & $enteredLoops &
      " verified=" & $verifiedLoops & " partial=" & $partialLoops &
      " rejected=" & $rejectedLoops &
      " calls smallInt=" & $callsSmall & " native=" & $callsNative &
      " inline=" & $callsInline & "\n"
    for site in rows:
      var line = "  " & siteKey(site) & " [" & site.owner & "#" & $site.ip & "]"
      if site.verdict > 0:
        let verdict = case site.verdict
          of 1: "plain"
          of 3: "calls"
          of 4: "verified"
          of 5: "rejected"
          of 6: "for-frame"
          of 7: "partial"
          of 8: "partial-calls"
          else: "unknown"
        line.add " verdict=" & verdict
        if site.rejectReason.len > 0: line.add " (" & site.rejectReason & ")"
      if site.entryAttempts > 0 or site.skippedDisabled + site.skippedBudget +
          site.skippedRejected > 0:
        line.add " attempts=" & $site.entryAttempts &
          " entries=" & $site.entries &
          "(" & "plain=" & $site.entriesPlain &
          ",calls=" & $site.entriesCalls &
          ",verified=" & $site.entriesVerified & ")" &
          " skipped(disabled=" & $site.skippedDisabled &
          ",budget=" & $site.skippedBudget &
          ",rejected=" & $site.skippedRejected & ")"
      if site.entriesPartial > 0 or site.resumes > 0:
        line.add " partial=" & $site.entriesPartial & " resumes=" & $site.resumes
      if site.iterations > 0 or site.exits > 0:
        line.add " iterations=" & $site.iterations &
          " productive=" & $site.productiveEntries &
          " exits=" & $site.exits & " {" & exitSummary(site) & "}"
      if site.interpretedIterations > 0:
        line.add " interpreted=" & $site.interpretedIterations
      if site.exitOp.len > 0:
        line.add " exitOp=" & site.exitOp
      if site.forEntries > 0 or site.forItems > 0:
        line.add " forEntries=" & $site.forEntries & " forItems=" & $site.forItems
      if site.callAttempts > 0 or site.callSmallInt + site.callNative +
          site.callInline > 0:
        line.add " callAttempts=" & $site.callAttempts &
          " callOk(smallInt=" & $site.callSmallInt &
          ",native=" & $site.callNative &
          ",inline=" & $site.callInline & ")" &
          " callMiss{" & missSummary(site) & "}"
      if site.reusePlain + site.reuseReset + site.reuseFresh + site.reuseNotReusable +
          site.reuseClosureHeld + site.reuseNotOwned + site.reuseDisabled > 0:
        line.add " reuse(plain=" & $site.reusePlain &
          ",reset=" & $site.reuseReset &
          ",fresh=" & $site.reuseFresh &
          ",notReusable=" & $site.reuseNotReusable &
          ",closureHeld=" & $site.reuseClosureHeld &
          ",notOwned=" & $site.reuseNotOwned &
          ",disabled=" & $site.reuseDisabled & ")"
      result.add line & "\n"

  proc coverageTsv*(): string =
    ## New columns are appended so existing consumers keep their indexes.
    result = "kind\tfile\tline\tcol\towner\tip\tverdict\treason\tattempts\tentries\t" &
      "skippedDisabled\tskippedBudget\tskippedRejected\titerations\tproductive\t" &
      "exits\texitReasons\texitOp\tforEntries\tforItems\tcallAttempts\tcallSmallInt\t" &
      "callNative\tcallInline\tcallMisses\treusePlain\treuseReset\treuseFresh\t" &
      "reuseNotReusable\treuseClosureHeld\treuseNotOwned\treuseDisabled\t" &
      "entriesPartial\tresumes\tinterpretedIterations\n"
    let rows = sortedRows()
    for site in rows:
      var kind = "instruction"
      if site.verdict == 6: kind = "for-frame"
      elif site.verdict > 0: kind = "loop"
      elif site.callAttempts > 0: kind = "call"
      elif site.exits > 0: kind = "exit"
      result.add kind & "\t" & site.sourceName & "\t" & $site.line & "\t" &
        $site.col & "\t" & site.owner & "\t" & $site.ip & "\t" &
        $site.verdict & "\t" & site.rejectReason & "\t" & $site.entryAttempts &
        "\t" & $site.entries &
        "\t" & $site.skippedDisabled & "\t" & $site.skippedBudget & "\t" &
        $site.skippedRejected & "\t" & $site.iterations & "\t" &
        $site.productiveEntries & "\t" & $site.exits & "\t" &
        exitSummary(site) & "\t" & site.exitOp & "\t" & $site.forEntries & "\t" &
        $site.forItems & "\t" & $site.callAttempts & "\t" & $site.callSmallInt &
        "\t" & $site.callNative & "\t" & $site.callInline & "\t" &
        missSummary(site) & "\t" & $site.reusePlain & "\t" & $site.reuseReset &
        "\t" & $site.reuseFresh & "\t" & $site.reuseNotReusable & "\t" &
        $site.reuseClosureHeld & "\t" & $site.reuseNotOwned & "\t" &
        $site.reuseDisabled & "\t" & $site.entriesPartial & "\t" &
        $site.resumes & "\t" & $site.interpretedIterations & "\n"

  proc coverageExitHook() {.nimcall.} =
    if gGroups == {} or gKeeper == nil: return
    try:
      let keeper = ensureKeeper()
      let text = if keeper.outPath.len > 0: coverageTsv() else: coverageReport()
      if keeper.outPath.len > 0:
        writeFile(keeper.outPath, text)
      else:
        stderr.write(text)
    except CatchableError:
      discard
