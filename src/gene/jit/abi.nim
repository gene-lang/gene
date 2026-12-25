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
    logTop*, logEnd*: pointer
      ## Where the next `JitWrite` goes, and the end of the room for them.
      ## Both nil for code that writes nothing.

  JitWrite* = object
    ## What compiled code writes down before it changes memory, so that a run
    ## that gives up can be taken back.
    place*: uint64           ## the address, with log2 of the bytes above bit 56
    old*: uint64

  JitEntry* = proc (args: ptr UncheckedArray[uint64],
                    context: ptr JitContext): int64 {.cdecl, gcsafe, raises: [].}
    ## Reads one word per parameter and writes the result over the first, or an
    ## instance's fields over the first `JitResultWords`. The words from there on
    ## are a region's variables, read and written back.
    ## Returns 0, or `JitBailed` when the code bailed and `args` still holds the
    ## arguments, or `JitLogFull` when it bailed for want of room for a
    ## `JitWrite`. After a bail the caller takes back what was written.

const
  JitBailed* = 1
  JitLogFull* = 2
