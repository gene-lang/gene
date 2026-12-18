## Qualify command startup, ORC, exceptions and the monotonic clock without
## compiling the full Gene VM. See tools/build_wasi.gene --probe.

import std/[monotimes, os]

proc payload(i: int): string =
  raise newException(ValueError, "probe-" & $i)

let start = getMonoTime()
var caught: seq[string]
for i in 1..3:
  try:
    discard payload(i)
  except ValueError as error:
    caught.add error.msg
if caught != @["probe-1", "probe-2", "probe-3"]:
  quit("WASI exception probe failed")
sleep(5)
if getMonoTime() <= start:
  quit("WASI monotonic clock did not advance")
echo "WASI command probe passed"
