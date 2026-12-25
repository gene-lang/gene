## Executable memory. Each block has pages of its own, written once and then
## executable, never both at a time; freeing a block unmaps it. A platform that
## refuses (a hardened runtime without the JIT entitlement, an SELinux policy)
## gives no block, and the program stays interpreted.

const codeMemorySupported* =
  (defined(macosx) or defined(linux)) and not defined(emscripten) and
  not defined(geneWasi)

type
  CodeBlock* = object
    base*: pointer
    size: int

when defined(geneJitStats):
  var liveCodeBlocks*: int
    ## Blocks not yet freed, for tests that code goes when its program does.

when codeMemorySupported:
  import std/posix

  const appleSilicon = defined(macosx) and defined(arm64)
    ## Where a page may be writable and executable at once, and each thread
    ## has one of the two at a time. On an Intel Mac that switch does nothing.

  when appleSilicon:
    const MAP_JIT = cint(0x0800)
    proc jitWriteProtect(enabled: cint) {.
      importc: "pthread_jit_write_protect_np", header: "<pthread.h>".}
    proc invalidate(start: pointer, len: csize_t) {.
      importc: "sys_icache_invalidate", header: "<libkern/OSCacheControl.h>".}
  else:
    proc clearCache(first, last: pointer) {.
      importc: "__builtin___clear_cache", nodecl.}

proc `=destroy`*(code: CodeBlock) =
  when codeMemorySupported:
    if code.base != nil:
      discard munmap(code.base, code.size)
      when defined(geneJitStats): discard atomicDec(liveCodeBlocks)

proc `=copy`*(dst: var CodeBlock, src: CodeBlock) {.error.}

proc newCodeBlock*(code: openArray[uint8]): CodeBlock =
  ## `code`, ready to run. `base` is nil when the system does not allow it.
  when codeMemorySupported:
    if code.len == 0: return
    let page = int(sysconf(SC_PAGESIZE))
    let bytes = code.len
    let size = (bytes + page - 1) div page * page
    when appleSilicon:
      let base = mmap(nil, size, PROT_READ or PROT_WRITE or PROT_EXEC,
                      MAP_PRIVATE or MAP_ANONYMOUS or MAP_JIT, -1, 0)
      if base == MAP_FAILED: return
      jitWriteProtect(0)
      copyMem(base, unsafeAddr code[0], bytes)
      jitWriteProtect(1)
      invalidate(base, csize_t(bytes))
    else:
      let base = mmap(nil, size, PROT_READ or PROT_WRITE,
                      MAP_PRIVATE or MAP_ANONYMOUS, -1, 0)
      if base == MAP_FAILED: return
      copyMem(base, unsafeAddr code[0], bytes)
      if mprotect(base, size, PROT_READ or PROT_EXEC) != 0:
        discard munmap(base, size)
        return
      clearCache(base, cast[pointer](cast[int](base) + bytes))
    result.base = base
    result.size = size
    when defined(geneJitStats): discard atomicInc(liveCodeBlocks)
