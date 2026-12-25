## Linear-scan register allocation over `ir`, for any machine described by a
## `RegFile`. Each virtual register gets one home for its whole life: a machine
## register or a frame slot.

import std/algorithm
import ./ir

type
  HomeKind* = enum
    hkNone      ## never live
    hkReg
    hkSlot

  Home* = object
    kind*: HomeKind
    index*: int        ## machine register number, or frame slot number

  RegFile* = object
    ## The registers an allocation may use, in order of preference. A backend
    ## keeps its argument and scratch registers out of both lists.
    callerSaved*: array[RegClass, seq[int]]   ## lost across a call
    calleeSaved*: array[RegClass, seq[int]]   ## kept, but the function saves them

  Allocation* = object
    homes*: seq[Home]
    slots*: int
    saved*: array[RegClass, seq[int]]         ## callee-saved registers in use
    hasCalls*: bool

  Interval = object
    reg: VReg
    first, last: int
    crossesCall: bool
    weight: float

proc intervals(fn: IrFunction): seq[Interval] =
  ## Where each register is live, as one range of instruction indexes. The
  ## entry defines the parameters at -1. A register live around a loop is live
  ## in all of it, which block liveness gives.
  let n = fn.code.len
  let words = (fn.classes.len + 63) div 64
  var labelAt = newSeq[int](fn.labels)
  for i, inst in fn.code:
    if inst.op == irLabel: labelAt[inst.target] = i
  # Blocks: [starts[b], starts[b + 1])
  var starts: seq[int]
  for i, inst in fn.code:
    if i == 0 or inst.op == irLabel or
        fn.code[i - 1].op in irBranches + irEnds:
      starts.add i
  var blockOf = newSeq[int](n)
  for b in 0 ..< starts.len:
    let stop = if b + 1 < starts.len: starts[b + 1] else: n
    for i in starts[b] ..< stop: blockOf[i] = b
  type Bits = seq[uint64]
  template has(s: Bits, r: VReg): bool =
    (s[r div 64] and (1'u64 shl (r mod 64))) != 0
  template incl(s: var Bits, r: VReg) =
    s[r div 64] = s[r div 64] or (1'u64 shl (r mod 64))
  var gen, kill, liveIn, liveOut = newSeq[Bits](starts.len)
  for b in 0 ..< starts.len:
    gen[b] = newSeq[uint64](words)
    kill[b] = newSeq[uint64](words)
    liveIn[b] = newSeq[uint64](words)
    liveOut[b] = newSeq[uint64](words)
    let stop = if b + 1 < starts.len: starts[b + 1] else: n
    for i in starts[b] ..< stop:
      for r in fn.code[i].uses:
        if not kill[b].has(r): gen[b].incl r
      if fn.code[i].op in irDefs and fn.code[i].dst >= 0:
        kill[b].incl fn.code[i].dst
      for r in fn.code[i].outs: kill[b].incl r
  var changed = true
  while changed:
    changed = false
    for b in countdown(starts.high, 0):
      let stop = if b + 1 < starts.len: starts[b + 1] else: n
      let final = fn.code[stop - 1]
      template flowFrom(successor: int) =
        for w in 0 ..< words:
          liveOut[b][w] = liveOut[b][w] or liveIn[successor][w]
      if final.op in irBranches: flowFrom blockOf[labelAt[final.target]]
      if final.op notin irEnds and stop < n: flowFrom blockOf[stop]
      for w in 0 ..< words:
        let updated = gen[b][w] or (liveOut[b][w] and not kill[b][w])
        if updated != liveIn[b][w]:
          liveIn[b][w] = updated
          changed = true
  # Each enclosing loop makes a use count ten times as much.
  var weightAt = newSeq[float](n)
  for w in weightAt.mitems: w = 1.0
  for i, inst in fn.code:
    if inst.op in irBranches and labelAt[inst.target] <= i:
      for j in labelAt[inst.target] .. i:
        if weightAt[j] < 1e6: weightAt[j] *= 10.0
  var all = newSeq[Interval](fn.classes.len)
  for r in 0 ..< all.len:
    all[r] = Interval(reg: VReg(r), first: high(int), last: low(int))
  template touch(r: VReg, at: int) =
    all[r].first = min(all[r].first, at)
    all[r].last = max(all[r].last, at)
  for i, inst in fn.code:
    for r in inst.uses:
      touch(r, i)
      all[r].weight += weightAt[i]
    if inst.op in irDefs and inst.dst >= 0:
      touch(inst.dst, i)
      all[inst.dst].weight += weightAt[i]
    for r in inst.outs:
      # Written one after another: an unused one may not share with the next.
      touch(r, i)
      touch(r, i + 1)
      all[r].weight += weightAt[i]
  for b in 0 ..< starts.len:
    let stop = if b + 1 < starts.len: starts[b + 1] else: n
    for r in 0 ..< fn.classes.len:
      if liveIn[b].has(VReg(r)): touch(VReg(r), starts[b])
      # Live out of the block: also taken where the next one starts.
      if liveOut[b].has(VReg(r)): touch(VReg(r), stop)
  # A parameter nothing touches gets no home: the backends drop it.
  for r in fn.params:
    if all[r].last >= 0: touch(r, -1)
  for i, inst in fn.code:
    if inst.op == irCall:
      for interval in all.mitems:
        if interval.first < i and interval.last > i: interval.crossesCall = true
  for interval in all:
    if interval.last >= interval.first: result.add interval
  result.sort(proc (x, y: Interval): int =
    result = cmp(x.first, y.first)
    if result == 0: result = cmp(x.reg, y.reg))

proc allocate*(fn: IrFunction, regs: RegFile): Allocation =
  result.homes = newSeq[Home](fn.classes.len)
  for inst in fn.code:
    if inst.op == irCall: result.hasCalls = true
  var free: array[RegClass, array[bool, seq[int]]]   # [class][calleeSaved]
  for class in RegClass:
    free[class][false] = regs.callerSaved[class].reversed
    free[class][true] = regs.calleeSaved[class].reversed
  var active: seq[Interval]
  proc isSaved(class: RegClass, index: int): bool =
    index in regs.calleeSaved[class]
  for current in fn.intervals:
    let class = fn.classes[current.reg]
    var keep: seq[Interval]
    for other in active:
      # A register read for the last time where another is first written can be
      # shared: a backend reads its operands before it writes the result.
      if other.last > current.first:
        keep.add other
      else:
        let home = result.homes[other.reg]
        let c = fn.classes[other.reg]
        free[c][isSaved(c, home.index)].add home.index
    active = keep
    var chosen = -1
    if not current.crossesCall and free[class][false].len > 0:
      chosen = free[class][false].pop
    elif free[class][true].len > 0:
      chosen = free[class][true].pop
    else:
      # Nothing is free: the cheaper of this one and a register it could use.
      var victim = -1
      for i, other in active:
        if fn.classes[other.reg] != class or other.weight >= current.weight:
          continue
        if current.crossesCall and
            not isSaved(class, result.homes[other.reg].index):
          continue
        if victim < 0 or other.weight < active[victim].weight: victim = i
      if victim >= 0:
        let loser = active[victim].reg
        chosen = result.homes[loser].index
        result.homes[loser] = Home(kind: hkSlot, index: result.slots)
        inc result.slots
        active.delete(victim)
    if chosen < 0:
      result.homes[current.reg] = Home(kind: hkSlot, index: result.slots)
      inc result.slots
      continue
    result.homes[current.reg] = Home(kind: hkReg, index: chosen)
    if isSaved(class, chosen) and chosen notin result.saved[class]:
      result.saved[class].add chosen
    active.add current
