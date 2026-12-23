## What a backend and its callers agree on.

type
  JitContext* = object
    ## Backends address these fields by offset: each is one word, in order.
    savedSp*: pointer        ## written by the entry, read by a bail
    stackLimit*: pointer     ## the lowest stack address compiled code may use
    inputs*: pointer         ## the arguments, written by the entry
    overflow*: array[16, uint64]
      ## Arguments of a call that a machine has no register for: read by the
      ## function called before it does anything else.

  JitEntry* = proc (args: ptr UncheckedArray[uint64],
                    context: ptr JitContext): int64 {.cdecl, gcsafe, raises: [].}
    ## Reads one word per parameter and writes the result word over the first.
    ## Returns 0, or 1 when the code bailed and `args` still holds the arguments.
