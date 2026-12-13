## Stream stdin records through a Gene callable.
import std/[os, sets, strutils, unicode]
import ./[diagnostics, equality, gir, gir_codec, package, printer, reader, types,
          value_graph, vm]

when defined(posix):
  import std/posix

type
  PipeMode = enum pmAuto, pmEach, pmStream
  PipeOptions = object
    mode: PipeMode
    geneInput, skipBlank, skipNilOut, noEmit: bool
    skip: int
    outputFormat: string
    expression: string
    hasExpression: bool
    sourceFile: string
  PipeInput = ref object of RootObj
    geneInput, skipBlank: bool
    skip: int
    reader: Reader
    record, line: int
    loc: SourceLoc

const pipeUsage* = "gene pipe [--each | --stream] [--gene] [--out text|gene] " &
  "[--skip-first | --skip N] [--skip-blank] [--skip-nil-out] [--no-emit] " &
  "[--file PATH | [--] EXPR]"

proc parseSkipCount(value: string): int =
  const diagnostic = "--skip expects a non-negative integer"
  try:
    result = parseInt(value)
  except ValueError:
    raise newException(ValueError, diagnostic)
  if result < 0:
    raise newException(ValueError, diagnostic)

proc parsePipeOptions(args: openArray[string]): PipeOptions =
  var index = 0
  var positional = false
  while index < args.len:
    let arg = args[index]
    inc index
    if not positional and not result.hasExpression:
      case arg
      of "--": positional = true; continue
      of "--each", "--stream":
        let mode = if arg == "--each": pmEach else: pmStream
        if result.mode != pmAuto and result.mode != mode:
          raise newException(ValueError, "--each and --stream are mutually exclusive")
        result.mode = mode
        continue
      of "--gene": result.geneInput = true; continue
      of "--skip-first": result.skip = 1; continue
      of "--skip-blank": result.skipBlank = true; continue
      of "--skip-nil-out": result.skipNilOut = true; continue
      of "--no-emit": result.noEmit = true; continue
      else:
        if arg == "--file" or arg.startsWith("--file="):
          if result.sourceFile.len > 0:
            raise newException(ValueError, "--file takes one path")
          if arg == "--file":
            if index >= args.len or args[index].startsWith("--"):
              raise newException(ValueError, "--file expects a path")
            result.sourceFile = args[index]
            inc index
          else:
            result.sourceFile = arg[7 .. ^1]
          if result.sourceFile.len == 0:
            raise newException(ValueError, "--file expects a path")
          continue
        if arg == "--skip":
          if index >= args.len:
            raise newException(ValueError, "--skip expects a non-negative integer")
          result.skip = parseSkipCount(args[index])
          inc index
          continue
        if arg.startsWith("--skip="):
          result.skip = parseSkipCount(arg[7 .. ^1])
          continue
        if arg == "--out" or arg.startsWith("--out="):
          if arg == "--out":
            if index >= args.len:
              raise newException(ValueError, "--out expects text or gene")
            result.outputFormat = args[index]
            inc index
          else:
            result.outputFormat = arg[6 .. ^1]
          if result.outputFormat notin ["text", "gene"]:
            raise newException(ValueError, "--out expects text or gene")
          continue
        if arg.startsWith("--"):
          raise newException(ValueError, "unknown pipe option " & arg)
    if result.hasExpression:
      raise newException(ValueError, "pipe expects at most one expression")
    if result.sourceFile.len > 0:
      raise newException(ValueError, "--file and an inline expression are mutually exclusive")
    result.expression = arg
    result.hasExpression = true
  if result.outputFormat.len == 0:
    result.outputFormat = if result.geneInput: "gene" else: "text"

proc readStdinChunk(): string =
  when defined(posix):
    # read(2) returns available bytes from a pipe without waiting for the
    # buffer to fill. fread can block even after a complete form arrives.
    result = newString(8192)
    while true:
      let count = posix.read(STDIN_FILENO, addr result[0], result.len)
      if count >= 0:
        result.setLen(count)
        return
      let code = osLastError()
      if code != OSErrorCode(EINTR): raiseOSError(code)
  else:
    try: result = $stdin.readChar()
    except EOFError: discard

proc pullPipeInput(stream: Value): StreamPullResult {.nimcall.} =
  let input = PipeInput(stream.streamInputState)
  if input.geneInput:
    while true:
      let form = input.reader.readNextForm(readStdinChunk)
      if not form.has: return
      inc input.record
      input.loc = form.loc
      if input.record > input.skip:
        return StreamPullResult(has: true, item: form.value)
  var line: string
  while stdin.readLine(line):
    inc input.line
    let invalid = validateUtf8(line)
    if invalid >= 0:
      var error = newException(ReadError, "invalid UTF-8 in input line")
      error.sourceName = "<stdin>"
      error.line = input.line
      error.col = invalid + 1
      raise error
    let skipLine = input.line <= input.skip
    if not skipLine and input.skipBlank and unicode.strip(line).len == 0: continue
    inc input.record
    input.loc = SourceLoc(sourceName: "<stdin>", line: input.line, col: 1)
    if skipLine: continue
    return StreamPullResult(has: true, item: newStr(line))

proc encodeRecord(value: Value, format: string): string =
  if format == "text" and value.kind == vkString:
    return value.strVal
  result = value.print()
  if format == "gene":
    # The display printer also accepts runtime values. Verify that the printed
    # form actually reads back as the data value before placing it on stdout.
    try:
      let forms = readAll(result, options = ReadOptions(maxDepth: streamReadMaxDepth))
      if forms.len == 1 and equal(forms[0], value) and not value.valueHasCycle:
        # Value equality ignores metadata. Inspect it for runtime values too.
        var seen = initHashSet[uint64]()
        validateInertValue(value, seen)
        return
    except ReadError, ValueError:
      discard
    raise newException(ValueError, "output value has no readable Gene spelling")

proc flushPipeOutput(file: File): cint {.importc: "fflush", header: "<stdio.h>".}

proc flushOutput() =
  if flushPipeOutput(stdout) != 0:
    raiseOSError(osLastError())

proc emitPipeRecord(value: Value, options: PipeOptions) =
  if not options.noEmit and (not options.skipNilOut or value.kind != vkNil):
    stdout.writeLine(encodeRecord(value, options.outputFormat))
  flushOutput()

proc closePipeStream(stream: Value) =
  # Preserve the first error if stream cleanup also fails.
  let unwinding = getCurrentException() != nil
  try: stream.closeStream()
  except CatchableError:
    if not unwinding: raise

proc emitPipeResult(value: Value, options: PipeOptions, drain: bool) =
  if value.kind == vkStream:
    defer: closePipeStream(value)
    if drain or options.noEmit:
      while value.streamHasNext():
        emitPipeRecord(value.streamNext(), options)
    else:
      emitPipeRecord(value, options)
  else:
    emitPipeRecord(value, options)

proc reportPipeFailure(error: ref CatchableError, scope: Scope,
                       input: PipeInput, wholeStream: bool) =
  var message = error.msg
  var loc: SourceLoc
  if error of ReadError:
    let readError = cast[ref ReadError](error)
    loc = SourceLoc(sourceName: readError.sourceName, line: readError.line,
                    col: readError.col)
    if input != nil:
      message = "input record " & $(input.record + 1) & ": " & message
  elif error of GeneError:
    let geneError = cast[ref GeneError](error)
    loc = geneError.loc
    message = errorDiagnosticMessage(geneError, scope)
  if input != nil and input.record > 0 and not (error of ReadError):
    let record = if wholeStream: "last input record " else: "input record "
    message.add("\n  " & record & $input.record & " at <stdin>:" &
                $input.loc.line & ":" & $input.loc.col)
  stderr.writeLine(formatDiagnostic("Pipe error", message, loc))

proc runPipe*(args: openArray[string]): int =
  if args.len == 1 and args[0] in ["--help", "-h"]:
    stdout.writeLine(pipeUsage)
    return 0
  var options: PipeOptions
  var scope: Scope
  var transform = NIL
  var wholeStream = false
  var hasTransform = false
  try:
    options = parsePipeOptions(args)
    wholeStream = options.mode == pmStream
    hasTransform = options.hasExpression or options.sourceFile.len > 0
    if hasTransform:
      var finalForm: Value
      var app: Application
      var chunk: Chunk
      if options.hasExpression:
        let forms = readAll(options.expression, "<pipe expression>")
        if forms.len != 1:
          raise newException(ValueError, "pipe expects exactly one expression")
        finalForm = forms[0]
        app = newApplication(singlePackageGraph(newAdHocPackage(getCurrentDir())))
        scope = newGlobalScope(app)
        chunk = app.compileEvalModuleSource(options.expression, "<pipe expression>")
      else:
        app = newApplicationForEntryFile(options.sourceFile)
        chunk = app.compileFileModule(options.sourceFile, addr finalForm)
      if options.mode == pmAuto:
        wholeStream = finalForm.kind == vkPipeline and finalForm.pipelineIsFunction
      for diagnostic in chunk.compilerDiagnostics:
        stderr.writeLine(formatDiagnostic("Warning", diagnostic.message, diagnostic.loc))
      if options.hasExpression:
        transform = run(chunk, scope)
      else:
        let module = app.loadCompiledFileModule(options.sourceFile, chunk, addr transform)
        scope = module.moduleRootNamespace.nsScope
      validateUnaryCall(transform, scope)
  except CatchableError as error:
    discard flushPipeOutput(stdout)
    reportPipeFailure(error, scope, nil, wholeStream)
    return 2

  when defined(posix):
    let previous = posix.signal(SIGPIPE, SIG_IGN)
    defer: discard posix.signal(SIGPIPE, previous)

  let input = PipeInput(geneInput: options.geneInput, skipBlank: options.skipBlank,
    skip: options.skip,
    reader: initStreamReader("<stdin>", ReadOptions(maxDepth: streamReadMaxDepth),
                             streamReadMaxBytes))
  let rows = newLazyStream(NIL, pullPipeInput, inputState = input)
  try:
    defer: closePipeStream(rows)
    if wholeStream:
      let resultValue =
        if hasTransform: call(transform, @[rows], @[], @[], scope)
        else: rows
      emitPipeResult(resultValue, options, drain = true)
    else:
      while rows.streamHasNext():
        let item = rows.streamNext()
        let resultValue =
          if hasTransform: call(transform, @[item], @[], @[], scope)
          else: item
        emitPipeResult(resultValue, options, drain = false)
  except CatchableError as error:
    when defined(posix):
      if error of OSError and cast[ref OSError](error).errorCode == EPIPE:
        return 0
      if error of IOError and error.msg.startsWith("errno: " & $EPIPE & " "):
        return 0
    discard flushPipeOutput(stdout)
    reportPipeFailure(error, scope, input, wholeStream)
    return 1
