## Restricted Gene -> readable TypeScript/ESM backend.
##
## This module owns a web-only semantic IR. It deliberately does not consume or
## mutate GIR; unsupported forms fail while building the IR, before emission.

import std/[algorithm, json, os, sequtils, sets, strutils, tables, times]
import ./[clause_syntax, compiler, digest, embedded_source, gir, import_spec,
          printer, reader, types, type_contracts]

const webAudioWorklet = staticRead("web_audio_worklet.js")
proc audioWorkletFile(): string

type
  WebProfileError* = object of CatchableError
    causeType*, causeMessage*: string # a macro's failure (GeneError's fields)

  WebTypeKind* = enum
    wtkNil, wtkBool, wtkStr, wtkSym, wtkInt, wtkF64,
    wtkAny, wtkPresent, wtkNever, wtkList, wtkPropMap, wtkMap, wtkNode, wtkRange,
    wtkNamespace,
    wtkCallback, wtkCallable, wtkTask, wtkStream, wtkNominal, wtkUnion,
    ## The one host type the profile names. It exists so an entry point and a
    ## listener registration can be *checked* rather than taking `Any`, whose
    ## generated validator is `return value;` and therefore validates nothing.
    ## It admits exactly the operations the DOM ABI allows on a target.
    wtkDomTarget
    ## The 2D drawing context. Distinct from `DomTarget` because a
    ## CanvasRenderingContext2D is *not* an EventTarget — it has no
    ## `addEventListener` — so the two cannot share a validator, and `Any`
    ## would validate nothing at all.
    wtkDomCanvas
    ## A CanvasGradient. Its own kind for the same reason as Canvas2D: it
    ## shares no operation with any other host type, so `Any` would be the
    ## only alternative and `Any` validates nothing.
    wtkDomGradient
    ## `(Buffer T)` — the VM's typed contiguous storage, lowered to the
    ## corresponding JavaScript typed array. `name` holds the element type
    ## (`F32`, `U16`, …), which is a *refinement* of Int or Float rather than a
    ## web type of its own, so it is carried as a name rather than a `WebType`.
    ##
    ## It is deliberately the same `Buffer` the VM has and the same one FFI
    ## §16.5 names, not a web-only array type: meshing writes vertices into a
    ## buffer in `core/`, and that module compiles for both backends. A separate
    ## web-only type would make the one hot module in the system unshareable.
    wtkBuffer
    ## A `WebGL2RenderingContext`. Its own kind for the same reason `Canvas2D`
    ## is: it shares no operation with any other host type, so `Any` would be
    ## the only alternative and `Any` validates nothing.
    wtkGl
    ## An opaque WebGL resource — buffer, shader, program, texture, vertex
    ## array, or uniform location. `name` says which.
    ##
    ## One kind carrying a name rather than six kinds, because the alternative
    ## is thirty more `case` arms across five exhaustive dispatches for types
    ## that are all opaque handles with no operations of their own. The name is
    ## still compared in `sameType`, so a shader cannot be bound where a buffer
    ## is expected — the same trick `wtkBuffer` uses for its element type.
    wtkGlObject

  WebType* = ref object
    kind*: WebTypeKind
    item*: WebType
    params*: seq[WebType]
    returnType*: WebType
    name*: string
    members*: seq[WebType]
    namedKeys*: seq[string]
    namedTypes*: seq[WebType]
    restType*: WebType
    checkedErrors*: bool
    optionalParams*: seq[bool] # concrete callable declaration shape; empty means required
    errorTypes*: seq[WebType]

  WebExprKind* = enum
    wekNil, wekBool, wekStr, wekSym, wekInt, wekF64,
    wekBinding, wekList, wekPropMap, wekMap, wekNode, wekRange,
    wekIf, wekIfPresent, wekCall, wekBuiltin, wekCheck, wekNot, wekAnd, wekOr,
    wekCoalesce,
    wekBinary, wekDo,
    wekBind, wekSet, wekSetPath, wekWhile, wekLoop, wekRepeat, wekFor,
    wekBreak, wekContinue, wekReturn, wekMatch, wekTry, wekFail,
    wekPath, wekSelector, wekPathOp, wekSend, wekNew, wekEnum, wekDomRender,
    wekDomListener, wekLambda, wekAwait,
    wekSpawn, wekScope, wekYield, wekMessage, wekCallableCall, wekMissing

  WebExpr* = ref object
    kind*: WebExprKind
    typ*: WebType
    loc*: SourceLoc
    text*: string
    boolValue*: bool
    eagerArguments: bool      # wekSend used to dispatch an ordinary message call
    children*: seq[WebExpr]
    external*: bool
    paramTypes*: seq[WebType]
    immutable*: bool
    mutable*: bool
    propCount*: int
    keys*: seq[string]
    startExcluded: bool       # Range: ^!include_start
    patterns*: seq[Value]
    patternScopes: seq[WebPatternScope]
    protectedNames: seq[string] # wekTry: locals shared with handlers and cleanup
    params*: seq[WebParam]     # wekLambda: the inline callback's parameters
    defaultFactory*: string
    argumentOrder*: seq[int]  # named-call evaluation order, before slot reordering

  WebPatternScope = ref object
    bindings: Table[string, string]
    pins: Table[string, string]

  WebParam* = object
    sourceName*: string      ## the name the body binds
    emittedName*: string
    typ*: WebType
    loc*: SourceLoc
    named*: bool             ## declared `^name`; supplied by a prop at the call
    optional*: bool          ## declares `= default`, so it may be omitted
    argName*: string         ## the call-site prop key; `^name local : T` differs
    hasDefault*: bool
    defaultSource*: Value
    defaultExpr*: WebExpr
    namedRest*: bool

  WebFunction* = ref object
    sourceName*: string
    emittedName*: string
    params*: seq[WebParam]
    namedRest*: WebParam
    returnType*: WebType
    body*: WebExpr
    loc*: SourceLoc
    generator*: bool
    async*: bool
    publicExport*: bool
    namespacePath*: seq[string]
    extensionDeclaration*: bool
    checkedErrors*: bool
    errorTypes*: seq[WebType]

  WebNamespace* = ref object
    sourceName*: string
    emittedName*: string
    path*: seq[string]
    functions*: seq[WebFunction]

  WebImportSelection* = object
    sourceName*: string
    localName*: string

  WebImport* = object
    sourcePath*: string
    resolvedPath*: string
    selections*: seq[WebImportSelection]
    reexport*: bool
    loc*: SourceLoc

  WebExtern* = object
    sourceName*: string
    emittedName*: string
    importName*: string
    modulePath*: string
    params*: seq[WebParam]
    returnType*: WebType
    loc*: SourceLoc

  WebField* = object
    sourceName*: string
    emittedName*: string
    typ*: WebType
    optional*: bool

  WebMethod* = ref object
    sourceName*: string
    emittedName*: string
    params*: seq[WebParam]
    returnType*: WebType
    body*: WebExpr
    loc*: SourceLoc
    sourceForm: Value
    declaresOverride*: bool
    annotationSelf*: WebType
    checkedErrors*: bool
    errorTypes*: seq[WebType]
    generator*: bool

  WebConstructor* = ref object
    params*: seq[WebParam]
    body*: WebExpr
    loc*: SourceLoc
    sourceForm: Value
    checkedErrors*: bool
    errorTypes*: seq[WebType]

  WebTypeDecl* = ref object
    sourceName*: string
    emittedName*: string
    parentName*: string
    originId*: string
    fields*: seq[WebField]
    bodyFields*: seq[WebType]
    bodyRest*: WebType
    methods*: seq[WebMethod]
    constructor*: WebConstructor
    implementedProtocols*: seq[string]
    protocolBindings*: Table[string, WebType]
    protocolMethods*: seq[WebImplMethod]
    implementsError*: bool # a Throwable: declared under `Error` or `Fault`
    errorRoot*: bool # declared `: Error` or `: Fault`; the root is not a JS parent
    faultBranch*: bool # under `Fault`: never in rows, not caught by `catch Error`
    loc*: SourceLoc

  WebEnumVariant* = object
    sourceName*: string
    emittedName*: string
    payload*: seq[WebType]

  WebEnumDecl* = ref object
    sourceName*: string
    identityName*: string
    emittedName*: string
    variants*: seq[WebEnumVariant]
    loc*: SourceLoc

  WebProtocolMessage* = ref object
    sourceName*: string
    symbolName*: string
    params*: seq[WebParam]
    returnType*: WebType
    loc*: SourceLoc
    identity*: string
    ownerIdentity*: string
    ownerName*: string
    defaultFactory*: string
    universalDefault*: bool
    selfDependent*: bool
    sourceForm: Value
    generator*: bool

  WebProtocolDecl* = ref object
    sourceName*: string
    emittedName*: string
    messages*: seq[WebProtocolMessage]
    loc*: SourceLoc
    identity*: string
    ownMessages*: seq[WebProtocolMessage]
    parentNames*: seq[string]
    parents*: seq[WebProtocolDecl]
    universal*: bool
    resolvedClosure*: bool

  WebImplMethod* = ref object
    protocolName*: string
    targetName*: string
    message*: WebProtocolMessage
    params*: seq[WebParam]
    returnType*: WebType
    body*: WebExpr
    loc*: SourceLoc
    sourceForm: Value
    inheritedTargetName*: string
    defaultBody*: bool
    annotationSelf*: WebType
    checkedErrors*: bool
    errorTypes*: seq[WebType]
    generator*: bool

  WebImplDecl* = ref object
    protocolName*: string
    targetName*: string
    methods*: seq[WebImplMethod]
    loc*: SourceLoc
    inheritBodies*: bool
    localMethods*: seq[WebImplMethod]
    bindings*: Table[string, WebType]
    assembled*: bool

  WebConstant* = ref object
    sourceName*: string
    emittedName*: string
    typ*: WebType
    value*: WebExpr
    imported*: bool
    loc*: SourceLoc

  WebModule* = ref object
    name*: string
    sourcePath*: string
    ## Base name for emitted artifacts. Empty means "derive it from
    ## sourcePath", which is what a file on disk wants; an embedded block has
    ## no file of its own and names itself.
    assetName*: string
    ## Set only for a block embedded in a host module. It holds *that block's*
    ## text and nothing else, and its presence is what makes the module
    ## embedded: no file exists to import from, so file imports are rejected
    ## and the source map may publish this string instead of reading a path
    ## that would hand a browser the whole server.
    embeddedSource*: string
    embedded*: bool
    ## Set for a module the host provides from its own embedded Gene standard
    ## library (`gene/output_kind`). It has no authored file, but unlike a
    ## `web_module` block it may still import other embedded or authored
    ## modules, so it is loaded into the graph as an ordinary node.
    hostModule*: bool
    ## The `(mod …)` header's position — the one location a diagnostic about
    ## the module *as a whole* (a missing entry, say) can honestly name.
    loc*: SourceLoc
    imports*: seq[WebImport]
    externs*: seq[WebExtern]
    ## Module-level constants: `(let name value)` whose value is a literal.
    ## Emitted as JS `const`. Restricted to literals on purpose — the profile
    ## has no module-initialization phase, and giving it one would need the
    ## ordering, cycle, and provenance contract §2 excludes. A literal needs
    ## none of that: it cannot observe another module, cycle, or have effects.
    constants*: seq[WebConstant]
    functions*: seq[WebFunction]
    types*: seq[WebTypeDecl]
    visibleTypes*: seq[WebTypeDecl]
    enums*: seq[WebEnumDecl]
    visibleEnums*: seq[WebEnumDecl]
    protocols*: seq[WebProtocolDecl]
    visibleProtocols*: seq[WebProtocolDecl]
    impls*: seq[WebImplDecl]
    namespaces*: seq[WebNamespace]
    defaultBodies: seq[WebFunction]
    aliases*: Table[string, WebType]
    emittedAliases: Table[string, WebType]

  WebArtifacts* = object
    js*, ts*, declarations*, sourceMap*, tsSourceMap*: string

  WebFunctionSig = object
    params: seq[WebType]
    ## Empty unless the callee declares a named parameter. It is the parameter
    ## list in declaration order, and `analyzeKnownCall` needs it to map a
    ## call's props onto slots; a callee with no named parameter needs nothing
    ## beyond `params` and does not pay for the copy.
    namedParams: seq[WebParam]
    namedRest: WebParam
    returnType: WebType
    callName: string
    valueName: string
    external: bool
    generator: bool
    async: bool

  WebBinding = object
    typ: WebType
    mutable: bool
    scopeId: int
    emittedName: string
    branchOnly: bool # short-circuit operand with no enclosing JS storage

  WebCallSite = object
    ## One statically resolved call, recorded during the single analysis pass so
    ## asyncness can be propagated over the call graph afterwards instead of by
    ## re-analyzing bodies. `caller` is empty for calls in a method, constructor,
    ## or impl body, which cannot be async and so contribute no edge.
    expr: WebExpr
    callee: string
    caller: string

  WebFunctionValueRef = object
    ## A function referenced as a value. Whether that is legal depends on the
    ## callee's final asyncness, which is not known until propagation ends.
    name: string
    loc: SourceLoc

  WebAnalysis = ref object
    unit: SourceUnit
    signatures: Table[string, WebFunctionSig]
    synchronousDefaults: seq[WebExpr]
    ## Module-level `let` constants, visible to every function body.
    constants: Table[string, WebConstant]
    namespaceValues: Table[string, WebBinding]
    loopDepth: int
    currentReturn: WebType
    asyncDepth: int
    generatorDepth: int
    currentYield: WebType
    scopeDepth: int
    bindingScopeId: int
    nextBindingScopeId: int
    typeDecls: Table[string, WebTypeDecl]
    enumDecls: Table[string, WebEnumDecl]
    protocolDecls: Table[string, WebProtocolDecl]
    errorTypes: HashSet[string]
    faultTypes: HashSet[string]   # Throwables of the Fault branch
    contractTypeValues: Table[string, Value]
    protocolImplTargets: HashSet[string]
    currentTypeName: string
    annotationSelf: WebType
    aliases: Table[string, WebType]
    inProtocolDefault: bool
    implementations: seq[WebImplDecl]
    currentNamespace: seq[string]
    currentNamespaceBinding: string
    currentFunction: string
    # Nearest enclosing form the analyzer has descended through, so a
    # diagnostic about a positionless scalar still names a place in the source.
    currentLoc: SourceLoc
    callSites: seq[WebCallSite]
    functionValueRefs: seq[WebFunctionValueRef]
    pathImports: Table[string, string]
    nextPipelineTemp: int
    ## Set for a module the host embeds from its own standard library. Such a
    ## module is written once for the VM and the browser, so it keeps its
    ## `^^private` helpers: the profile normally spells visibility with the
    ## export list, and an authored browser module cannot ask for both.
    hostModule: bool

  WebEmitter = object
    lines: seq[string]
    lineLocs: seq[SourceLoc]
    indent: int
    nextTemp: int
    typescript: bool
    currentLoc: SourceLoc
    scopeStack: seq[string]
    protectedNames: HashSet[string] # emitted names already declared outside JS try
    nominalTypes: HashSet[string] # decides node-vs-class patterns
    errorTypes: HashSet[string]   # nominal types implementing Error
    # Enclosing function's declared return type, so `wekReturn` can yield the
    # declared unit under a `Nil` signature instead of the given value.
    currentReturnType: WebType

const WebCatchErrorBindingName = "__gene_catch_error"

const jsReserved = [
  # `arguments` and `eval` are not keywords, but ES modules are always strict
  # and strict mode forbids binding either name, so they need the same prefix
  # escape as a reserved word.
  "arguments", "await", "break", "case", "catch", "class", "const", "continue",
  "debugger", "default", "delete", "do", "else", "enum", "eval", "export",
  "extends", "false", "finally", "for", "function", "if", "implements",
  "import", "in", "instanceof", "interface", "let", "new", "null",
  "package", "private", "protected", "public", "return", "static", "super",
  "switch", "this", "throw", "true", "try", "typeof", "undefined", "var",
  "void", "while", "with", "yield"]

# `(Buffer T)`'s element vocabulary, and the JavaScript typed array each one
# lowers to. The set is exactly the intersection of the VM's fixed-width numeric
# refinement types and what JavaScript has a typed array for — so `I64`/`U64`
# are absent, deliberately: `BigInt64Array` exists but its elements are
# `bigint`, which would make a `(Buffer I64)` the one buffer whose reads do not
# compose with F64 math, and silently the slowest thing in any hot loop that
# touched it. A voxel engine wants `U8`, `U16`, `I32`, and `F32`, all of which
# are here.
const bufferElementTypes = [
  "I8", "I16", "I32", "U8", "U16", "U32", "F32", "F64"]

proc jsTypedArrayName(element: string): string =
  case element
  of "I8": "Int8Array"
  of "I16": "Int16Array"
  of "I32": "Int32Array"
  of "U8": "Uint8Array"
  of "U16": "Uint16Array"
  of "U32": "Uint32Array"
  of "F32": "Float32Array"
  of "F64": "Float64Array"
  else: ""

# An element read out of a typed array is a JavaScript `number`. For the float
# buffers that is already the profile's `F64`; for the integer ones it is a
# whole number that still has to become `Int` — which is `bigint` here — before
# it can meet the rest of the profile's Int arithmetic.
proc bufferElementIsFloat(element: string): bool =
  element in ["F32", "F64"]

# WebGL enum arguments, as compile-time-checked strings.
#
# Gene has no keyword literal — `:foo` reads as the two tokens `:` and `foo`,
# because `:` is the type-annotation separator — so an enum argument is spelled
# as a string, the way `dom/create_element` already takes a tag name. The
# string must be a literal and must be in this table, so a typo is a compile
# error naming the position, rather than an `INVALID_ENUM` discovered on a
# frame that renders nothing.
#
# Gene-side names are snake_case per the repository's naming rule; the values
# are the WebGL constant names they stand for.
const glEnums = {
  # buffer targets and usage
  "array": "ARRAY_BUFFER",
  "element_array": "ELEMENT_ARRAY_BUFFER",
  "static": "STATIC_DRAW",
  "dynamic": "DYNAMIC_DRAW",
  "stream": "STREAM_DRAW",
  # shader stages
  "vertex": "VERTEX_SHADER",
  "fragment": "FRAGMENT_SHADER",
  # primitives
  "triangles": "TRIANGLES",
  "triangle_strip": "TRIANGLE_STRIP",
  "lines": "LINES",
  "points": "POINTS",
  # element index and attribute component types
  "u8": "UNSIGNED_BYTE",
  "u16": "UNSIGNED_SHORT",
  "u32": "UNSIGNED_INT",
  "f32": "FLOAT",
  # capabilities
  "depth_test": "DEPTH_TEST",
  "cull_face": "CULL_FACE",
  "blend": "BLEND",
  # depth and face
  "less": "LESS",
  "lequal": "LEQUAL",
  "back": "BACK",
  "front": "FRONT",
  # textures
  "texture_2d": "TEXTURE_2D",
  "rgba": "RGBA",
  "min_filter": "TEXTURE_MIN_FILTER",
  "mag_filter": "TEXTURE_MAG_FILTER",
  "wrap_s": "TEXTURE_WRAP_S",
  "wrap_t": "TEXTURE_WRAP_T",
  "nearest": "NEAREST",
  "linear": "LINEAR",
  "nearest_mipmap_linear": "NEAREST_MIPMAP_LINEAR",
  "clamp_to_edge": "CLAMP_TO_EDGE",
  "repeat": "REPEAT"}.toTable

proc glEnumConstant(name: string): string =
  glEnums.getOrDefault(name, "")

proc glObjectTsType(name: string): string =
  ## The DOM interface behind each `Gl/...` handle.
  ##
  ## Mostly `WebGL` + the name, but not always — `Gl/VertexArray` is
  ## `WebGLVertexArrayObject`, and concatenating blindly produced
  ## `WebGLVertexArray`, which does not exist. `tsc` caught that against
  ## lib.dom.d.ts; `tools/check_host_bindings` could not, because it verifies
  ## the *methods* exist, not the types the emitter writes down.
  case name
  of "VertexArray": "WebGLVertexArrayObject"
  else: "WebGL" & name

# Which arguments of each `gl/...` builtin are enums rather than ordinary
# strings. Positions are into the call's argument list, so 0 is the context.
# A `Str` parameter absent from this table is real text — a shader's source, an
# attribute name — and is passed through untouched.
const glEnumArgs = {
  "gl/enable": @[1],
  "gl/disable": @[1],
  "gl/depth_func": @[1],
  "gl/cull_face": @[1],
  "gl/generate_mipmap": @[1],
  "gl/bind_buffer": @[1],
  "gl/create_shader": @[1],
  "gl/attrib_pointer": @[3],
  "gl/bind_texture": @[1],
  "gl/tex_image_2d": @[1],
  "gl/tex_parameter": @[1, 2, 3],
  "gl/draw_arrays": @[1],
  "gl/draw_elements": @[1, 3]}.toTable

proc glEnumArgPositions(builtin: string): seq[int] =
  glEnumArgs.getOrDefault(builtin, @[])

proc isSym(value: Value, name: string): bool {.inline.} =
  value.kind == vkSymbol and value.symVal == name

proc isPath(value: Value, segments: openArray[string]): bool =
  if value.kind != vkNode or not value.head.isSym("path") or
      value.body.len != segments.len:
    return false
  for i, segment in segments:
    if not value.body[i].isSym(segment): return false
  true

proc callbackParamOptional(typ: WebType, i: int): bool =
  i < typ.optionalParams.len and typ.optionalParams[i]

proc sameType(a, b: WebType): bool =
  if a == nil or b == nil or a.kind != b.kind:
    return false
  case a.kind
  of wtkAny:
    a.name == b.name
  of wtkList:
    sameType(a.item, b.item)
  of wtkTask, wtkStream:
    if not sameType(a.item, b.item) or a.checkedErrors != b.checkedErrors:
      return false
    if a.checkedErrors: sameType(a.errorTypes[0], b.errorTypes[0]) else: true
  of wtkMap:
    a.params.len == 2 and b.params.len == 2 and
      sameType(a.params[0], b.params[0]) and sameType(a.params[1], b.params[1])
  of wtkCallback:
    if a.name != b.name: return false
    if a.params.len != b.params.len or a.namedKeys != b.namedKeys or
        a.checkedErrors != b.checkedErrors or a.errorTypes.len != b.errorTypes.len or
        not sameType(a.returnType, b.returnType):
      return false
    for i in 0 ..< a.params.len:
      if a.callbackParamOptional(i) != b.callbackParamOptional(i) or
          not sameType(a.params[i], b.params[i]): return false
    for i in 0 ..< a.errorTypes.len:
      if not sameType(a.errorTypes[i], b.errorTypes[i]): return false
    true
  of wtkCallable:
    if a.name != b.name or a.params.len != b.params.len or a.namedKeys != b.namedKeys or
        a.checkedErrors != b.checkedErrors or a.errorTypes.len != b.errorTypes.len or
        not sameType(a.returnType, b.returnType): return false
    if (a.restType == nil) != (b.restType == nil): return false
    if a.restType != nil and not sameType(a.restType, b.restType): return false
    for i in 0 ..< a.params.len:
      if not sameType(a.params[i], b.params[i]): return false
    for i in 0 ..< a.namedTypes.len:
      if not sameType(a.namedTypes[i], b.namedTypes[i]): return false
    for i in 0 ..< a.errorTypes.len:
      if not sameType(a.errorTypes[i], b.errorTypes[i]): return false
    true
  of wtkNominal:
    a.name == b.name
  of wtkBuffer:
    # Element type is part of the identity: a `(Buffer F32)` and a
    # `(Buffer U16)` are different typed arrays with different element ranges,
    # and silently accepting one for the other would corrupt vertex data in a
    # way nothing downstream could diagnose.
    a.name == b.name
  of wtkGlObject:
    a.name == b.name
  of wtkGl:
    true
  of wtkUnion:
    if a.members.len != b.members.len: return false
    for i in 0 ..< a.members.len:
      if not sameType(a.members[i], b.members[i]): return false
    true
  else:
    true

proc webType(kind: WebTypeKind, item: WebType = nil): WebType =
  WebType(kind: kind, item: item)

proc unionType(types: varargs[WebType]): WebType =
  var members: seq[WebType]
  for typ in types:
    if typ == nil: continue
    if typ.kind == wtkNever: continue
    let candidates = if typ.kind == wtkUnion: typ.members else: @[typ]
    for candidate in candidates:
      var found = false
      for existing in members:
        if sameType(existing, candidate): found = true
      if not found: members.add candidate
  if members.len == 0: return webType(wtkNever)
  if members.len == 1: return members[0]
  WebType(kind: wtkUnion, members: members)

proc withoutAbsent(typ: WebType): WebType =
  if typ.kind == wtkNil: return webType(wtkNever)
  if typ.kind != wtkUnion: return typ
  var members: seq[WebType]
  for member in typ.members:
    if member.kind != wtkNil: members.add member
  if members.len == 0: webType(wtkNever)
  elif members.len == 1: members[0]
  else: WebType(kind: wtkUnion, members: members)

proc withoutNil(typ: WebType): WebType =
  if typ.kind == wtkNil: return webType(wtkNever)
  if typ.kind != wtkUnion: return typ
  var members: seq[WebType]
  for member in typ.members:
    if member.kind != wtkNil: members.add member
  if members.len == 0: webType(wtkNever)
  elif members.len == 1: members[0]
  else: WebType(kind: wtkUnion, members: members)

proc normalizeMapResult(typ: WebType): WebType =
  if typ.kind == wtkNil: return webType(wtkNil)
  if typ.kind == wtkUnion:
    var normalized: seq[WebType]
    for member in typ.members: normalized.add normalizeMapResult(member)
    return unionType(normalized)
  typ

proc requiredWebParams(params: seq[WebParam]): int =
  for param in params:
    if not param.optional: inc result

proc acceptsWebArity(params: seq[WebParam], count: int): bool =
  count >= requiredWebParams(params) and count <= params.len

proc requiredCallbackParams(typ: WebType): int =
  for i in 0 ..< typ.params.len:
    if i >= typ.optionalParams.len or not typ.optionalParams[i]: inc result

proc callbackType(signature: WebFunctionSig): WebType =
  result = WebType(kind: wtkCallback, returnType: signature.returnType)
  if signature.namedParams.len == 0:
    result.params = signature.params
  else:
    for param in signature.namedParams:
      if not param.named:
        result.params.add param.typ
        result.optionalParams.add param.optional
      elif not param.optional:
        result.namedKeys.add param.argName

proc isCatchErrorForm(form: Value): bool =
  ## `$err` as written: only ever bound to a caught Throwable.
  form.isSym(WebCatchErrorBindingName) or
    (form.kind == vkNode and form.head.isSym("path") and form.body.len == 2 and
     form.body[0].isSym("gene") and form.body[1].isSym("err"))

proc accepts(analysis: WebAnalysis, expected, actual: WebType): bool =
  if expected != nil and actual != nil and expected.kind == wtkNominal and
      actual.kind == wtkNominal and expected.name in ["Throwable", "Error", "Fault"] and
      actual.name in analysis.errorTypes:
    # The roots: Throwable takes every error type, Error and Fault their branch.
    # A value known only as a Throwable may be on either branch, so neither
    # branch root accepts it without a check.
    if expected.name == "Throwable": return true
    if actual.name == "Throwable": return false
    return (expected.name == "Fault") == (actual.name in analysis.faultTypes)
  if expected != nil and expected.kind == wtkPresent and actual != nil:
    # `Present` is every value except nil. A gradual `Any` is checked at run time.
    return actual.kind in {wtkAny, wtkPresent, wtkNever} or
      not (actual.kind == wtkNil or
           (actual.kind == wtkUnion and actual.members.anyIt(it.kind == wtkNil)))
  if expected == nil or actual == nil or expected.kind == wtkAny or
      actual.kind == wtkNever:
    return true
  if expected.kind == wtkCallback and expected.name == "callable context" and
      actual.kind == wtkCallable:
    return true
  if expected.kind == wtkCallable:
    # Admission installs a checked view; it is not a proof of an opaque
    # target's argument/result contract.
    return true
  if actual.kind == wtkUnion:
    for member in actual.members:
      if not accepts(analysis, expected, member): return false
    return true
  if expected.kind == wtkUnion:
    for member in expected.members:
      if accepts(analysis, member, actual): return true
    return false
  if expected.kind == wtkNominal and actual.kind == wtkNominal and
      analysis.typeDecls.hasKey(expected.name) and
      analysis.typeDecls.hasKey(actual.name):
    let expectedOrigin = analysis.typeDecls[expected.name].originId
    var current = actual.name
    while analysis.typeDecls.hasKey(current):
      let declaration = analysis.typeDecls[current]
      if current == expected.name or (expectedOrigin.len > 0 and
          expectedOrigin == declaration.originId): return true
      current = declaration.parentName
  if expected.kind == actual.kind:
    case expected.kind
    of wtkList, wtkTask, wtkStream:
      return accepts(analysis, expected.item, actual.item)
    of wtkCallback:
      if expected.name == "Path" and actual.name != "Path":
        return false
      if expected.name notin ["callable context", "Path"] and
          actual.name in ["message", "Path"]:
        return false
      if actual.namedKeys.len > 0 or expected.params.len < actual.requiredCallbackParams or
          expected.params.len > actual.params.len: return false
      for i in 0 ..< expected.params.len:
        if expected.name == "callable context":
          if expected.params[i].kind != wtkAny and
              not accepts(analysis, actual.params[i], expected.params[i]): return false
        elif not accepts(analysis, expected.params[i], actual.params[i]): return false
      return accepts(analysis, expected.returnType, actual.returnType)
    of wtkMap:
      return accepts(analysis, expected.params[0], actual.params[0]) and
        accepts(analysis, expected.params[1], actual.params[1])
    else: discard
  if expected.kind == wtkNominal and
      analysis.protocolDecls.hasKey(expected.name):
    if analysis.protocolDecls[expected.name].universal: return true
    var target = case actual.kind
      of wtkNominal: actual.name
      of wtkNil: "Nil"
      of wtkStr: "Str"
      of wtkList: "List"
      else: ""
    while target.len > 0:
      if expected.name & "\x1f" & target in analysis.protocolImplTargets:
        return true
      if not analysis.typeDecls.hasKey(target): break
      target = analysis.typeDecls[target].parentName
  sameType(expected, actual)

proc typeName(typ: WebType): string =
  case typ.kind
  of wtkNil: "Nil"
  of wtkBool: "Bool"
  of wtkStr: "Str"
  of wtkSym: "Sym"
  of wtkInt: "Int"
  of wtkF64: "F64"
  of wtkAny: "Any"
  of wtkPresent: "Present"
  of wtkNever: "Never"
  of wtkList: "(List " & typeName(typ.item) & ")"
  of wtkPropMap: "PropMap"
  of wtkMap: "(Map " & typeName(typ.params[0]) & " " & typeName(typ.params[1]) & ")"
  of wtkNode: "Node"
  of wtkRange: "Range"
  of wtkNamespace: "Namespace"
  of wtkDomTarget: "EventTarget"
  of wtkDomCanvas: "Canvas2D"
  of wtkDomGradient: "Gradient"
  of wtkTask: "(Task " & typeName(typ.item) & ")"
  of wtkStream: "(Stream " & typeName(typ.item) & ")"
  of wtkBuffer: "(Buffer " & typ.name & ")"
  of wtkGl: "Gl"
  of wtkGlObject: "Gl/" & typ.name
  of wtkNominal: typ.name
  of wtkUnion:
    var parts: seq[string]
    for member in typ.members: parts.add typeName(member)
    "(| " & parts.join(" ") & ")"
  of wtkCallback:
    if typ.name == "Path": return "Path"
    var params: seq[string]
    for item in typ.params: params.add typeName(item)
    # `Fn`, because that is the spelling a reader can write back into the
    # source. A diagnostic naming a type the profile refuses would be a puzzle.
    "(Fn [" & params.join(" ") & "] " & typeName(typ.returnType) & ")"
  of wtkCallable:
    if typ.name == "bare": return "Callable"
    var params: seq[string]
    for item in typ.params: params.add typeName(item)
    if typ.restType != nil: params.add typeName(typ.restType) & "..."
    "(Callable [" & params.join(" ") & "] " & typeName(typ.returnType) & ")"

proc mangleWebName*(name: string): string
proc jsString(value: string): string

const webHostGlobals = [
  # Bare names the generated module refers to for host facilities. A local or
  # parameter with one of these names is ordinary source — `document` is a
  # perfectly good variable — but emitting it verbatim would shadow the browser
  # object for every line after the declaration. The generated code is what
  # gives way, not the program. Module-level declarations are exported under
  # their Gene names, so they are handled by the export surface instead.
  "document", "window", "navigator", "console", "globalThis", "BigInt",
  "Math", "JSON", "Number", "String", "Boolean", "Object", "Array",
  "Promise", "Symbol", "Error", "TypeError", "RangeError", "URL",
  "setTimeout", "clearTimeout", "parseInt", "parseFloat"]

proc escapeHostGlobal(name: string): string =
  for global in webHostGlobals:
    if name == global: return "$gene_local_" & name
  name

type WebBuiltinError = tuple[name, js, parent: string, fault: bool, fields: string]

const WebBuiltinErrors: array[18, WebBuiltinError] = [
  ## Built-in Throwable types the web runtime defines as classes, which user
  ## code can construct and subtype as on the VM. Fields beyond `_msg` and
  ## `_cause` follow the VM's declarations. MessageFault and CallKindFault are
  ## TypeFaults on the VM; here `catch TypeFault` tests them too.
  ("Error", "$gene_error_root", "", false, ""),
  ("Fault", "$gene_fault_root", "", true, ""),
  ("RuntimeFault", "$gene_runtime_fault", "Fault", true, ""),
  ("RuntimeLaneFault", "$gene_runtime_lane_fault", "RuntimeFault", true, ""),
  ("OrderFault", "$gene_order_fault", "RuntimeFault", true, ""),
  ("ValueProtocolPending", "$gene_value_protocol_pending", "RuntimeFault", true, ""),
  ("ValueNotHashable", "$gene_value_not_hashable", "RuntimeFault", true, ""),
  ("ValueOperationReentry", "$gene_value_operation_reentry", "RuntimeFault", true, ""),
  ("MatchFault", "$gene_match_fault", "Fault", true, ""),
  ("PathMissing", "$gene_path_missing", "Error", false,
   "{^path Any? ^at Any? ^found Any? ^segment Any?}"),
  ("PathExists", "$gene_path_exists", "Error", false, "{^path Any ^key Any}"),
  ("EndOfStream", "$gene_end_of_stream", "Error", false, ""),
  ("AdHocError", "$gene_ad_hoc_error", "Error", false, ""),
  ("AssertionFault", "$gene_assertion_fault", "Fault", true,
   "{^has_comparison Bool? ^actual Any ^expected Any}"),
  ("RefFault", "$gene_ref_fault", "Fault", true, "{^name Str}"),
  ("ReplyAlreadySent", "$gene_reply_already_sent", "Fault", true, ""),
  ("MessageFault", "$gene_message_fault", "Fault", true,
   "{^where Str ^expected Str ^actual Str}"),
  ("CallKindFault", "$gene_call_kind_fault", "Fault", true,
   "{^where Str ^expected Str ^actual Str}")]

proc webBuiltinErrorJs(name: string): string =
  ## The runtime class of a built-in Throwable type, or "" for none.
  for entry in WebBuiltinErrors:
    if entry.name == name: return entry.js
  case name
  of "TypeFault": "$gene_type_fault"
  of "ContractViolation": "$gene_contract_type"
  of "HostError": "$gene_host_error"
  of "HostFault": "$gene_host_fault"
  else: ""

proc tsType(typ: WebType): string =
  case typ.kind
  of wtkNil: "null"
  of wtkBool: "boolean"
  of wtkStr: "string"
  of wtkSym: "symbol"
  of wtkInt: "bigint"
  of wtkF64: "number"
  of wtkAny: "unknown"
  of wtkPresent: "{}"
  of wtkNever: "never"
  of wtkList: "ReadonlyArray<" & tsType(typ.item) & ">"
  of wtkPropMap: "Record<string, unknown>"
  of wtkMap: "GeneMap<" & tsType(typ.params[0]) & ", " & tsType(typ.params[1]) & ">"
  of wtkNode: "GeneNode"
  of wtkRange: "GeneRange"
  of wtkNamespace: "{ [name: string]: unknown }"
  of wtkDomTarget: "EventTarget"
  of wtkDomCanvas: "CanvasRenderingContext2D"
  of wtkDomGradient: "CanvasGradient"
  of wtkTask: "GeneTask<" & tsType(typ.item) & ">"
  of wtkStream: "GeneStream<" & tsType(typ.item) & ">"
  of wtkBuffer: jsTypedArrayName(typ.name)
  of wtkGl: "WebGL2RenderingContext"
  of wtkGlObject: glObjectTsType(typ.name)
  of wtkNominal:
    if typ.name in ["Error", "Fault", "Throwable", "Panic"]: "unknown"
    elif typ.name in ["ContractViolation", "HostError", "HostFault"]: "globalThis.Error"
    elif typ.name == "TypeFault": "globalThis.TypeError"
    elif typ.name == "Call": "GeneNode"
    elif webBuiltinErrorJs(typ.name).len > 0: "any"
    else: mangleWebName(typ.name)
  of wtkUnion:
    var parts: seq[string]
    for member in typ.members: parts.add tsType(member)
    parts.join(" | ")
  of wtkCallback:
    var params: seq[string]
    for i, item in typ.params:
      params.add "arg" & $i & (if typ.callbackParamOptional(i): "?" else: "") & ": " & tsType(item)
    "(" & params.join(", ") & ") => " & tsType(typ.returnType)
  of wtkCallable:
    if typ.name == "bare": "unknown" else: "GeneCallableView"

proc validatorSuffix(typ: WebType): string =
  case typ.kind
  of wtkNil: "nil"
  of wtkBool: "bool"
  of wtkStr: "str"
  of wtkSym: "sym"
  of wtkInt: "int"
  of wtkF64: "f64"
  of wtkAny: (if typ.name == "bound Self": "bound_self" else: "any")
  of wtkPresent: "present"
  of wtkNever: "never"
  of wtkList: "list_" & validatorSuffix(typ.item)
  of wtkPropMap: "prop_map"
  of wtkMap: "map_" & validatorSuffix(typ.params[0]) & "_" & validatorSuffix(typ.params[1])
  of wtkNode: "node"
  of wtkRange: "range"
  of wtkNamespace: "namespace"
  of wtkDomTarget: "event_target"
  of wtkDomCanvas: "canvas2d"
  of wtkDomGradient: "gradient"
  of wtkTask, wtkStream:
    (if typ.kind == wtkTask: "task_" else: "stream_") & validatorSuffix(typ.item) &
      (if typ.checkedErrors: "_error_" & validatorSuffix(typ.errorTypes[0]) else: "")
  of wtkBuffer: "buffer_" & toLowerAscii(typ.name)
  of wtkGl: "gl"
  of wtkGlObject: "gl_" & toLowerAscii(typ.name)
  of wtkNominal: "nominal_" & mangleWebName(typ.name)
  of wtkUnion:
    var parts: seq[string]
    for member in typ.members: parts.add validatorSuffix(member)
    "union_" & parts.join("_")
  of wtkCallback:
    var parts: seq[string]
    for i, param in typ.params:
      parts.add (if typ.callbackParamOptional(i): "optional_" else: "") & validatorSuffix(param)
    for key in typ.namedKeys: parts.add "required_named_" & mangleWebName(key)
    if typ.checkedErrors:
      parts.add "checked"
      for item in typ.errorTypes: parts.add validatorSuffix(item)
    "callback_" & (if typ.name.len > 0: mangleWebName(typ.name) & "_" else: "") &
      parts.join("_") & "_to_" &
      validatorSuffix(typ.returnType)
  of wtkCallable:
    if typ.name == "bare": return "callable"
    var parts: seq[string]
    for item in typ.params: parts.add validatorSuffix(item)
    if typ.restType != nil: parts.add "rest_" & validatorSuffix(typ.restType)
    for i, key in typ.namedKeys:
      parts.add "named_" & mangleWebName(key) & "_" & validatorSuffix(typ.namedTypes[i])
    if typ.checkedErrors:
      parts.add "checked"
      for item in typ.errorTypes: parts.add validatorSuffix(item)
    "callable_" & parts.join("_") & "_to_" & validatorSuffix(typ.returnType)

proc validatorName(typ: WebType): string =
  "$gene_check_" & validatorSuffix(typ)

proc divisorGuard(typ: WebType): string =
  ## `/` and `//` route their divisor through this so a zero divisor raises the
  ## same Gene error the VM raises (`vm.nim` `biDiv`/`biRem`) instead of
  ## producing `Infinity` (F64) or a JS `RangeError` (Int).
  if typ.kind == wtkF64: "$gene_f64_divisor" else: "$gene_int_divisor"

proc locFor(analysis: WebAnalysis, value: Value,
            fallback = SourceLoc()): SourceLoc =
  ## Only containers carry positions, so a diagnostic about a bare symbol,
  ## string, or number would otherwise have none at all. Falling back to the
  ## nearest enclosing form the analyzer descended through gives every
  ## diagnostic a location — the form containing the offending scalar, which is
  ## what a reader needs to find it.
  if value.kind in {vkNode, vkList, vkMap, vkSet, vkHashMap} and
      analysis.unit.locs.hasKey(value.bits):
    analysis.unit.locs[value.bits]
  elif fallback.hasSourceLoc:
    fallback
  else:
    analysis.currentLoc

proc webError(loc: SourceLoc, message: string): ref WebProfileError =
  var prefix = ""
  if loc.hasSourceLoc:
    prefix = loc.sourceName & ":" & $loc.line & ":" & $loc.col & ": "
  newException(WebProfileError, prefix & message)

proc rejectUnknownProps(form: Value, loc: SourceLoc, label: string,
                        admitted: openArray[string]) =
  ## "Anything not admitted here is rejected before emission with a
  ## source-located reason" (archive/docs/workflows.md) has to hold for declaration
  ## properties too. Silently ignoring one turns a typo into a type with no
  ## fields and turns a documented exclusion — Gene spells derive as
  ## `^derive [P]` on the type, and `^repr native_wrapper` forbids direct
  ## construction — into a silently dropped prop.
  for key in form.props.keys:
    if key in admitted: continue
    case key
    of "derive":
      raise webError(loc,
        "derive is outside the web profile: it remains VM module-initialization behavior")
    of "repr", "native":
      raise webError(loc, label & " ^" & key &
        " is outside the web profile: native representations require the native loader")
    of "effects":
      raise webError(loc,
        "^effects is outside the web profile: static effect rows are reserved and browser authority is explicit")
    of "private":
      raise webError(loc, label & " ^private is outside the web profile: " &
        "web module visibility is the emitted export list")
    else:
      raise webError(loc, label & " got unexpected named argument: " & key)

proc parseWebType(value: Value, loc: SourceLoc): WebType =
  if value.kind == vkSymbol:
    if value.symVal.len > 1 and value.symVal.endsWith("?"):
      return unionType(parseWebType(newSym(value.symVal[0 .. ^2]), loc),
                       webType(wtkNil))
    case value.symVal
    of "Nil": return webType(wtkNil)
    of "Present": return webType(wtkPresent)
    of "Bool": return webType(wtkBool)
    of "Str": return webType(wtkStr)
    of "StrBuilder":
      raise webError(loc, "StrBuilder is not provided by the web profile")
    of "Sym": return webType(wtkSym)
    of "Int": return webType(wtkInt)
    of "F64": return webType(wtkF64)
    of "Any": return webType(wtkAny)
    of "Callable": return WebType(kind: wtkCallable, name: "bare",
                                    returnType: webType(wtkAny))
    of "Path": return WebType(kind: wtkCallback, name: "Path",
                               params: @[webType(wtkAny)],
                               returnType: webType(wtkAny))
    of "Never": return webType(wtkNever)
    of "PropMap": return webType(wtkPropMap)
    of "Node": return webType(wtkNode)
    of "Range": return webType(wtkRange)
    of "Namespace": return webType(wtkNamespace)
    of "EventTarget": return webType(wtkDomTarget)
    of "Canvas2D": return webType(wtkDomCanvas)
    of "Gradient": return webType(wtkDomGradient)
    of "Gl": return webType(wtkGl)
    of "Gl/Buffer", "Gl/Shader", "Gl/Program", "Gl/Texture",
       "Gl/VertexArray", "Gl/UniformLocation":
      # A slash-qualified annotation reaches here already flattened to one
      # symbol. Without this arm it fell through to the nominal case and became
      # a *different* type that printed the same name, so a mismatch reported
      # "expected Gl/Program, got Gl/Program".
      return WebType(kind: wtkGlObject,
                     name: value.symVal[3 .. ^1])
    else:
      return WebType(kind: wtkNominal, name: value.symVal)
  # `Gl/Program` and friends read as a path, the same slash-qualified spelling
  # the VM uses for `device/Buffer`. The handle types have no operations of
  # their own, so the name is the whole type.
  if value.kind == vkNode and value.head.isSym("path") and
      value.body.len == 2 and value.body[0].isSym("Gl") and
      value.body[1].kind == vkSymbol:
    const glObjects = ["Buffer", "Shader", "Program", "Texture",
                       "VertexArray", "UniformLocation"]
    if value.body[1].symVal notin glObjects:
      raise webError(loc, "unknown Gl handle type: Gl/" &
        value.body[1].symVal & " (expected one of " & glObjects.join(", ") & ")")
    return WebType(kind: wtkGlObject, name: value.body[1].symVal)
  if value.kind == vkNode and value.head.isSym("List") and
      value.body.len == 1:
    return webType(wtkList, parseWebType(value.body[0], loc))
  if value.kind == vkNode and value.head.isSym("Buffer") and
      value.body.len == 1:
    if value.body[0].kind != vkSymbol or
        value.body[0].symVal notin bufferElementTypes:
      raise webError(loc, "Buffer element type must be one of " &
        bufferElementTypes.join(", ") & ", got " & value.body[0].print())
    return WebType(kind: wtkBuffer, name: value.body[0].symVal)
  if value.kind == vkNode and value.head.isSym("Callable"):
    if value.body.len != 2 or value.body[0].kind != vkList:
      raise webError(loc, "Callable signature expects a parameter vector and result type")
    result = WebType(kind: wtkCallable, returnType: parseWebType(value.body[1], loc))
    for i, parameter in value.body[0].listItems:
      var rest = NIL
      if parameter.kind == vkSymbol and parameter.symVal.len > 3 and parameter.symVal.endsWith("..."):
        rest = newSym(parameter.symVal[0 ..< parameter.symVal.len - 3])
      elif parameter.kind == vkNode and parameter.head.isSym("...") and parameter.body.len == 1:
        rest = parameter.body[0]
      if rest.kind != vkNil:
        if i != value.body[0].listItems.high:
          raise webError(loc, "Callable repeated parameter must be last")
        result.restType = parseWebType(rest, loc)
      else:
        result.params.add parseWebType(parameter, loc)
    for key, item in value.props:
      case key
      of "named":
        if item.kind != vkMap: raise webError(loc, "Callable ^named must be a map")
        for name, typ in item.mapEntries:
          result.namedKeys.add name
          result.namedTypes.add parseWebType(typ, loc)
      of "errors":
        if item.kind != vkList: raise webError(loc, "Callable ^errors must be a list")
        result.checkedErrors = true
        for typ in item.listItems: result.errorTypes.add parseWebType(typ, loc)
      else: raise webError(loc, "Callable signature got unexpected argument: " & key)
    return
  if value.kind == vkNode and value.head.isSym("Callback"):
    # `Callback` was a profile-only synonym for `Fn` and it is refused here so
    # that one spelling means one thing on both backends. The VM never had it:
    # it accepts the annotation at the declaration and raises "unsupported type
    # annotation" when a function is passed through one, which is the latest
    # possible moment. A synonym the profile accepts and the VM explodes on is
    # exactly the divergence §D3.1 exists to prevent, so it goes rather than
    # spreads. This refusal must stay ahead of the nominal-type fallthrough
    # below, which would otherwise read `(Callback [A] R)` as a nominal type
    # named "Callback" and emit working code for it.
    raise webError(loc, "function types are spelled (Fn [A ...] R); " &
      "`Callback` is not a type on the VM, so it is not portable")
  if value.kind == vkNode and value.head.isSym("Fn") and
      value.body.len == 2 and value.body[0].kind == vkList:
    result = webType(wtkCallback)
    for paramType in value.body[0].listItems:
      if not paramType.isSym(","):
        result.params.add parseWebType(paramType, loc)
    result.returnType = parseWebType(value.body[1], loc)
    return
  if value.kind == vkNode and value.head.isSym("Map") and value.body.len == 2:
    return WebType(kind: wtkMap,
      params: @[parseWebType(value.body[0], loc), parseWebType(value.body[1], loc)])
  if value.kind == vkNode and (value.head.isSym("Task") or value.head.isSym("Stream")):
    if value.body.len notin [1, 2]:
      raise webError(loc, "web Task/Stream type expects an item and optional error type")
    result = webType(if value.head.isSym("Task"): wtkTask else: wtkStream,
      parseWebType(value.body[0], loc))
    if value.body.len == 2:
      result.checkedErrors = true
      result.errorTypes = @[parseWebType(value.body[1], loc)]
    return
  if value.kind == vkNode and value.head.isSym("?") and value.body.len == 1:
    return unionType(parseWebType(value.body[0], loc), webType(wtkNil))
  if value.kind == vkNode and value.head.isSym("|") and value.body.len >= 2:
    var members: seq[WebType]
    for member in value.body: members.add parseWebType(member, loc)
    return WebType(kind: wtkUnion, members: members)
  if value.kind == vkNode and value.head.kind == vkSymbol and
      value.body.len >= 1:
    return WebType(kind: wtkNominal, name: value.head.symVal)
  raise webError(loc, "unsupported web type annotation: " & value.print())

proc webTypeHasSelf(typ: WebType): bool =
  if typ == nil: return false
  if typ.kind == wtkNominal and typ.name == "Self": return true
  if webTypeHasSelf(typ.item) or webTypeHasSelf(typ.returnType) or
      webTypeHasSelf(typ.restType): return true
  for types in [typ.params, typ.members, typ.namedTypes, typ.errorTypes]:
    for item in types:
      if webTypeHasSelf(item): return true

proc bindWebSelf(typ, selfType: WebType): WebType =
  if typ == nil or not webTypeHasSelf(typ): return typ
  if typ.kind == wtkNominal and typ.name == "Self": return selfType
  result = WebType()
  result[] = typ[]
  result.item = bindWebSelf(typ.item, selfType)
  result.returnType = bindWebSelf(typ.returnType, selfType)
  result.restType = bindWebSelf(typ.restType, selfType)
  result.params = @[]
  for item in typ.params: result.params.add bindWebSelf(item, selfType)
  result.members = @[]
  for item in typ.members: result.members.add bindWebSelf(item, selfType)
  result.namedTypes = @[]
  for item in typ.namedTypes: result.namedTypes.add bindWebSelf(item, selfType)
  result.errorTypes = @[]
  for item in typ.errorTypes: result.errorTypes.add bindWebSelf(item, selfType)

proc hasBoundSelf(typ: WebType): bool =
  if typ == nil: return false
  if typ.kind == wtkAny and typ.name == "bound Self": return true
  if hasBoundSelf(typ.item) or hasBoundSelf(typ.returnType) or hasBoundSelf(typ.restType): return true
  for items in [typ.params, typ.members, typ.namedTypes, typ.errorTypes]:
    for item in items:
      if hasBoundSelf(item): return true

proc expandWebAliases(analysis: WebAnalysis, typ: WebType, depth = 0): WebType =
  if typ == nil: return nil
  if depth > 100: raise webError(analysis.currentLoc, "recursive type alias")
  if typ.kind == wtkNominal and analysis.aliases.hasKey(typ.name):
    return analysis.expandWebAliases(analysis.aliases[typ.name], depth + 1)
  result = WebType()
  result[] = typ[]
  result.item = analysis.expandWebAliases(typ.item, depth + 1)
  result.returnType = analysis.expandWebAliases(typ.returnType, depth + 1)
  result.restType = analysis.expandWebAliases(typ.restType, depth + 1)
  result.params = @[]
  for item in typ.params: result.params.add analysis.expandWebAliases(item, depth + 1)
  result.members = @[]
  for item in typ.members: result.members.add analysis.expandWebAliases(item, depth + 1)
  result.namedTypes = @[]
  for item in typ.namedTypes: result.namedTypes.add analysis.expandWebAliases(item, depth + 1)
  result.errorTypes = @[]
  for item in typ.errorTypes: result.errorTypes.add analysis.expandWebAliases(item, depth + 1)

proc parseAbstractAnnotation(analysis: WebAnalysis, expr: Value, loc: SourceLoc): WebType =
  analysis.expandWebAliases(parseWebType(expr, loc))

proc parseAnnotation(analysis: WebAnalysis, expr: Value, loc: SourceLoc): WebType =
  result = analysis.parseAbstractAnnotation(expr, loc)
  if webTypeHasSelf(result):
    if analysis.annotationSelf == nil:
      raise webError(loc, "Self requires a declaring receiver type")
    result = bindWebSelf(result, analysis.annotationSelf)

proc sourceTypeHasSelf(expr: Value): bool =
  case expr.kind
  of vkSymbol: expr.symVal in ["Self", "Self?"]
  of vkNode:
    if sourceTypeHasSelf(expr.head): return true
    for item in expr.body:
      if sourceTypeHasSelf(item): return true
    for _, item in expr.props:
      if sourceTypeHasSelf(item): return true
    false
  of vkList:
    for item in expr.listItems:
      if sourceTypeHasSelf(item): return true
    false
  of vkMap:
    for _, item in expr.mapEntries:
      if sourceTypeHasSelf(item): return true
    false
  else: false

proc messageSignatureHasSelf(form: Value): bool =
  if form.body.len > 1 and sourceTypeHasSelf(form.body[1]): return true
  if form.body.len > 3 and sourceTypeHasSelf(form.body[3]): return true
  form.props.hasKey("errors") and sourceTypeHasSelf(form.props["errors"])

proc signatureUsesSelf(analysis: WebAnalysis, form: Value): bool =
  if messageSignatureHasSelf(form): return true
  if form.body.len > 1 and form.body[1].kind == vkList:
    let params = form.body[1].listItems
    for i in 1 ..< params.len:
      if params[i - 1].isSym(":") and
          webTypeHasSelf(analysis.parseAbstractAnnotation(params[i], analysis.locFor(form))):
        return true
  if form.body.len > 3 and form.body[2].isSym(":") and
      webTypeHasSelf(analysis.parseAbstractAnnotation(form.body[3], analysis.locFor(form))):
    return true
  if form.props.hasKey("errors") and form.props["errors"].kind == vkList:
    for item in form.props["errors"].listItems:
      if webTypeHasSelf(analysis.parseAbstractAnnotation(item, analysis.locFor(form))): return true
  false

proc webOverrideFlag(form: Value, loc: SourceLoc): bool =
  if not form.props.hasKey("override"): return false
  if form.props["override"].kind != vkBool:
    raise webError(loc, "^override requires a literal Bool")
  form.props["override"].boolVal

proc contractTypeValue(analysis: WebAnalysis, typ: WebType): Value =
  ## Reify only signature metadata, then use the same exact comparator as GIR.
  ## Nominal identities include their defining module rather than an alias name.
  if typ == nil: return NIL
  case typ.kind
  of wtkNominal:
    if analysis.typeDecls.hasKey(typ.name):
      let decl = analysis.typeDecls[typ.name]
      let identity = "nominal:" & (if decl.originId.len > 0: decl.originId else: typ.name)
      if analysis.contractTypeValues.hasKey(identity): return analysis.contractTypeValues[identity]
      let parent = if decl.parentName.len > 0:
        analysis.contractTypeValue(WebType(kind: wtkNominal, name: decl.parentName)) else: NIL
      let value = newType(identity, parent, @[], @[], nil)
      analysis.contractTypeValues[identity] = value
      return value
    if analysis.protocolDecls.hasKey(typ.name):
      if analysis.protocolDecls[typ.name].identity == "gene.Error": return newSym("Error")
      return newSym("protocol:" & analysis.protocolDecls[typ.name].identity)
    newSym(typ.name)
  of wtkList, wtkTask, wtkStream:
    let head = case typ.kind
      of wtkList: "List"
      of wtkTask: "Task"
      else: "Stream"
    var body = @[contractTypeValue(analysis, typ.item)]
    for error in typ.errorTypes: body.add contractTypeValue(analysis, error)
    newNode(newSym(head), body = body)
  of wtkUnion:
    var members: seq[Value]
    for item in typ.members: members.add contractTypeValue(analysis, item)
    newNode(newSym("|"), body = members)
  of wtkMap:
    newNode(newSym("Map"), body = @[
      contractTypeValue(analysis, typ.params[0]), contractTypeValue(analysis, typ.params[1])])
  of wtkCallable, wtkCallback:
    var parameters: seq[Value]
    for item in typ.params: parameters.add contractTypeValue(analysis, item)
    if typ.restType != nil:
      parameters.add newNode(newSym("..."), body = @[contractTypeValue(analysis, typ.restType)])
    var props = initPropTable()
    if typ.namedKeys.len > 0:
      var named = initPropTable()
      for i, key in typ.namedKeys: named[key] = contractTypeValue(analysis, typ.namedTypes[i])
      props["named"] = newMap(named)
    if typ.checkedErrors:
      var errors: seq[Value]
      for item in typ.errorTypes: errors.add contractTypeValue(analysis, item)
      props["errors"] = newList(errors)
    newNode(newSym(if typ.kind == wtkCallable: "Callable" else: typ.name),
      body = @[newList(parameters), contractTypeValue(analysis, typ.returnType)], props = props)
  else:
    newSym(typeName(typ))

proc webSignatureValue(analysis: WebAnalysis, params: seq[WebParam],
                       returnType: WebType, source: Value, loc: SourceLoc,
                       selfType: WebType): Value =
  let proto = FunctionProto(name: "message", sourceLoc: loc,
    params: @["self"], paramTypes: @[NIL], paramDefaults: @[ParamDefault()],
    requiredPositional: 1, returnType: contractTypeValue(analysis, returnType))
  for param in params:
    let typ = contractTypeValue(analysis, param.typ)
    if param.named:
      proto.namedParams.add NamedParam(arg: param.argName, local: param.sourceName,
        typeExpr: typ, defaultValue: ParamDefault(optional: param.optional))
    else:
      proto.params.add param.sourceName
      proto.paramTypes.add typ
      proto.paramDefaults.add ParamDefault(optional: param.optional)
      if not param.optional: inc proto.requiredPositional
  var errors: seq[Value]
  let checked = source.kind == vkNode and source.props.hasKey("errors")
  if checked:
    for error in source.props["errors"].listItems:
      errors.add contractTypeValue(analysis, bindWebSelf(parseWebType(error, loc), selfType))
  newFunction("message", proto.params, proto, nil, checked, errors)

proc validateWebSignature(analysis: WebAnalysis, expectedParams, actualParams: seq[WebParam],
                          expectedResult, actualResult: WebType,
                          expectedSource, actualSource: Value, loc: SourceLoc,
                          expectedSelf, actualSelf: WebType, label: string) =
  let expected = webSignatureValue(analysis, expectedParams, expectedResult,
                                   expectedSource, loc, expectedSelf)
  let actual = webSignatureValue(analysis, actualParams, actualResult,
                                 actualSource, loc, actualSelf)
  let mismatch = callableSignatureMismatch(expected, actual)
  if mismatch.len > 0:
    raise webError(loc, label & " has incompatible " & mismatch)

proc bindWebParams(params: seq[WebParam], selfType: WebType): seq[WebParam] =
  for param in params:
    var bound = param
    bound.typ = bindWebSelf(param.typ, selfType)
    result.add bound

proc mangleWebName*(name: string): string =
  for c in name:
    case c
    of 'A'..'Z', 'a'..'z', '0'..'9', '_': result.add c
    of '$': result.add "$$"
    of '?': result.add "$q"
    of '!': result.add "$b"
    of '-': result.add "$h"
    else:
      result.add "$x"
      result.add toHex(ord(c), 2)
  if result.len == 0:
    result = "$e"
  elif result[0] in {'0'..'9'}:
    result = "$n$" & result
  elif result in jsReserved:
    result = "$r$" & result

proc isJsImportName(name: string): bool =
  if name.len == 0 or name[0] notin {'A'..'Z', 'a'..'z', '_', '$'}:
    return false
  for c in name:
    if c notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '$'}:
      return false
  true

proc typeAllowsNil(typ: WebType): bool =
  if typ.kind == wtkNil: return true
  if typ.kind == wtkUnion:
    for member in typ.members:
      if typeAllowsNil(member): return true

proc parseParams(analysis: WebAnalysis, value: Value,
                 fnLoc: SourceLoc, allowNamed = false, abstractSelf = false,
                 declarationDefaults = true): seq[WebParam] =
  ## Positional parameters, and — where `allowNamed` — the `^name : T` form.
  ##
  ## The reader keeps a vector flat, so `^name` arrives as the symbol `^`
  ## followed by the name, which is the same shape `Compiler.paramSpecs` reads
  ## on the VM. Both spellings of the marker are accepted there and both are
  ## accepted here, so a declaration does not mean different things by backend.
  ##
  ## A named parameter is still an ordinary JavaScript positional slot: the
  ## declaration order is the emitted order and `analyzeKnownCall` reorders the
  ## call's props into it. That keeps the lowering allocation-free — an options
  ## object per call is exactly the cost this codebase's hot paths refuse — and
  ## it is sound because the profile always knows the callee statically.
  if value.kind != vkList:
    raise webError(fnLoc, "web function requires a parameter vector")
  let loc = analysis.locFor(value, fnLoc)
  let items = value.listItems
  var i = 0
  var sawOptional = false
  while i < items.len:
    var named = false
    if items[i].isSym("^") or items[i].isSym("^^"):
      if not allowNamed:
        raise webError(loc, "named parameters are available on web module " &
          "functions only; this declaration takes positional parameters")
      named = true
      inc i
      if i >= items.len or items[i].isSym(":"):
        raise webError(loc, "named web parameter requires a name")
    let nameItem = items[i]
    if not named:
      let glued = gluedAnnotationProblem(nameItem,
        if i + 1 < items.len: items[i + 1] else: NIL)
      if glued.len > 0: raise webError(loc, glued)
    var argName = ""
    var local = ""
    var hasAlias = false
    if named and nameItem.kind == vkNode and nameItem.head.isSym("msg") and
        nameItem.props.len == 0 and nameItem.meta.len == 0 and
        not nameItem.nodeImmutable and nameItem.body.len == 2 and
        nameItem.body[0].kind == vkSymbol and nameItem.body[1].kind == vkSymbol:
      argName = nameItem.body[0].symVal
      local = nameItem.body[1].symVal
      hasAlias = true
      if argName.endsWith("...") or local.endsWith("..."):
        raise webError(loc, "named rest parameter cannot have a local alias")
      if ':' in argName or ':' in local:
        raise webError(loc, "invalid named web parameter '^" & argName & ":" & local & "'")
    elif nameItem.kind == vkSymbol:
      argName = nameItem.symVal
      local = argName
      if named and ':' in argName:
        raise webError(loc, "invalid named web parameter '^" & argName &
          "'; write '^name:local' for a local alias or put spaces around ':' for a type annotation")
    else:
      raise webError(loc,
        if named: "named web parameter requires a name"
        else: "web parameters must be simple named bindings")
    if named and not hasAlias and argName.endsWith("...") and argName.len > 3:
      let restName = argName[0 ..< argName.len - 3]
      var j = i + 1
      var typ = webType(wtkAny)
      if j < items.len and items[j].isSym(":"):
        if j + 1 >= items.len or items[j + 1].isSym("="):
          raise webError(loc, "web named rest parameter '" & restName &
            "' requires a type after ':'")
        typ = if abstractSelf: analysis.parseAbstractAnnotation(items[j + 1], loc)
              else: analysis.parseAnnotation(items[j + 1], loc)
        j += 2
      if j < items.len and items[j].isSym("="):
        raise webError(loc, "web named rest parameter '" & restName &
          "' cannot have a default")
      result.add WebParam(sourceName: restName,
                          emittedName: escapeHostGlobal(mangleWebName(restName)), typ: typ,
                          loc: loc, named: false, optional: false,
                          argName: restName, namedRest: true)
      i = j
      continue
    if argName.endsWith("...") and not named:
      raise webError(loc, "positional rest parameters are outside the web profile")
    let j = i + 1
    if j + 1 >= items.len or not items[j].isSym(":"):
      raise webError(loc,
        "exported web parameter '" & argName & "' requires an annotation")
    if items[j + 1].isSym("="):
      raise webError(loc, "web parameter '" & argName &
        "' requires a type annotation before its default")
    let typ = if abstractSelf: analysis.parseAbstractAnnotation(items[j + 1], loc)
              else: analysis.parseAnnotation(items[j + 1], loc)
    let hasDefault = j + 2 < items.len and items[j + 2].isSym("=")
    var defaultSource = NIL
    if hasDefault:
      if not declarationDefaults:
        raise webError(loc, "js/fn parameters cannot declare Gene defaults")
      if j + 3 >= items.len:
        raise webError(loc, "web parameter default requires a value")
      defaultSource = items[j + 3]
    # Only `= default` makes a parameter omissible, as in the VM.
    let optional = hasDefault
    if not named:
      if not optional and sawOptional:
        raise webError(loc, "required positional parameter cannot follow an optional positional parameter")
      sawOptional = sawOptional or optional
    result.add WebParam(sourceName: local,
                        emittedName: escapeHostGlobal(mangleWebName(local)), typ: typ,
                        loc: loc, named: named,
                        optional: optional,
                        argName: argName, hasDefault: hasDefault,
                        defaultSource: defaultSource)
    i = j + (if hasDefault: 4 else: 2)

proc inferredParams(analysis: WebAnalysis, value: Value, expected: WebType,
                    fnLoc: SourceLoc): seq[WebParam] =
  ## Parameters for a callback whose types come from the expected `Callback`
  ## rather than from annotations. Only plain positional names are accepted;
  ## anything else still has to say what it means.
  let loc = analysis.locFor(value, fnLoc)
  var index = 0
  for item in value.listItems:
    if item.kind != vkSymbol or item.isSym(",") or item.isSym("^") or
        item.isSym("^^") or item.isSym(":"):
      raise webError(loc,
        "an inferred web callback takes plain positional parameters")
    result.add WebParam(sourceName: item.symVal,
                        emittedName: escapeHostGlobal(mangleWebName(item.symVal)),
                        typ: expected.params[index], loc: loc,
                        argName: item.symVal)
    inc index

proc containsForm(value: Value, name: string): bool =
  if value.kind != vkNode: return false
  if value.head.isSym("quote"): return false
  if value.head.isSym(name): return true
  if containsForm(value.head, name): return true
  for _, item in value.props:
    if containsForm(item, name): return true
  for item in value.body:
    if containsForm(item, name): return true

proc containsDefaultControl(value: Value): bool =
  if value.kind == vkList:
    for item in value.listItems:
      if containsDefaultControl(item): return true
    return false
  if value.kind == vkMap:
    for _, item in value.mapEntries:
      if containsDefaultControl(item): return true
    return false
  if value.kind != vkNode: return false
  if value.head.isSym("quote") or value.head.isSym("fn"): return false
  if value.head.kind == vkSymbol and
      value.head.symVal in ["return", "yield", "break", "continue"]:
    return true
  if containsDefaultControl(value.head): return true
  for _, item in value.props:
    if containsDefaultControl(item): return true
  for item in value.body:
    if containsDefaultControl(item): return true

proc webGeneratorMarker(form: Value, loc: SourceLoc): bool =
  let flag = form.props.getOrDefault("generator", FALSE)
  if flag.kind != vkBool:
    raise webError(loc, "^generator requires a literal Bool")
  flag.boolVal

proc parseFunctionHeader(analysis: WebAnalysis, form: Value): WebFunction =
  let loc = analysis.locFor(form)
  if form.body.len < 5 or form.body[0].kind != vkSymbol or
      form.body[1].kind != vkList:
    raise webError(loc,
      "web function requires a name, annotated parameters, return type, and body")
  if not form.body[2].isSym(":"):
    raise webError(loc,
      "exported web function '" & form.body[0].symVal &
      "' requires a return annotation")
  let parsed = parseParams(analysis, form.body[1], loc, allowNamed = true)
  result = WebFunction(sourceName: form.body[0].symVal,
                       emittedName: mangleWebName(form.body[0].symVal),
                       returnType: analysis.parseAnnotation(form.body[3], loc), loc: loc)
  for param in parsed:
    if param.namedRest:
      if result.namedRest.namedRest:
        raise webError(loc, "duplicate web named rest parameter")
      result.namedRest = param
    else:
      result.params.add param
  # `async` is not a syntactic property of one body — see `resolveAsync`.
  result.generator = webGeneratorMarker(form, loc)

proc validateCallableProps(analysis: WebAnalysis, form: Value,
                           loc: SourceLoc, label: string, allowOverride = false) =
  var admitted = (if allowOverride: @["errors", "override", "generator", "jit"]
                  else: @["errors", "generator", "jit"])
  if analysis.hostModule: admitted.add "private"
  rejectUnknownProps(form, loc, label, admitted)
  if webGeneratorMarker(form, loc) and form.head.isSym("ctor"):
    raise webError(loc, "a constructor cannot be a generator")
  if not form.props.hasKey("errors"): return
  let row = form.props["errors"]
  if row.kind != vkList:
    raise webError(loc, label & " ^errors must be a type vector")
  var seen = initHashSet[string]()
  for item in row.listItems:
    if item.isSym(","): continue
    let typ = analysis.parseAnnotation(item, loc)
    if typ.kind == wtkNever: continue
    if typ.kind != wtkNominal:
      raise webError(loc, label & " ^errors entries must name Error types")
    if typ.name in seen: continue
    seen.incl typ.name
    if typ.name == "Throwable" or typ.name in analysis.faultTypes:
      raise webError(loc, "Fault types are unchecked; remove " & typ.name &
        " from ^errors")
    if typ.name != "Error" and typ.name notin analysis.errorTypes:
      raise webError(loc, label & " ^errors type " & typ.name &
        " does not implement Error")

proc isWebErrorType(analysis: WebAnalysis, typ: WebType): bool =
  case typ.kind
  of wtkNominal: typ.name == "Error" or typ.name in analysis.errorTypes
  of wtkUnion:
    if typ.members.len == 0: return false
    for member in typ.members:
      if not analysis.isWebErrorType(member): return false
    true
  else: false

proc webErrorRow(analysis: WebAnalysis, form: Value, loc: SourceLoc): seq[WebType] =
  if not form.props.hasKey("errors"): return
  for item in form.props["errors"].listItems:
    let typ = analysis.parseAnnotation(item, loc)
    if typ.kind == wtkNever: continue
    if not result.anyIt(sameType(it, typ)): result.add typ

proc parseWebImport(form: Value, loc: SourceLoc,
                    importerPath: string): WebImport =
  if form.body.len == 1 and form.body[0].kind == vkList and not form.props.hasKey("from"):
    raise webError(loc, "web imports must use a namespace before a group, e.g. $path/[Predicate]")
  let spec =
    try: parseImportSpec(form, loc)
    except GeneError as error: raise webError(loc, error.msg)
  if spec.pkgName.len > 0:
    raise webError(loc, "package imports are outside the web profile")
  if spec.wildcard:
    raise webError(loc, "wildcard imports are outside the web profile")
  result.reexport = spec.reexport
  result.loc = loc
  if spec.fromModule:
    result.sourcePath = spec.modulePath
    if not (result.sourcePath.startsWith("./") or
            result.sourcePath.startsWith("../")):
      raise webError(loc, "web imports must use a relative module path")
    result.resolvedPath = normalizedPath(
      absolutePath(parentDir(importerPath) / result.sourcePath))
    if splitFile(result.resolvedPath).ext.len == 0:
      result.resolvedPath.add ".gene"
  else:
    # A namespace import can only name an embedded standard-library module:
    # `(import $output_kind/[detect])`. The source comes from the executable
    # rather than the filesystem, and the graph key is one no authored file can
    # have, so the emitted artifacts stay unique.
    if spec.alias.len > 0:
      raise webError(loc,
        "namespace-valued imports are outside the web profile")
    let modulePath = spec.nsSegments.join("/")
    if embeddedModuleSource(modulePath).len == 0:
      raise webError(loc, "web imports must use a relative module path or an " &
        "embedded gene/ module such as $output_kind")
    result.sourcePath = modulePath
    result.resolvedPath = embeddedModuleKey(modulePath)
  for selection in spec.selections:
    result.selections.add WebImportSelection(sourceName: selection.name,
                                             localName: selection.local)

proc parseWebExtern(analysis: WebAnalysis, form: Value,
                    loc: SourceLoc): WebExtern =
  if form.body.len != 4 or form.body[0].kind != vkSymbol or
      form.body[1].kind != vkList or not form.body[2].isSym(":"):
    raise webError(loc,
      "js/fn requires a name, annotated parameters, and return type")
  rejectUnknownProps(form, loc, "js/fn", ["from", "import"])
  if not form.props.hasKey("from") or form.props["from"].kind != vkString:
    raise webError(loc, "js/fn requires a Str ^from module specifier")
  result.sourceName = form.body[0].symVal
  result.emittedName = "$js_" & mangleWebName(result.sourceName)
  result.modulePath = form.props["from"].strVal
  if result.modulePath.len == 0:
    raise webError(loc, "js/fn ^from must not be empty")
  result.importName = result.sourceName
  if form.props.hasKey("import"):
    if form.props["import"].kind != vkString or
        form.props["import"].strVal.len == 0:
      raise webError(loc, "js/fn ^import must be a non-empty Str")
    result.importName = form.props["import"].strVal
  if not isJsImportName(result.importName):
    raise webError(loc, "js/fn ^import must be a JavaScript identifier")
  # Foreign signatures describe the host's fixed call shape, with no Gene
  # body/binder in which to evaluate a default.
  result.params = parseParams(analysis, form.body[1], loc, declarationDefaults = false)
  result.returnType = analysis.parseAnnotation(form.body[3], loc)
  result.loc = loc

proc validateWebMessageName(name: string, loc: SourceLoc) =
  if name.len > 1 and name.endsWith("!"):
    raise webError(loc,
      "message names may not end in !; trailing ! is reserved for fexpr calls")

proc parseProtocolParams(analysis: WebAnalysis, value: Value,
                         loc: SourceLoc): seq[WebParam]

proc parseWebTypeDecl(analysis: WebAnalysis, form: Value,
                      loc: SourceLoc): WebTypeDecl =
  if form.body.len < 1 or form.body[0].kind != vkSymbol:
    raise webError(loc, "web type requires a name")
  rejectUnknownProps(form, loc, "type", ["props", "body"])
  result = WebTypeDecl(sourceName: form.body[0].symVal,
    emittedName: mangleWebName(form.body[0].symVal), loc: loc,
    originId: loc.sourceName & "\x1f" & form.body[0].symVal)
  if result.sourceName == "Self": raise webError(loc, "Self is reserved")
  let selfType = WebType(kind: wtkNominal, name: result.sourceName)
  let savedSelf = analysis.annotationSelf
  analysis.annotationSelf = selfType
  defer: analysis.annotationSelf = savedSelf
  var memberStart = 1
  if form.body.len > 1 and form.body[1].isSym(":"):
    if form.body.len < 3:
      raise webError(loc, "web type ':' requires a parent type")
    if form.body[2].kind != vkSymbol:
      raise webError(loc, "web type parent must be a declared type name")
    if form.body[2].symVal == "Throwable":
      raise webError(loc, "a web type extends Error or Fault, not Throwable")
    if form.body[2].symVal in ["Error", "Fault"]:
      # `Error` and `Fault` are built-in roots, not emitted classes. Their two
      # fields are inherited by every Throwable.
      result.implementsError = true
      result.errorRoot = true
      result.faultBranch = form.body[2].symVal == "Fault"
      result.fields.add WebField(sourceName: "_msg", emittedName: "_msg",
        typ: analysis.parseAnnotation(newSym("Str?"), loc), optional: true)
      result.fields.add WebField(sourceName: "_cause", emittedName: "_cause",
        typ: analysis.parseAnnotation(newSym("Throwable?"), loc), optional: true)
    else:
      result.parentName = form.body[2].symVal
    memberStart = 3
  if form.props.hasKey("props"):
    let fields = form.props["props"]
    if fields.kind != vkMap:
      raise webError(loc, "web type ^props must be a property map")
    for name, annotation in fields.mapEntries:
      if result.errorRoot and name in ["_msg", "_cause"]:
        raise webError(loc, "type " & result.sourceName &
          " redeclares inherited field: " & name)
      let typ = analysis.parseAnnotation(annotation, loc)
      result.fields.add WebField(sourceName: name,
        emittedName: mangleWebName(name), typ: typ,
        optional: typeAllowsNil(typ))
  if form.props.hasKey("body"):
    let schema = form.props["body"]
    if schema.kind != vkList:
      raise webError(loc, "web type ^body must be a type vector")
    var annotations: seq[Value]
    for annotation in schema.listItems:
      if not annotation.isSym(","): annotations.add annotation
    for i, annotation in annotations:
      if annotation.kind == vkSymbol and annotation.symVal.endsWith("..."):
        if result.bodyRest != nil or i != annotations.high:
          raise webError(loc, "web type ^body accepts one final repeated type")
        result.bodyRest = analysis.parseAnnotation(
          newSym(annotation.symVal[0 .. ^4]), loc)
      else:
        if result.bodyRest != nil:
          raise webError(loc, "web type ^body repeated type must be final")
        result.bodyFields.add analysis.parseAnnotation(annotation, loc)
  for i in memberStart ..< form.body.len:
    let member = form.body[i]
    if member.kind != vkNode or member.head.kind != vkSymbol:
      raise webError(loc, "web type body accepts ctor and message declarations")
    if member.head.symVal == "ctor":
      if result.constructor != nil or member.body.len < 1:
        raise webError(loc, "web type accepts one non-empty ctor declaration")
      result.constructor = WebConstructor(
        params: parseParams(analysis, member.body[0], loc), loc: loc,
        sourceForm: member)
    elif member.head.symVal == "message":
      if member.body.len < 5 or member.body[0].kind != vkSymbol or
          member.body[1].kind != vkList or not member.body[2].isSym(":"):
        raise webError(loc, "web message requires name, parameters, return, and body")
      validateWebMessageName(member.body[0].symVal, loc)
      let methodDecl = WebMethod(sourceName: member.body[0].symVal,
        emittedName: mangleWebName(member.body[0].symVal),
        params: bindWebParams(parseProtocolParams(analysis, member.body[1], loc), selfType),
        returnType: analysis.parseAnnotation(member.body[3], loc), loc: loc,
        sourceForm: member, declaresOverride: webOverrideFlag(member, loc),
        annotationSelf: selfType, generator: webGeneratorMarker(member, loc))
      result.methods.add methodDecl
    else:
      raise webError(loc, "web type member '" & member.head.symVal &
        "' is unsupported")

proc parseWebEnumDecl(analysis: WebAnalysis, form: Value, loc: SourceLoc): WebEnumDecl =
  if form.body.len < 2 or form.body[0].kind != vkSymbol:
    raise webError(loc, "web enum requires a name and variants")
  rejectUnknownProps(form, loc, "enum", [])
  result = WebEnumDecl(sourceName: form.body[0].symVal,
    identityName: form.body[0].symVal,
    emittedName: mangleWebName(form.body[0].symVal), loc: loc)
  var start = 1
  if form.body[1].kind == vkList: start = 2 # erased generic parameters
  for i in start ..< form.body.len:
    let variant = form.body[i]
    if variant.kind == vkSymbol:
      result.variants.add WebEnumVariant(sourceName: variant.symVal,
        emittedName: mangleWebName(variant.symVal))
    elif variant.kind == vkNode and variant.head.kind == vkSymbol:
      # Only the ordered tuple payload is consumed. Named fields would be a
      # struct variant, which this profile does not emit, so accepting them
      # silently would drop them.
      rejectUnknownProps(variant, loc,
        "enum variant " & variant.head.symVal, [])
      var payload: seq[WebType]
      for annotation in variant.body:
        payload.add analysis.parseAnnotation(annotation, loc)
      result.variants.add WebEnumVariant(sourceName: variant.head.symVal,
        emittedName: mangleWebName(variant.head.symVal), payload: payload)
    else:
      raise webError(loc, "unsupported web enum variant")

proc parseProtocolParams(analysis: WebAnalysis, value: Value,
                         loc: SourceLoc): seq[WebParam] =
  if value.kind != vkList:
    raise webError(loc, "web protocol message requires a parameter vector")
  var items: seq[Value]
  for item in value.listItems:
    if not item.isSym(","): items.add item
  var i = 0
  if items.len > 0 and items[0].isSym("self"):
    inc i
    if items.len >= 3 and items[1].isSym(":"):
      if not items[2].isSym("Self"):
        raise webError(loc, "web explicit receiver annotation must be Self")
      i = 3
  result = parseParams(analysis, newList(items[i .. ^1]), loc, abstractSelf = true)

proc bodyAnnotationsHaveSelf(analysis: WebAnalysis, form: Value, quoteDepth = 0): bool

proc parseWebProtocolDecl(analysis: WebAnalysis, form: Value,
                          loc: SourceLoc): WebProtocolDecl =
  if form.body.len < 1 or form.body[0].kind != vkSymbol:
    raise webError(loc, "web protocol requires a name")
  rejectUnknownProps(form, loc, "protocol", ["inherit", "universal"])
  result = WebProtocolDecl(sourceName: form.body[0].symVal,
    emittedName: mangleWebName(form.body[0].symVal), loc: loc,
    identity: loc.sourceName & "\x1f" & form.body[0].symVal)
  if result.sourceName == "Self": raise webError(loc, "Self is reserved")
  if form.props.hasKey("inherit"):
    if form.props["inherit"].kind != vkList:
      raise webError(loc, "protocol ^inherit requires a list")
    for parent in form.props["inherit"].listItems:
      if parent.kind != vkSymbol:
        raise webError(loc, "web protocol parents must be statically named")
      result.parentNames.add parent.symVal
  if form.props.hasKey("universal"):
    if form.props["universal"].kind != vkBool:
      raise webError(loc, "protocol ^universal requires a literal Bool")
    result.universal = form.props["universal"].boolVal
  for i in 1 ..< form.body.len:
    let member = form.body[i]
    if member.kind != vkNode or not member.head.isSym("message") or
        member.body.len < 4 or member.body[0].kind != vkSymbol or
        member.body[1].kind != vkList or not member.body[2].isSym(":"):
      raise webError(loc, "web protocol accepts message signatures")
    let name = member.body[0].symVal
    validateWebMessageName(name, loc)
    # A signature's `^errors` row is erased; the types in it are checked on the
    # impl side, where `impl Error for T` has already been registered.
    rejectUnknownProps(member, loc, "protocol message " & name, ["errors", "generator"])
    result.messages.add WebProtocolMessage(sourceName: name,
      symbolName: "$" & result.emittedName & "$" & mangleWebName(name),
      params: parseProtocolParams(analysis, member.body[1], loc),
      returnType: analysis.parseAbstractAnnotation(member.body[3], loc), loc: loc,
      identity: result.identity & "\x1f" & name,
      ownerIdentity: result.identity, ownerName: result.sourceName, sourceForm: member,
      defaultFactory: (if member.body.len > 4:
        "$" & result.emittedName & "$" & mangleWebName(name) & "$default" else: ""),
      universalDefault: result.universal and member.body.len > 4,
      selfDependent: analysis.bodyAnnotationsHaveSelf(member),
      generator: webGeneratorMarker(member, loc))
  result.ownMessages = result.messages

proc findProtocolMessage(declaration: WebProtocolDecl,
                         name: string): WebProtocolMessage =
  for message in declaration.ownMessages:
    if message.sourceName == name: return message
  for messageDecl in declaration.messages:
    if messageDecl.sourceName == name:
      if result != nil:
        raise newException(WebProfileError, "ambiguous web protocol message " & name)
      result = messageDecl
  if result != nil: return
  raise newException(WebProfileError,
    "web protocol " & declaration.sourceName & " has no message " & name)

proc parseWebImplDecl(analysis: WebAnalysis, form: Value,
                      loc: SourceLoc): WebImplDecl =
  if form.body.len < 3 or form.body[0].kind != vkSymbol or
      not form.body[1].isSym("for") or form.body[2].kind != vkSymbol:
    raise webError(loc, "web impl requires `impl Protocol for Type`")
  rejectUnknownProps(form, loc, "impl", ["override"])
  result = WebImplDecl(protocolName: form.body[0].symVal,
    targetName: form.body[2].symVal, loc: loc, inheritBodies: webOverrideFlag(form, loc))
  if not analysis.protocolDecls.hasKey(result.protocolName):
    raise webError(loc, "unknown web protocol: " & result.protocolName)
  if not analysis.typeDecls.hasKey(result.targetName) and
      result.targetName notin ["Nil", "Str", "List"]:
    raise webError(loc,
      "web impl target must be a declared type or the builtin Nil, Str, or List")
  let protocol = analysis.protocolDecls[result.protocolName]
  for i in 3 ..< form.body.len:
    let member = form.body[i]
    if member.kind != vkNode or not member.head.isSym("message") or
        member.body.len < 5 or
        member.body[1].kind != vkList or not member.body[2].isSym(":"):
      raise webError(loc, "web impl accepts message definitions")
    rejectUnknownProps(member, loc, "impl message", ["errors", "generator", "jit"])
    var messageDecl: WebProtocolMessage
    if member.body[0].kind == vkSymbol:
      validateWebMessageName(member.body[0].symVal, loc)
      for candidate in protocol.messages:
        if candidate.sourceName == member.body[0].symVal:
          if messageDecl != nil:
            raise webError(loc, "ambiguous impl message; qualify its protocol identity")
          messageDecl = candidate
      if messageDecl == nil:
        raise webError(loc, "unknown impl message " & member.body[0].symVal)
    elif member.body[0].kind == vkNode and member.body[0].head.isSym("msg") and
        member.body[0].body.len == 2:
      let ownerName = member.body[0].body[0].symVal
      let messageName = member.body[0].body[1].symVal
      if not analysis.protocolDecls.hasKey(ownerName):
        raise webError(loc, "unknown message protocol " & ownerName)
      let qualified = findProtocolMessage(analysis.protocolDecls[ownerName], messageName)
      for candidate in protocol.messages:
        if candidate.identity == qualified.identity: messageDecl = candidate
      if messageDecl == nil:
        raise webError(loc, "message is outside the implemented protocol closure")
    else:
      raise webError(loc, "web impl message must have a static name")
    result.methods.add WebImplMethod(protocolName: result.protocolName,
      targetName: result.targetName, message: messageDecl,
      params: parseProtocolParams(analysis, member.body[1], loc),
      returnType: analysis.parseAbstractAnnotation(member.body[3], loc), loc: loc,
      sourceForm: member, generator: webGeneratorMarker(member, loc))
  result.localMethods = result.methods

proc protocolIdentities(protocol: WebProtocolDecl): seq[WebProtocolDecl] =
  var pending = @[protocol]
  var seen = initHashSet[string]()
  while pending.len > 0:
    let current = pending.pop()
    if current.identity in seen: continue
    seen.incl current.identity
    result.add current
    pending.add current.parents

proc bodyAnnotationsHaveSelf(analysis: WebAnalysis, form: Value, quoteDepth = 0): bool =
  if form.kind == vkList:
    for child in form.listItems:
      if analysis.bodyAnnotationsHaveSelf(child, quoteDepth): return true
    return false
  if form.kind == vkMap:
    for _, child in form.mapEntries:
      if analysis.bodyAnnotationsHaveSelf(child, quoteDepth): return true
    return false
  if form.kind != vkNode: return false
  if form.head.isSym("quote"): return false
  var nestedDepth = quoteDepth
  if form.head.isSym("quasiquote"): inc nestedDepth
  elif form.head.isSym("unquote") and quoteDepth > 0: dec nestedDepth
  if quoteDepth == 0 and not form.head.isSym("quasiquote"):
    if form.head.isSym("type"): return false
    if form.head.isSym("message") and analysis.signatureUsesSelf(form): return true
    if form.head.isSym("fn"):
      for i, part in form.body:
        if part.kind == vkList:
          for j in 1 ..< part.listItems.len:
            if part.listItems[j - 1].isSym(":") and webTypeHasSelf(
                analysis.parseAbstractAnnotation(part.listItems[j], analysis.locFor(form))): return true
        if part.isSym(":") and i + 1 < form.body.len and webTypeHasSelf(
            analysis.parseAbstractAnnotation(form.body[i + 1], analysis.locFor(form))): return true
    if form.head.kind == vkSymbol and form.head.symVal in ["let", "var", "const"] and
        form.body.len > 2 and form.body[1].isSym(":") and webTypeHasSelf(
          analysis.parseAbstractAnnotation(form.body[2], analysis.locFor(form))): return true
  for child in form.body:
    if analysis.bodyAnnotationsHaveSelf(child, nestedDepth): return true
  false

proc resolveWebProtocols(analysis: WebAnalysis) =
  var states = initTable[string, int]()
  proc resolve(protocol: WebProtocolDecl) =
    if protocol.identity.len == 0: protocol.identity = "builtin:" & protocol.sourceName
    if states.getOrDefault(protocol.identity) == 2: return
    if protocol.resolvedClosure:
      states[protocol.identity] = 2
      return
    if states.getOrDefault(protocol.identity) == 1:
      raise webError(protocol.loc, "circular protocol inheritance")
    states[protocol.identity] = 1
    for name in protocol.parentNames:
      if not analysis.protocolDecls.hasKey(name):
        raise webError(protocol.loc, "unknown protocol parent " & name)
      protocol.parents.add analysis.protocolDecls[name]
    var closure: seq[WebProtocolMessage]
    var seen = initHashSet[string]()
    for parent in protocol.parents:
      resolve(parent)
      for message in parent.messages:
        if message.identity notin seen:
          seen.incl message.identity
          closure.add message
    if protocol.ownMessages.len == 0 and protocol.parentNames.len == 0 and
        protocol.parents.len == 0:
      protocol.ownMessages = protocol.messages
    var ownNames = initHashSet[string]()
    for message in protocol.ownMessages:
      if message.sourceName in ownNames:
        raise webError(message.loc, "duplicate protocol message " & message.sourceName)
      ownNames.incl message.sourceName
      if message.identity.len == 0:
        message.identity = protocol.identity & "\x1f" & message.sourceName
        message.ownerIdentity = protocol.identity
        message.ownerName = protocol.sourceName
      if message.identity notin seen:
        seen.incl message.identity
        closure.add message
    protocol.messages = closure
    if protocol.universal:
      for message in closure:
        if message.sourceForm.kind != vkNode or message.sourceForm.body.len <= 4:
          raise webError(protocol.loc, "universal protocol messages require defaults")
        if (message.selfDependent or analysis.bodyAnnotationsHaveSelf(message.sourceForm)):
          raise webError(protocol.loc, "universal protocol cannot depend on abstract Self")
    states[protocol.identity] = 2
    protocol.resolvedClosure = true
  for _, protocol in analysis.protocolDecls: resolve(protocol)

proc webReceiverType(name: string): WebType =
  case name
  of "Nil": webType(wtkNil)
  of "Str": webType(wtkStr)
  of "List": webType(wtkList, webType(wtkAny))
  else: WebType(kind: wtkNominal, name: name)

proc inheritedWebMethod(analysis: WebAnalysis, receiverName, identity: string): WebImplMethod =
  var name = receiverName
  while analysis.typeDecls.hasKey(name):
    for methodDecl in analysis.typeDecls[name].protocolMethods:
      if methodDecl.message.identity == identity: return methodDecl
    name = analysis.typeDecls[name].parentName

proc concreteWebMessage(analysis: WebAnalysis, receiver: WebType,
                        message: WebProtocolMessage): WebProtocolMessage =
  result = WebProtocolMessage()
  result[] = message[]
  let name = case receiver.kind
    of wtkNominal: receiver.name
    of wtkNil: "Nil"
    of wtkStr: "Str"
    of wtkList: "List"
    else: ""
  var provider = inheritedWebMethod(analysis, name, message.identity)
  if provider == nil:
    for impl in analysis.implementations:
      if impl.targetName == name:
        for candidate in impl.methods:
          if candidate.message.identity == message.identity: provider = candidate
  if provider != nil:
    result.params = provider.params
    result.returnType = provider.returnType
  else:
    # An existential/opaque receiver supplies no concrete Self proof at this
    # call site. The selected implementation's own emitted boundaries still
    # enforce its retained concrete contract on every invocation.
    result.params = bindWebParams(message.params, webType(wtkAny))
    result.returnType = bindWebSelf(message.returnType, webType(wtkAny))

proc resolveWebImplementations(analysis: WebAnalysis) =
  var active = initHashSet[string]()
  var pairs = initHashSet[string]()
  for impl in analysis.implementations:
    let key = analysis.protocolDecls[impl.protocolName].identity & "\x1f" &
      contractTypeValue(analysis, webReceiverType(impl.targetName)).print()
    if key in pairs: raise webError(impl.loc, "duplicate impl " & impl.protocolName)
    pairs.incl key
  proc assemble(impl: WebImplDecl) =
    if impl.assembled: return
    let key = impl.protocolName & "\x1f" & impl.targetName
    if key in active: raise webError(impl.loc, "circular impl inheritance")
    active.incl key
    let protocol = analysis.protocolDecls[impl.protocolName]
    let receiver = webReceiverType(impl.targetName)
    let parentName = if analysis.typeDecls.hasKey(impl.targetName):
      analysis.typeDecls[impl.targetName].parentName else: ""
    var parent = parentName
    var inheritedBindings = initTable[string, WebType]()
    while analysis.typeDecls.hasKey(parent):
      for candidate in analysis.implementations:
        if candidate.targetName == parent: assemble(candidate)
      for identity, binding in analysis.typeDecls[parent].protocolBindings:
        if inheritedBindings.hasKey(identity) and
            not signatureTypeEqual(contractTypeValue(analysis, inheritedBindings[identity]),
                                   contractTypeValue(analysis, binding)):
          raise webError(impl.loc, "incompatible inherited Self bindings")
        inheritedBindings[identity] = binding
      parent = analysis.typeDecls[parent].parentName
    for identity in protocolIdentities(protocol):
      impl.bindings[identity.identity] = inheritedBindings.getOrDefault(identity.identity,
        (if identity.universal: nil else: receiver))
      analysis.protocolImplTargets.incl(identity.sourceName & "\x1f" & impl.targetName)
    impl.methods = @[]
    for message in protocol.messages:
      let ancestor = inheritedWebMethod(analysis, parentName, message.identity)
      let bound = impl.bindings.getOrDefault(message.ownerIdentity, receiver)
      let requiredParams = bindWebParams(message.params, bound)
      let requiredResult = bindWebSelf(message.returnType, bound)
      var selected: WebImplMethod
      for local in impl.localMethods:
        if local.message.identity == message.identity:
          if selected != nil: raise webError(impl.loc, "duplicate impl message " & message.sourceName)
          if ancestor != nil and analysis.signatureUsesSelf(local.sourceForm):
            raise webError(local.loc, "Self is forbidden in a replacement signature")
          local.params = bindWebParams(local.params, receiver)
          local.returnType = bindWebSelf(local.returnType, receiver)
          local.annotationSelf = receiver
          selected = local
      if selected == nil and ancestor != nil:
        selected = WebImplMethod(protocolName: impl.protocolName, targetName: impl.targetName,
          message: message, params: ancestor.params, returnType: ancestor.returnType,
          sourceForm: ancestor.sourceForm, inheritedTargetName: parentName,
          annotationSelf: ancestor.annotationSelf, loc: impl.loc,
          generator: ancestor.generator)
      if selected == nil and message.sourceForm.kind == vkNode and message.sourceForm.body.len > 4:
        selected = WebImplMethod(protocolName: impl.protocolName, targetName: impl.targetName,
          message: message, params: requiredParams, returnType: requiredResult,
          sourceForm: message.sourceForm, defaultBody: true, annotationSelf: bound, loc: impl.loc,
          generator: message.generator)
      if selected == nil:
        raise webError(impl.loc, "impl is missing message " & message.sourceName)
      if message.sourceForm.kind == vkNode:
        analysis.validateWebSignature(requiredParams, selected.params, requiredResult,
          selected.returnType, message.sourceForm, selected.sourceForm, impl.loc,
          bound, selected.annotationSelf, "impl " & impl.protocolName & " for " & impl.targetName)
      if ancestor != nil:
        analysis.validateWebSignature(ancestor.params, selected.params, ancestor.returnType,
          selected.returnType, ancestor.sourceForm, selected.sourceForm, impl.loc,
          ancestor.annotationSelf, selected.annotationSelf, "inherited message " & message.sourceName)
      impl.methods.add selected
    if analysis.typeDecls.hasKey(impl.targetName):
      let typ = analysis.typeDecls[impl.targetName]
      for methodDecl in impl.methods:
        for existing in typ.protocolMethods:
          if existing.message.identity == methodDecl.message.identity:
            raise webError(impl.loc, "conflicting impl message " & methodDecl.message.sourceName)
        typ.protocolMethods.add methodDecl
      for identity, binding in impl.bindings:
        if typ.protocolBindings.hasKey(identity) and
            not signatureTypeEqual(contractTypeValue(analysis, typ.protocolBindings[identity]),
                                   contractTypeValue(analysis, binding)):
          raise webError(impl.loc, "conflicting protocol Self bindings")
        typ.protocolBindings[identity] = binding
    impl.assembled = true
    active.excl key
  for impl in analysis.implementations: assemble(impl)

proc findField(analysis: WebAnalysis, typ: WebType,
               name: string, lookup = true): WebType =
  if typ == nil or typ.kind != wtkNominal or
      not analysis.typeDecls.hasKey(typ.name):
    return nil
  var declaration = analysis.typeDecls[typ.name]
  while declaration != nil:
    for field in declaration.fields:
      if field.sourceName == name:
        return (if lookup and field.optional: unionType(field.typ, webType(wtkNil)) else: field.typ)
    if declaration.parentName.len == 0 or
        not analysis.typeDecls.hasKey(declaration.parentName): break
    declaration = analysis.typeDecls[declaration.parentName]

proc pathFieldType(analysis: WebAnalysis, typ: WebType, key: string): WebType =
  if typ.kind in {wtkNil}: return webType(wtkNil)
  if typ.kind == wtkUnion:
    var results: seq[WebType]
    for member in typ.members:
      let found = analysis.pathFieldType(member, key)
      if found == nil: return nil
      results.add found
    return unionType(results)
  analysis.findField(typ, key)

proc analysisFields(analysis: WebAnalysis,
                    declaration: WebTypeDecl): seq[WebField] =
  if declaration.parentName.len > 0 and
      analysis.typeDecls.hasKey(declaration.parentName):
    result.add analysis.analysisFields(
      analysis.typeDecls[declaration.parentName])
  result.add declaration.fields

proc analysisBodySchema(analysis: WebAnalysis,
                        declaration: WebTypeDecl): tuple[
                          fixed: seq[WebType], rest: WebType] =
  if declaration.parentName.len > 0 and
      analysis.typeDecls.hasKey(declaration.parentName):
    result = analysis.analysisBodySchema(
      analysis.typeDecls[declaration.parentName])
  result.fixed.add declaration.bodyFields
  if declaration.bodyRest != nil: result.rest = declaration.bodyRest

proc findBodyType(analysis: WebAnalysis, typ: WebType,
                  index: int): WebType =
  if typ == nil or typ.kind != wtkNominal or index < 0 or
      not analysis.typeDecls.hasKey(typ.name): return nil
  let schema = analysis.analysisBodySchema(analysis.typeDecls[typ.name])
  if index < schema.fixed.len: schema.fixed[index]
  else: schema.rest

proc findMethod(analysis: WebAnalysis, typ: WebType,
                name: string): WebMethod =
  if typ == nil or typ.kind != wtkNominal or
      not analysis.typeDecls.hasKey(typ.name):
    return nil
  var declaration = analysis.typeDecls[typ.name]
  while declaration != nil:
    for methodDecl in declaration.methods:
      if methodDecl.sourceName == name: return methodDecl
    if declaration.parentName.len == 0 or
        not analysis.typeDecls.hasKey(declaration.parentName): break
    declaration = analysis.typeDecls[declaration.parentName]

proc validateDirectWebMethods(analysis: WebAnalysis, declarations: seq[WebTypeDecl]) =
  for declaration in declarations:
    var seen = initHashSet[string]()
    for methodDecl in declaration.methods:
      if methodDecl.sourceName in seen:
        raise webError(methodDecl.loc, "duplicate type message " & methodDecl.sourceName)
      seen.incl methodDecl.sourceName
      let inherited = analysis.findMethod(webReceiverType(declaration.parentName),
                                           methodDecl.sourceName)
      if (inherited != nil) != methodDecl.declaresOverride:
        raise webError(methodDecl.loc, methodDecl.sourceName &
          (if inherited == nil: " declares ^override but has no inherited target"
           else: " requires ^^override"))
      if inherited != nil:
        if analysis.signatureUsesSelf(methodDecl.sourceForm):
          raise webError(methodDecl.loc, "Self is forbidden in a replacement signature")
        analysis.validateWebSignature(inherited.params, methodDecl.params,
          inherited.returnType, methodDecl.returnType, inherited.sourceForm,
          methodDecl.sourceForm, methodDecl.loc,
          inherited.annotationSelf, webReceiverType(declaration.sourceName),
          "type message " & declaration.sourceName & "/" & methodDecl.sourceName)

proc findConstructor(analysis: WebAnalysis,
                     declaration: WebTypeDecl): WebConstructor =
  var current = declaration
  while current != nil:
    if current.constructor != nil: return current.constructor
    if current.parentName.len == 0 or
        not analysis.typeDecls.hasKey(current.parentName): break
    current = analysis.typeDecls[current.parentName]

proc findVariant(declaration: WebEnumDecl,
                 name: string): WebEnumVariant =
  for variant in declaration.variants:
    if variant.sourceName == name: return variant
  raise newException(WebProfileError,
    "web enum " & declaration.sourceName & " has no variant " & name)

proc builtinImplTarget(typ: WebType): string =
  if typ == nil: return ""
  case typ.kind
  of wtkNil: "Nil"
  of wtkStr: "Str"
  of wtkList: "List"
  else: ""

proc implFunctionName(protocolName, targetName, messageName: string): string =
  "$gene_impl_protocol_" & mangleWebName(protocolName) & "_" &
    mangleWebName(targetName) & "_" & mangleWebName(messageName)

proc analyzeExpr(analysis: WebAnalysis, value: Value,
                 bindings: var Table[string, WebBinding],
                 expected: WebType = nil): WebExpr

proc analyzeParameterBindings(analysis: WebAnalysis, params: var seq[WebParam],
                               bindings: var Table[string, WebBinding],
                               allowAsync = false) =
  var seen = initHashSet[string]()
  for i, param in params:
    if param.sourceName in seen:
      raise webError(param.loc, "duplicate web parameter: " & param.sourceName)
    seen.incl param.sourceName
    if param.hasDefault:
      if containsDefaultControl(param.defaultSource):
        raise webError(param.loc, "web parameter defaults must produce a value, without non-local control flow")
      params[i].defaultExpr = analysis.analyzeExpr(param.defaultSource, bindings, param.typ)
      if not allowAsync:
        analysis.synchronousDefaults.add params[i].defaultExpr
    bindings[param.sourceName] = WebBinding(typ: param.typ,
      scopeId: analysis.bindingScopeId, emittedName: param.emittedName)

proc emittedBinding(name: string, binding: WebBinding): string =
  if binding.emittedName.len > 0: binding.emittedName else: mangleWebName(name)

proc requireWebBinding(name: string, binding: WebBinding, loc: SourceLoc) =
  if binding.branchOnly:
    raise webError(loc, "web binding '" & name &
      "' is only available inside its declaring branch")

template enterBindingScope(analysis: WebAnalysis) =
  # Distinct JS names keep an initializer (or an earlier closure) looking at
  # the outer binding, even when the JS declarations share a block.
  let previous = analysis.bindingScopeId
  inc analysis.nextBindingScopeId
  analysis.bindingScopeId = analysis.nextBindingScopeId
  defer: analysis.bindingScopeId = previous

proc webBindingNames(bindings: Table[string, WebBinding]): Table[string, string] =
  for name, binding in bindings:
    result[name] = emittedBinding(name, binding)

proc declareWebBinding(analysis: WebAnalysis, bindings: var Table[string, WebBinding],
                       name: string, typ: WebType, mutable: bool,
                       loc = SourceLoc()) =
  if bindings.hasKey(name) and bindings[name].scopeId == analysis.bindingScopeId:
    raise webError(loc, "duplicate web binding: " & name)
  let base = escapeHostGlobal(mangleWebName(name))
  let emitted = if analysis.bindingScopeId == 0: base
                else: "$macro_" & $analysis.bindingScopeId & "_" & base
  bindings[name] = WebBinding(typ: typ, mutable: mutable,
    scopeId: analysis.bindingScopeId, emittedName: emitted)

proc usesAsyncPrimitive(expr: WebExpr): bool

proc copyBindings(bindings: Table[string, WebBinding]):
    Table[string, WebBinding] =
  result = initTable[string, WebBinding]()
  for name, binding in bindings:
    result[name] = binding

proc analyzeSequence(analysis: WebAnalysis, forms: openArray[Value],
                     bindings: var Table[string, WebBinding],
                     expected: WebType = nil,
                     loc = SourceLoc()): WebExpr =
  result = WebExpr(kind: wekDo, typ: webType(wtkNil), loc: loc)
  if forms.len == 0:
    result.children.add WebExpr(kind: wekNil, typ: webType(wtkNil), loc: loc)
    return
  for i, form in forms:
    let itemExpected = if i == forms.high: expected else: nil
    result.children.add analysis.analyzeExpr(form, bindings, itemExpected)
  result.typ = result.children[^1].typ

proc analyzeBlock(analysis: WebAnalysis, forms: openArray[Value],
                  bindings: Table[string, WebBinding], expected: WebType,
                  loc: SourceLoc): WebExpr =
  analysis.enterBindingScope()
  var inner = copyBindings(bindings)
  analysis.analyzeSequence(forms, inner, expected, loc)

proc analyzeHeader(analysis: WebAnalysis, form: Value,
                   bindings: Table[string, WebBinding], expected: WebType = nil): WebExpr =
  analysis.enterBindingScope()
  var inner = copyBindings(bindings)
  analysis.analyzeExpr(form, inner, expected)

proc bindPattern(analysis: WebAnalysis, pattern: Value, targetType: WebType,
                 bindings: var Table[string, WebBinding],
                 mutable = false) =
  case pattern.kind
  of vkSymbol:
    if pattern.symVal != "_":
      analysis.declareWebBinding(bindings, pattern.symVal, targetType, mutable)
  of vkList:
    let itemType =
      if targetType != nil and targetType.kind == wtkList: targetType.item
      else: webType(wtkAny)
    for item in pattern.listItems:
      if item.kind == vkSymbol and item.symVal.endsWith("..."):
        let name = item.symVal[0 .. ^4]
        if name != "_":
          bindPattern(analysis, newSym(name), webType(wtkList, itemType),
                      bindings, mutable)
      elif not item.isSym(","):
        bindPattern(analysis, item, itemType, bindings, mutable)
  of vkMap:
    for _, item in pattern.mapEntries:
      bindPattern(analysis, item, webType(wtkAny), bindings, mutable)
  of vkNode:
    if pattern.head.isSym("...") and pattern.body.len == 1 and
        pattern.body[0].kind == vkSymbol:
      let itemType = if targetType != nil: targetType else: webType(wtkAny)
      bindPattern(analysis, pattern.body[0], webType(wtkList, itemType),
                  bindings, mutable)
      return
    if pattern.head.isSym("unquote"):
      return
    if pattern.head.isSym("|") or pattern.head.isSym("&"):
      if pattern.body.len > 0:
        bindPattern(analysis, pattern.body[0], targetType, bindings, mutable)
      return
    if pattern.head.isSym("not"):
      return
    var payloadTypes: seq[WebType]
    if pattern.head.kind == vkNode and pattern.head.head.isSym("path") and
        pattern.head.body.len == 2 and pattern.head.body[0].kind == vkSymbol and
        pattern.head.body[1].kind == vkSymbol and
        analysis.enumDecls.hasKey(pattern.head.body[0].symVal):
      payloadTypes = findVariant(analysis.enumDecls[pattern.head.body[0].symVal],
                                 pattern.head.body[1].symVal).payload
    for i, item in pattern.body:
      let itemType = if i < payloadTypes.len: payloadTypes[i]
                     else: webType(wtkAny)
      # A node's body uses the same rest binders as a list pattern.
      if pattern.head.kind == vkSymbol and item.kind == vkSymbol and item.symVal.endsWith("..."):
        bindPattern(analysis, newSym(item.symVal[0 .. ^4]), webType(wtkList, itemType),
                    bindings, mutable)
      else:
        bindPattern(analysis, item, itemType, bindings, mutable)
    for key, item in pattern.props:
      var fieldType = webType(wtkAny)
      # A symbolic head also matches raw Gene nodes. Only a validated nominal
      # receiver justifies using its schema for the extracted present value.
      if targetType != nil and targetType.kind == wtkNominal and
          pattern.head.kind == vkSymbol and
          analysis.typeDecls.hasKey(pattern.head.symVal):
        let resolved = analysis.findField(
          WebType(kind: wtkNominal, name: pattern.head.symVal), key, lookup = false)
        if resolved != nil: fieldType = resolved
      bindPattern(analysis, item, fieldType, bindings, mutable)
  else:
    discard

proc normalizeWebPattern(analysis: WebAnalysis, pattern: Value): Value =
  case pattern.kind
  of vkList:
    var items: seq[Value]
    for item in pattern.listItems: items.add analysis.normalizeWebPattern(item)
    newList(items, pattern.listImmutable)
  of vkMap:
    var entries = initPropTable()
    for key, item in pattern.mapEntries:
      entries[key] = analysis.normalizeWebPattern(item)
    newMap(entries, pattern.mapImmutable)
  of vkNode:
    if pattern.head.isSym("path") and pattern.body.len == 2 and
        pattern.body[0].kind == vkSymbol and pattern.body[1].kind == vkSymbol and
        analysis.enumDecls.hasKey(pattern.body[0].symVal):
      let declaration = analysis.enumDecls[pattern.body[0].symVal]
      if declaration.identityName != declaration.sourceName:
        return newNode(newSym("path"), body = @[
          newSym(declaration.identityName), pattern.body[1]])
    var head = analysis.normalizeWebPattern(pattern.head)
    if head.kind == vkNode and head.head.isSym("path") and
        head.body.len == 2 and head.body[0].kind == vkSymbol and
        analysis.enumDecls.hasKey(head.body[0].symVal):
      let declaration = analysis.enumDecls[head.body[0].symVal]
      if declaration.identityName != declaration.sourceName:
        head = newNode(newSym("path"), body = @[
          newSym(declaration.identityName), head.body[1]])
    var props = initPropTable()
    for key, item in pattern.props:
      props[key] = analysis.normalizeWebPattern(item)
    var body: seq[Value]
    for item in pattern.body: body.add analysis.normalizeWebPattern(item)
    newNode(head, props, body)
  else: pattern

type
  WebEnumMatchCoverage = object
    referenced: OrderedTable[string, WebEnumDecl]
    covered: Table[string, HashSet[string]]
    sawNil: bool
    hasNonEnumOther: bool

proc isIrrefutableWebPattern(pattern: Value): bool =
  case pattern.kind
  of vkSymbol:
    true
  of vkNode:
    if pattern.props.len != 0 or pattern.head.kind != vkSymbol:
      return false
    case pattern.head.symVal
    of "&":
      if pattern.body.len == 0: return false
      for sub in pattern.body:
        if not isIrrefutableWebPattern(sub): return false
      true
    of "|":
      for sub in pattern.body:
        if isIrrefutableWebPattern(sub): return true
      false
    else:
      false
  else:
    false

proc findWebEnumVariant(declaration: WebEnumDecl,
                        name: string): tuple[found: bool, arity: int] =
  for variant in declaration.variants:
    if variant.sourceName == name:
      return (true, variant.payload.len)

proc webPayloadCoversArity(items: seq[Value], arity: int): bool =
  if items.len != arity: return false
  for item in items:
    if item.kind == vkSymbol and item.symVal.endsWith("..."):
      return false
    if not isIrrefutableWebPattern(item):
      return false
  true

proc analyzeWebEnumMatchPattern(analysis: WebAnalysis, pattern: Value,
                                bindings: Table[string, WebBinding],
                                coverage: var WebEnumMatchCoverage) =
  case pattern.kind
  of vkNil:
    coverage.sawNil = true
  of vkNode:
    if pattern.head.isSym("path") and pattern.body.len == 2 and
        pattern.body[0].kind == vkSymbol and pattern.body[1].kind == vkSymbol:
      let enumName = pattern.body[0].symVal
      let variantName = pattern.body[1].symVal
      if not bindings.hasKey(enumName) and analysis.enumDecls.hasKey(enumName):
        let decl = analysis.enumDecls[enumName]
        let v = findWebEnumVariant(decl, variantName)
        if v.found:
          if not coverage.referenced.hasKey(decl.identityName):
            coverage.referenced[decl.identityName] = decl
          if v.arity == 0:
            coverage.covered.mgetOrPut(decl.identityName, initHashSet[string]()).incl variantName
          return
      coverage.hasNonEnumOther = true
      return
    if pattern.head.kind == vkSymbol and pattern.props.len == 0:
      case pattern.head.symVal
      of "|":
        if pattern.body.len == 0:
          coverage.hasNonEnumOther = true
          return
        for sub in pattern.body:
          analysis.analyzeWebEnumMatchPattern(sub, bindings, coverage)
        return
      of "&":
        var refutableSubs: seq[Value]
        for sub in pattern.body:
          if not isIrrefutableWebPattern(sub):
            refutableSubs.add sub
        if refutableSubs.len == 1:
          analysis.analyzeWebEnumMatchPattern(refutableSubs[0], bindings, coverage)
          return
        coverage.hasNonEnumOther = true
        return
      else:
        discard
    if pattern.head.kind == vkNode and pattern.head.head.isSym("path") and
        pattern.head.body.len == 2 and pattern.head.body[0].kind == vkSymbol and
        pattern.head.body[1].kind == vkSymbol and pattern.props.len == 0:
      let enumName = pattern.head.body[0].symVal
      let variantName = pattern.head.body[1].symVal
      if not bindings.hasKey(enumName) and analysis.enumDecls.hasKey(enumName):
        let decl = analysis.enumDecls[enumName]
        let v = findWebEnumVariant(decl, variantName)
        if v.found:
          if not coverage.referenced.hasKey(decl.identityName):
            coverage.referenced[decl.identityName] = decl
          if webPayloadCoversArity(pattern.body, v.arity):
            coverage.covered.mgetOrPut(decl.identityName, initHashSet[string]()).incl variantName
          return
    coverage.hasNonEnumOther = true
  else:
    coverage.hasNonEnumOther = true

proc webEnumExhaustiveness(analysis: WebAnalysis, matchedType: WebType,
                           coverage: WebEnumMatchCoverage):
    tuple[exhaustive: bool, missing: string] =
  let members =
    if matchedType != nil and matchedType.kind == wtkUnion: matchedType.members
    elif matchedType != nil: @[matchedType]
    else: @[]
  var closedEnumDomain = members.len > 0
  var expectedEnums: seq[WebEnumDecl]
  var expectNil = false
  var seenEnumIds = initHashSet[string]()
  for member in members:
    if member.kind == wtkNil:
      expectNil = true
    elif member.kind == wtkNominal and analysis.enumDecls.hasKey(member.name):
      let decl = analysis.enumDecls[member.name]
      if decl.identityName notin seenEnumIds:
        seenEnumIds.incl decl.identityName
        expectedEnums.add decl
    else:
      closedEnumDomain = false
      break
  if closedEnumDomain and expectedEnums.len > 0:
    var missing: seq[string]
    for decl in expectedEnums:
      let covered = coverage.covered.getOrDefault(decl.identityName)
      for v in decl.variants:
        if v.sourceName notin covered:
          missing.add decl.sourceName & "/" & v.sourceName
    if expectNil and not coverage.sawNil:
      missing.add "nil"
    if missing.len == 0:
      return (true, "")
    return (false, missing.join(", "))
  if matchedType != nil and matchedType.kind == wtkAny and
      coverage.referenced.len > 0 and not coverage.hasNonEnumOther:
    var missing: seq[string]
    for id, decl in coverage.referenced:
      let covered = coverage.covered.getOrDefault(id)
      for v in decl.variants:
        if v.sourceName notin covered:
          missing.add decl.sourceName & "/" & v.sourceName
    if missing.len == 0:
      return (true, "")
    return (false, missing.join(", "))
  (false, "")

proc analyzeDatum(analysis: WebAnalysis, value: Value,
                  loc: SourceLoc): WebExpr =
  case value.kind
  of vkNil: result = WebExpr(kind: wekNil, typ: webType(wtkNil), loc: loc)
  of vkBool: result = WebExpr(kind: wekBool, typ: webType(wtkBool), loc: loc,
                              boolValue: value.boolVal)
  of vkInt: result = WebExpr(kind: wekInt, typ: webType(wtkInt), loc: loc,
                             text: value.intToString)
  of vkFloat: result = WebExpr(kind: wekF64, typ: webType(wtkF64), loc: loc,
                               text: $value.floatVal)
  of vkString: result = WebExpr(kind: wekStr, typ: webType(wtkStr), loc: loc,
                                text: value.strVal)
  of vkSymbol: result = WebExpr(kind: wekSym, typ: webType(wtkSym), loc: loc,
                                text: value.symVal)
  of vkList:
    result = WebExpr(kind: wekList, loc: loc, immutable: value.listImmutable)
    var itemType: WebType
    for item in value.listItems:
      let child = analysis.analyzeDatum(item, loc)
      itemType = if itemType == nil: child.typ else: unionType(itemType, child.typ)
      result.children.add child
    if itemType == nil: itemType = webType(wtkAny)
    result.typ = webType(wtkList, itemType)
  of vkMap:
    result = WebExpr(kind: wekPropMap, typ: webType(wtkPropMap), loc: loc,
                     immutable: value.mapImmutable)
    for key, item in value.mapEntries:
      result.keys.add key
      result.children.add analysis.analyzeDatum(item, loc)
  of vkNode:
    result = WebExpr(kind: wekNode, typ: webType(wtkNode), loc: loc,
                     immutable: value.nodeImmutable)
    if value.head.kind == vkSymbol: result.text = value.head.symVal
    else: result.external = true
    for key, item in value.props:
      result.keys.add key
      result.children.add analysis.analyzeDatum(item, loc)
      inc result.propCount
    for item in value.body:
      result.children.add analysis.analyzeDatum(item, loc)
    if result.external:
      result.children.add analysis.analyzeDatum(value.head, loc)
  else:
    raise webError(loc, "quoted " & $value.kind & " is outside the web profile")

proc analyzeTemplate(analysis: WebAnalysis, value: Value,
                     bindings: var Table[string, WebBinding],
                     loc: SourceLoc): WebExpr =
  if value.kind == vkNode and value.head.isSym("unquote") and
      value.body.len == 1:
    return analysis.analyzeExpr(value.body[0], bindings)
  case value.kind
  of vkNode:
    result = WebExpr(kind: wekNode, typ: webType(wtkNode), loc: loc,
                     immutable: true)
    if value.head.kind == vkSymbol: result.text = value.head.symVal
    else: result.text = value.head.print()
    for key, item in value.props:
      result.keys.add key
      result.children.add analysis.analyzeTemplate(item, bindings, loc)
      inc result.propCount
    for item in value.body:
      result.children.add analysis.analyzeTemplate(item, bindings, loc)
  of vkList:
    result = WebExpr(kind: wekList, typ: webType(wtkList, webType(wtkAny)),
                     loc: loc, immutable: true)
    for item in value.listItems:
      result.children.add analysis.analyzeTemplate(item, bindings, loc)
  of vkMap:
    result = WebExpr(kind: wekPropMap, typ: webType(wtkPropMap), loc: loc,
                     immutable: true)
    for key, item in value.mapEntries:
      result.keys.add key
      result.children.add analysis.analyzeTemplate(item, bindings, loc)
  else:
    result = analysis.analyzeDatum(value, loc)

proc isLiteralConstant(expr: WebExpr): bool =
  ## A value the emitter can write as a JS literal with no evaluation order:
  ## a scalar, or an immutable aggregate whose elements are themselves
  ## literals. Anything that can call, read a binding, or observe state is
  ## excluded — that is exactly what makes a module-level `const` safe here.
  if expr == nil: return false
  case expr.kind
  of wekNil, wekBool, wekStr, wekSym, wekInt, wekF64:
    true
  of wekList, wekPropMap, wekMap:
    # Mutability of the literal form does not matter here: a module constant
    # is emitted frozen, so `["a" "b"]` and `#["a" "b"]` are equally safe as
    # a `const`. What matters is that every element is itself a literal.
    for child in expr.children:
      if not isLiteralConstant(child): return false
    true
  else:
    false

proc isStatementType(typ: WebType): bool {.inline.} =
  ## `Nil` is a statement signature: the body's trailing value is
  ## discarded and the function yields the declared unit. Mirrors the VM's
  ## `isStatementReturnType`, and the two must stay in step or the same source
  ## means different things on the two backends.
  typ != nil and (typ.kind == wtkNil or typ.kind == wtkNil)

proc explicitlyAdmitsNil(typ: WebType): bool =
  if typ.kind == wtkNil: return true
  if typ.kind == wtkUnion:
    for member in typ.members:
      if explicitlyAdmitsNil(member): return true

proc admitsNilOrAny(typ: WebType): bool =
  typ != nil and (typ.kind == wtkAny or explicitlyAdmitsNil(typ))

proc comparisonNeedsHelper(op: string, left, right: WebType): bool =
  ## `==`/`!=` go through `$gene_equal` whenever the left operand can hold a
  ## structured value, and `same?` goes through `$gene_same` whenever both
  ## operands can be nil: a host `undefined` is nil on the web, so `===` alone
  ## would tell two nils apart. Plain `===` stays for everything else.
  case op
  of "==", "!=":
    left.kind in {wtkList, wtkPropMap, wtkMap, wtkNode, wtkAny, wtkPresent,
                  wtkNominal, wtkRange, wtkUnion} or
      right.kind == wtkPresent or
      (admitsNilOrAny(left) and admitsNilOrAny(right))
  of "same?":
    (admitsNilOrAny(left) and admitsNilOrAny(right)) or
      left.kind == wtkRange or right.kind == wtkRange or
      left.kind == wtkPresent or right.kind == wtkPresent
  else:
    false

proc statementUnit(typ: WebType): string {.inline.} =
  "null"

proc requireType(analysis: WebAnalysis, loc: SourceLoc, actual,
                 expected: WebType, label: string) =
  if not accepts(analysis, expected, actual):
    var message = label & " expected " & typeName(expected) &
      ", got " & typeName(actual)
    if actual.kind == wtkStream and expected.kind == wtkList:
      message.add "; collect the Stream with '$into []' (or '-> $into []' " &
        "in a pipeline) before this boundary"
    elif actual.kind == wtkStream and expected.kind != wtkStream:
      message.add "; if this function should receive individual items, " &
        "use '=>' in the pipeline"
    raise webError(loc, message)

proc analyzeCallableInvocation(analysis: WebAnalysis, value: Value,
    callee: WebExpr, bindings: var Table[string, WebBinding], loc: SourceLoc): WebExpr

proc callHasSpread(value: Value): bool =
  var i = 0
  while i < value.body.len:
    let item = value.body[i]
    if item.isSym("..."):
      return true
    if i + 1 < value.body.len and value.body[i + 1].isSym("..."):
      return true
    if item.kind == vkNode and item.head.isSym("...") and item.body.len == 1:
      return true
    if item.kind == vkSymbol and item.symVal.len > 3 and
        item.symVal.endsWith("..."):
      return true
    inc i

proc analyzeKnownCall(analysis: WebAnalysis, value: Value,
                      bindings: var Table[string, WebBinding],
                      expected: WebType, sourceName: string,
                      signature: WebFunctionSig,
                      loc: SourceLoc): WebExpr =
  if signature.namedRest.namedRest or callHasSpread(value):
    let callee = WebExpr(kind: wekBinding, typ: webType(wtkAny), loc: loc,
                         text: signature.valueName)
    result = analysis.analyzeCallableInvocation(value, callee, bindings, loc)
    result.typ = signature.returnType
    if not signature.external and analysis.signatures.hasKey(sourceName):
      analysis.callSites.add WebCallSite(expr: result, callee: sourceName,
                                         caller: analysis.currentFunction)
    return
  let positionalCount =
    if signature.namedParams.len == 0: signature.params.len
    else:
      var n = 0
      for param in signature.namedParams:
        if not param.named: inc n
      n
  var required = positionalCount
  if signature.namedParams.len > 0:
    required = 0
    for param in signature.namedParams:
      if not param.named and not param.optional: inc required
  if value.body.len < required or value.body.len > positionalCount:
    raise webError(loc, "web call '" & sourceName & "' expects " &
      $required & ".." & $positionalCount & " positional argument(s)")
  # **Props on a call used to be dropped silently.** `(add 1.0 2.0 ^oops 9.0)`
  # compiled and threw `^oops` away, while the same source on the VM raised
  # "got unexpected named argument" — a divergence of exactly the class §D3.1
  # exists to prevent, and one that no fixture could see because the profile
  # produced working code. Every call now accounts for every prop.
  if signature.namedParams.len == 0:
    for key, _ in value.props:
      raise webError(loc, "web call '" & sourceName &
        "' got unexpected named argument: " & key)
  result = WebExpr(kind: wekCall, typ: signature.returnType, loc: loc,
    text: signature.callName, external: signature.external,
    paramTypes: signature.params, immutable: signature.generator,
    boolValue: signature.async)
  # An extern can never become async; a call through a callback binding names no
  # entry in `signatures`. Everything else is a call-graph edge, and its
  # `boolValue` is rewritten once propagation settles.
  if not signature.external and analysis.signatures.hasKey(sourceName):
    analysis.callSites.add WebCallSite(expr: result, callee: sourceName,
                                       caller: analysis.currentFunction)
  if signature.namedParams.len == 0:
    for i, argument in value.body:
      let analyzed = analysis.analyzeExpr(argument, bindings,
                                           signature.params[i])
      requireType(analysis, loc, analyzed.typ, signature.params[i],
                  "argument " & $(i + 1) & " of " & sourceName)
      result.children.add analyzed
    return
  # Named parameters occupy positional JavaScript slots in declaration order.
  # Missing slots carry an omission marker; the checked callee evaluates defaults or
  # binds nil for optional parameters. argumentOrder preserves the VM's supplied
  # argument evaluation order independently of those slots.
  var supplied = initHashSet[string]()
  var namedSlots = initTable[string, int]()
  var positionalSlots: seq[int]
  for key, _ in value.props:
    supplied.incl key
  var positional = 0
  for index, param in signature.namedParams:
    if not param.named:
      if positional >= value.body.len:
        result.children.add WebExpr(kind: wekMissing, typ: webType(wtkNil), loc: loc)
        continue
      let analyzed = analysis.analyzeExpr(value.body[positional], bindings,
                                          param.typ)
      requireType(analysis, loc, analyzed.typ, param.typ,
                  "argument " & $(positional + 1) & " of " & sourceName)
      result.children.add analyzed
      positionalSlots.add index
      inc positional
      continue
    if value.props.hasKey(param.argName):
      supplied.excl param.argName
      let accepted = param.typ
      let analyzed = analysis.analyzeExpr(value.props[param.argName], bindings,
                                          accepted)
      requireType(analysis, loc, analyzed.typ, accepted,
                  "named argument ^" & param.argName & " of " & sourceName)
      result.children.add analyzed
      namedSlots[param.argName] = index
    elif param.optional:
      result.children.add WebExpr(kind: wekMissing, typ: webType(wtkNil), loc: loc)
    else:
      # Phrased to share a substring with the VM's "function 'f' missing named
      # argument: b", so one fixture can assert both backends refuse the same
      # source for the same stated reason.
      raise webError(loc, "web call '" & sourceName &
        "' missing named argument: " & param.argName &
        " (declare a default with `= value` to make it optional)")
  for key in supplied:
    raise webError(loc, "web call '" & sourceName &
      "' got unexpected named argument: " & key)
  for key, _ in value.props:
    result.argumentOrder.add namedSlots[key]
  result.argumentOrder.add positionalSlots

const
  webBitFolded = ["bit/and", "bit/or", "bit/xor"]
  webBitUnary = ["bit/not", "bit/popcount", "bit/leading_zeros",
                 "bit/trailing_zeros"]
  webBitIndexed = ["bit/shl", "bit/shr", "bit/sar", "bit/rotl", "bit/rotr",
                   "bit/test?", "bit/set", "bit/clear"]
  webBitBuiltins = @webBitFolded & @webBitUnary & @webBitIndexed

proc callArguments(value: Value,
                   loc: SourceLoc): seq[(Value, bool)] =
  ## A call's positional arguments, each with whether it is spread. The marker
  ## is a suffix (`xs...`), a separate symbol, or a `(... x)` node.
  var i = 0
  while i < value.body.len:
    var argument = value.body[i]
    var spread = false
    if argument.isSym("..."):
      raise webError(loc, "spread marker requires a preceding value")
    if i + 1 < value.body.len and value.body[i + 1].isSym("..."):
      spread = true
      inc i
    elif argument.kind == vkNode and argument.head.isSym("...") and
        argument.body.len == 1:
      spread = true
      argument = argument.body[0]
    elif argument.kind == vkSymbol and argument.symVal.len > 3 and
        argument.symVal.endsWith("..."):
      spread = true
      argument = argument.spreadSymbolOperand
    result.add (argument, spread)
    inc i

proc analyzeCallableInvocation(analysis: WebAnalysis, value: Value,
    callee: WebExpr, bindings: var Table[string, WebBinding], loc: SourceLoc): WebExpr =
  result = WebExpr(kind: wekCallableCall, typ: callee.typ.returnType, loc: loc,
    children: @[callee])
  for key, argument in value.props:
    result.keys.add key
    result.children.add analysis.analyzeExpr(argument, bindings)
  result.propCount = result.keys.len
  for (argument, spread) in callArguments(value, loc):
    result.patterns.add newBool(spread)
    result.children.add analysis.analyzeExpr(argument, bindings)
  result.children.add analysis.analyzeDatum(value, loc)
  return

include ./web_paths

proc analyzeCall(analysis: WebAnalysis, value: Value,
                 bindings: var Table[string, WebBinding], expected: WebType): WebExpr =
  let loc = analysis.locFor(value)
  if value.head.kind == vkSymbol and value.head.symVal == "StrBuilder":
    raise webError(loc, "StrBuilder is not provided by the web profile")
  # `a/b` desugars to a `(path a b)` node. That structural head wins over a
  # binding named `path`, exactly as on the VM, so a local named `path` cannot
  # silently turn a field access into a call.
  let structuralPath = value.head.kind == vkSymbol and
    value.head.symVal == "path"
  if not structuralPath and value.head.kind == vkSymbol and
      bindings.hasKey(value.head.symVal):
    requireWebBinding(value.head.symVal, bindings[value.head.symVal], loc)
  if value.head.kind == vkNode and value.head.head.isSym("msg"):
    let message = value.head
    if message.body.len != 2 or message.body[1].kind != vkSymbol:
      raise webError(loc, "web message call requires a named message")
    if value.body.len == 0:
      raise webError(loc, "web message call requires a receiver")
    if value.body[0].isSym("super"):
      raise webError(loc, "super requires an explicit dot send")
    # Reuse the static message analysis. Protocol identities are fixed in
    # this profile, so only the receiver and arguments need evaluation.
    let send = newNode(value.body[0], props = value.props,
      body = @[newSym("~"), message] & value.body[1 .. ^1],
      meta = value.meta, immutable = value.nodeImmutable)
    result = analysis.analyzeCall(send, bindings, expected)
    result.loc = loc
    if result.kind == wekSend:
      result.eagerArguments = true
    return
  let tool = analysis.pathToolName(value.head)
  if tool.len > 0 and not (value.head.kind == vkSymbol and bindings.hasKey(value.head.symVal)):
    return analysis.analyzePathTool(tool, value, bindings, loc)
  if value.head.kind == vkNode and value.head.head.isSym("path") and
      value.head.body.len == 2 and value.head.body[0].isSym("gene") and
      value.head.body[1].isSym("range"):
    return analysis.analyzePathRange(value, bindings, loc)
  if value.head.kind == vkNode and value.head.head.isSym("path") and
      value.head.body.len == 2 and value.head.body[0].isSym("gene") and
      value.head.body[1].isSym("jit"):
    # Only a hint; JavaScript engines compile everything themselves.
    if value.props.len != 0 or value.body.len != 1:
      raise webError(loc, "$jit takes one expression; use (do ...) for several")
    return analysis.analyzeExpr(value.body[0], bindings, expected)
  let dotSend = value.body.len >= 2 and (value.body[0].isSym("~") or value.body[0].isSym("?~"))
  if not dotSend and ((value.head.kind == vkNode and value.head.head.isSym("Path")) or
      (value.head.kind == vkSymbol and bindings.hasKey(value.head.symVal) and
       bindings[value.head.symVal].typ.isWebPath)):
    if value.props.len != 0 or value.body.len != 1:
      raise webError(loc, "web Path call expects one receiver and no named arguments")
    return pathOp("method:first", loc, expected, @[analysis.analyzeExpr(value.head, bindings),
      analysis.analyzeExpr(value.body[0], bindings)])
  if not structuralPath and value.head.kind == vkSymbol and
      bindings.hasKey(value.head.symVal) and
      bindings[value.head.symVal].typ.kind == wtkCallable:
    return analysis.analyzeCallableInvocation(value,
      analysis.analyzeExpr(value.head, bindings), bindings, loc)
  if value.head.kind == vkNode and value.head.head.isSym("path") and
      value.head.body.len > 0 and value.head.body[0].kind == vkSymbol and
      bindings.hasKey(value.head.body[0].symVal):
    let callee = analysis.analyzeExpr(value.head, bindings)
    if callee.typ.kind == wtkCallable:
      return analysis.analyzeCallableInvocation(value, callee, bindings, loc)
    if callee.typ.kind == wtkCallback:
      # A statically typed Fn field is an ordinary callee, not a stdlib path.
      # Capture it before evaluating arguments, as the native VM does.
      inc analysis.nextPipelineTemp
      let captured = mangleWebName("$path_call_" & $analysis.nextPipelineTemp)
      var signature = WebFunctionSig(params: callee.typ.params,
        returnType: callee.typ.returnType, callName: captured, valueName: captured)
      if callee.typ.optionalParams.anyIt(it):
        for i, typ in callee.typ.params:
          signature.namedParams.add WebParam(typ: typ,
            optional: callee.typ.optionalParams[i])
      let invocation = analysis.analyzeKnownCall(value, bindings, expected,
        captured, signature, loc)
      return WebExpr(kind: wekDo, typ: invocation.typ, loc: loc,
        children: @[WebExpr(kind: wekBind, typ: callee.typ, loc: loc,
          text: captured, children: @[callee]), invocation])
  if value.body.len >= 2 and (value.body[0].isSym("~") or
      value.body[0].isSym("?~")):
    if value.props.len > 0:
      raise webError(loc, "named message arguments are outside the web profile")
    let isSuper = value.head.isSym("super")
    var receiver: WebExpr
    if isSuper:
      if analysis.currentTypeName.len == 0 or
          not analysis.typeDecls.hasKey(analysis.currentTypeName):
        raise webError(loc, "super send is only valid in a web type message")
      let current = analysis.typeDecls[analysis.currentTypeName]
      if current.parentName.len == 0 or
          not analysis.typeDecls.hasKey(current.parentName):
        raise webError(loc, "web super send requires a declared parent type")
      receiver = WebExpr(kind: wekBinding,
        typ: WebType(kind: wtkNominal, name: current.parentName),
        loc: loc, text: "super")
    else:
      receiver = analysis.analyzeExpr(value.head, bindings)
    var messageName = ""
    var protocolMessage: WebProtocolMessage
    if value.body[1].kind == vkSymbol:
      messageName = value.body[1].symVal
    elif value.body[1].kind == vkNode and value.body[1].head.isSym("msg") and
        value.body[1].body.len == 2 and value.body[1].body[1].kind == vkSymbol:
      var protocolName = ""
      let qualifier = value.body[1].body[0]
      if qualifier.kind == vkSymbol: protocolName = qualifier.symVal
      elif qualifier.kind == vkNode and qualifier.head.isSym("path") and
          qualifier.body.len == 1 and qualifier.body[0].kind == vkSymbol:
        protocolName = qualifier.body[0].symVal
      messageName = value.body[1].body[1].symVal
      if protocolName != "Self":
        if not analysis.protocolDecls.hasKey(protocolName):
          raise webError(loc, "unknown web protocol in qualified send")
        protocolMessage = findProtocolMessage(
          analysis.protocolDecls[protocolName], messageName)
        if protocolName == "Error":
          raise webError(loc,
            "Error is a type, not a protocol; send the message bare: (receiver .message)")
    else:
      raise webError(loc, "web send requires a statically known message")
    if receiver.typ.isWebPath and protocolMessage == nil:
      return analysis.analyzePathMethod(receiver, messageName, value.body[2 .. ^1],
                                        bindings, expected, loc)
    validateWebMessageName(messageName, loc)
    let optionalSend = value.body[0].isSym("?~")
    var presentType = receiver.typ
    if optionalSend and presentType.kind == wtkUnion:
      var members: seq[WebType]
      for member in presentType.members:
        if member.kind != wtkNil: members.add member
      presentType = unionType(members)
    let throwableReceiver = analysis.isWebErrorType(presentType) or
      isCatchErrorForm(value.head)
    if protocolMessage == nil and messageName == "message" and not isSuper and
        (receiver.typ.kind == wtkAny or throwableReceiver):
      # Every Throwable answers `message` with a Str. The receiver may be a Gene
      # error, a RuntimeFault node or a host exception, so the send goes through
      # the runtime rather than a static method. Any other receiver typed Any
      # is dispatched at run time to its own `message`, whose result is its own.
      if value.body.len != 2:
        raise webError(loc, "message expects no arguments")
      # `?.` adds nil only when the receiver itself may be nil.
      if throwableReceiver and not (optionalSend and typeAllowsNil(receiver.typ)):
        return WebExpr(kind: wekBuiltin, text: "error_message", typ: webType(wtkStr),
                        loc: loc, children: @[receiver])
      return WebExpr(kind: wekBuiltin, text: "any_message", boolValue: optionalSend,
                      typ: if throwableReceiver: unionType(webType(wtkStr), webType(wtkNil))
                           else: webType(wtkAny),
                      loc: loc, children: @[receiver])
    if protocolMessage == nil and presentType.kind in {wtkList, wtkPropMap, wtkMap} and
        messageName in ["size", "empty?"]:
      if value.body.len != 2 or value.props.len != 0:
        raise webError(loc, "web " & messageName & " expects no message arguments")
      let resultType = webType(if messageName == "size": wtkInt else: wtkBool)
      let optional = optionalSend and typeAllowsNil(receiver.typ)
      let family = if presentType.kind == wtkList: "list_" else: "map_"
      return WebExpr(kind: wekBuiltin, loc: loc, text: family & messageName,
        typ: if optional: unionType(resultType, webType(wtkNil)) else: resultType,
        boolValue: optional, children: @[receiver])
    if protocolMessage == nil and receiver.typ.kind in {wtkPropMap, wtkMap} and
        messageName in ["map", "filter_map", "filter", "each"]:
      let replacement = case messageName
        of "map": "map_map"
        of "filter": "map_filter"
        of "filter_map": "map_filter_map"
        of "each": "map_each"
        else: messageName
      raise webError(loc, "web no message '" & messageName &
        "' on Map; use $" & replacement)
    if protocolMessage == nil and messageName in
        ["map_size", "map_empty?", "map_map", "map_filter", "map_filter_map", "map_each"]:
      return analysis.analyzeCall(newNode(newNode(newSym("path"),
        body = @[newSym("gene"), newSym(messageName)]),
        body = @[value.head] & value.body[2 .. ^1]), bindings, expected)
    if protocolMessage == nil and messageName in ["map", "filter_map", "filter"] and
        receiver.typ.kind in {wtkList, wtkStream}:
      return analysis.analyzeCall(newNode(newNode(newSym("path"),
        body = @[newSym("gene"), newSym(messageName)]),
        body = @[value.head] & value.body[2 .. ^1]), bindings, expected)
    if protocolMessage == nil and messageName == "delete" and
        value.body.len == 3 and value.props.len == 0 and
        receiver.typ.kind in {wtkAny, wtkPropMap, wtkMap}:
      # `(m .delete key)`: remove the entry; the result is the removed value, or
      # nil when the key was absent.
      return WebExpr(kind: wekBuiltin, typ: webType(wtkAny), loc: loc,
        text: "delete", children: @[receiver,
          analysis.analyzeExpr(value.body[2], bindings)])
    if protocolMessage == nil and messageName == "to_stream" and
        receiver.typ.kind in {wtkList, wtkStream}:
      if value.body.len != 2 or value.props.len != 0:
        raise webError(loc, "web to_stream expects no message arguments")
      if receiver.typ.kind == wtkStream: return receiver
      return WebExpr(kind: wekBuiltin, typ: webType(wtkStream, receiver.typ.item),
        loc: loc, text: "to_stream", children: @[receiver])
    if protocolMessage == nil and messageName == "lookup" and
        receiver.typ.kind == wtkNamespace:
      if value.body.len != 3 or value.props.len != 0:
        raise webError(loc, "web Namespace/lookup expects one key")
      return WebExpr(kind: wekBuiltin, typ: webType(wtkAny), loc: loc,
        text: "namespace_lookup",
        children: @[receiver, analysis.analyzeExpr(value.body[2], bindings,
                                                     webType(wtkStr))])
    var methodDecl = if protocolMessage == nil:
                       analysis.findMethod(receiver.typ, messageName)
                     else: nil
    if protocolMessage != nil:
      protocolMessage = analysis.concreteWebMessage(receiver.typ, protocolMessage)
      if isSuper:
        if not acceptsWebArity(protocolMessage.params, value.body.len - 2):
          raise webError(loc, "web protocol message " & messageName &
            " expects " & $protocolMessage.params.len & " argument(s)")
        let qualifier = value.body[1].body[0]
        if qualifier.kind != vkSymbol:
          raise webError(loc, "web protocol super qualifier must be static")
        let protocolName = qualifier.symVal
        var provider = analysis.typeDecls[analysis.currentTypeName].parentName
        while provider.len > 0 and
            protocolName & "\x1f" & provider notin analysis.protocolImplTargets:
          if not analysis.typeDecls.hasKey(provider): provider = ""
          else: provider = analysis.typeDecls[provider].parentName
        if provider.len == 0:
          raise webError(loc, "web protocol super has no implementation above " &
            analysis.currentTypeName)
        result = WebExpr(kind: wekSend, typ: protocolMessage.returnType,
          loc: loc, text: messageName,
          keys: @[protocolMessage.symbolName, mangleWebName(provider)],
          external: true,
          children: @[WebExpr(kind: wekBinding,
            typ: WebType(kind: wtkNominal, name: analysis.currentTypeName),
            loc: loc, text: "self")])
        for i in 2 ..< value.body.len:
          result.children.add analysis.analyzeExpr(value.body[i], bindings,
            protocolMessage.params[i - 2].typ)
        return
      if not acceptsWebArity(protocolMessage.params, value.body.len - 2):
        raise webError(loc, "web protocol message " & messageName &
          " expects " & $protocolMessage.params.len & " argument(s)")
      result = WebExpr(kind: wekSend, typ: protocolMessage.returnType, loc: loc,
        text: messageName, keys: @[protocolMessage.symbolName],
        defaultFactory: (if protocolMessage.universalDefault: protocolMessage.defaultFactory else: ""),
        boolValue: value.body[0].isSym("?~"), children: @[receiver])
      let builtinTarget = builtinImplTarget(receiver.typ)
      if builtinTarget.len > 0:
        let qualifier = value.body[1].body[0]
        let protocolName = if qualifier.kind == vkSymbol: qualifier.symVal else: ""
        if protocolName & "\x1f" & builtinTarget in analysis.protocolImplTargets:
          result.keys = @[
            implFunctionName(protocolName, builtinTarget, messageName), "$builtin"]
          result.external = true
        elif not protocolMessage.universalDefault:
          raise webError(loc, "web builtin " & builtinTarget &
            " has no visible impl for protocol " & protocolName)
      for i in 2 ..< value.body.len:
        result.children.add analysis.analyzeExpr(value.body[i], bindings,
                                                  protocolMessage.params[i - 2].typ)
      return
    if methodDecl == nil and receiver.typ.kind == wtkStream and
        messageName in ["has_next", "peek", "next", "close"]:
      let returnType = case messageName
        of "has_next": webType(wtkBool)
        of "peek", "next": receiver.typ.item
        else: webType(wtkNil)
      methodDecl = WebMethod(sourceName: messageName,
        emittedName: messageName, returnType: returnType, loc: loc)
    if methodDecl == nil and receiver.typ.kind == wtkTask and
        messageName == "cancel":
      methodDecl = WebMethod(sourceName: messageName,
        emittedName: messageName, returnType: webType(wtkNil), loc: loc)
    if methodDecl == nil and receiver.typ.kind == wtkStr and messageName in
        ["split", "trim", "lower", "upper", "empty?", "byte_size", "slice_bytes",
         "to_utf8", "starts_with?", "ends_with?", "contains?"]:
      let params = case messageName
        of "split", "starts_with?", "ends_with?", "contains?":
          @[WebParam(sourceName: "text", emittedName: "text", typ: webType(wtkStr), loc: loc)]
        of "slice_bytes":
          @[WebParam(sourceName: "start", emittedName: "start", typ: webType(wtkInt), loc: loc),
            WebParam(sourceName: "max_bytes", emittedName: "max_bytes", typ: webType(wtkInt), loc: loc)]
        else: newSeq[WebParam]()
      let returnType = case messageName
        of "split": webType(wtkList, webType(wtkStr))
        of "empty?", "starts_with?", "ends_with?", "contains?": webType(wtkBool)
        of "byte_size": webType(wtkInt)
        of "to_utf8": WebType(kind: wtkBuffer, name: "U8")
        else: webType(wtkStr)
      methodDecl = WebMethod(sourceName: messageName, emittedName: messageName,
        params: params, returnType: returnType, loc: loc)
    if methodDecl == nil and receiver.typ.kind == wtkMap and messageName == "get":
      methodDecl = WebMethod(sourceName: messageName,
        emittedName: messageName, params: @[WebParam(sourceName: "key",
          emittedName: "key", typ: receiver.typ.params[0], loc: loc)],
        returnType: receiver.typ.params[1], loc: loc)
    if methodDecl == nil and receiver.typ.kind == wtkList and
        messageName in ["push", "pop", "clear", "get", "join"]:
      # The minimum a List needs to be built and measured. Without `push` a
      # program cannot construct a collection at all, which is why every
      # accumulator in this profile had to be pre-sized by its caller.
      let params = case messageName
        of "get": @[WebParam(sourceName: "index", emittedName: "index", typ: webType(wtkInt), loc: loc)]
        of "join": @[WebParam(sourceName: "separator", emittedName: "separator", typ: webType(wtkStr), optional: true, loc: loc)]
        of "push": @[WebParam(sourceName: "item", emittedName: "item",
                               typ: receiver.typ.item, loc: loc)]
        else: newSeq[WebParam]()
      let returnType = case messageName
        of "get": unionType(receiver.typ.item, webType(wtkNil))
        of "join": webType(wtkStr)
        of "pop", "push": receiver.typ.item
        else: webType(wtkNil)
      if messageName == "join":
        analysis.requireType(loc, receiver.typ, webType(wtkList, webType(wtkStr)), "List/join receiver")
      methodDecl = WebMethod(sourceName: messageName,
        emittedName: messageName, params: params, returnType: returnType, loc: loc)
    if methodDecl == nil and receiver.typ.kind == wtkBuffer and
        messageName in ["get", "set", "len", "fill", "copy_from"]:
      # Length is Int, as on the VM. Indices accept Int or integral F64 so a
      # numerical kernel can keep an F64 cursor without converting each access.
      #
      # Elements are F64 for the float buffers and Int for the integer ones,
      # because that is what the element *is*: a `(Buffer U16)` holds whole
      # numbers, and handing them back as F64 would quietly permit a fractional
      # write that the typed array then truncates.
      let element =
        if bufferElementIsFloat(receiver.typ.name): webType(wtkF64)
        else: webType(wtkInt)
      # `fill` and `copy_from` are the two arity-varying messages here: the
      # bare form addresses the whole buffer and the long form takes a
      # half-open range. Rather than declare two methods, the parameter list is
      # built from the arity actually written, and the arity check below then
      # rejects anything that is neither.
      let argc = value.body.len - 2
      template bound(n: string): WebParam =
        WebParam(sourceName: n, emittedName: n,
          typ: WebType(kind: wtkUnion,
            members: @[webType(wtkInt), webType(wtkF64)]), loc: loc)
      let params = case messageName
        of "get": @[bound("index")]
        of "set": @[bound("index"),
                     WebParam(sourceName: "item", emittedName: "item",
                              typ: element, loc: loc)]
        of "fill":
          let item = WebParam(sourceName: "item", emittedName: "item",
                              typ: element, loc: loc)
          if argc == 3: @[item, bound("start"), bound("end")]
          else: @[item]
        of "copy_from":
          let src = WebParam(sourceName: "source", emittedName: "source",
                             typ: receiver.typ, loc: loc)
          if argc == 4:
            @[src, bound("source_start"), bound("source_end"),
              bound("dest_start")]
          else: @[src]
        else: newSeq[WebParam]()
      let returnType = case messageName
        of "get", "set": element
        of "len": webType(wtkInt)
        else: webType(wtkNil)
      methodDecl = WebMethod(sourceName: messageName,
        emittedName: messageName, params: params, returnType: returnType,
        loc: loc)
    if methodDecl == nil and analysis.inProtocolDefault and receiver.typ.kind == wtkAny:
      result = WebExpr(kind: wekSend, typ: webType(wtkAny), loc: loc,
        text: messageName, keys: @[jsString(mangleWebName(messageName))],
        boolValue: value.body[0].isSym("?~"), children: @[receiver])
      for i in 2 ..< value.body.len:
        result.children.add analysis.analyzeExpr(value.body[i], bindings)
      return
    if methodDecl == nil:
      raise webError(loc, "web type " & typeName(receiver.typ) &
        " has no message " & messageName)
    if not acceptsWebArity(methodDecl.params, value.body.len - 2):
      raise webError(loc, "web message " & messageName & " expects " &
        $methodDecl.params.len & " argument(s)")
    result = WebExpr(kind: wekSend, typ: methodDecl.returnType, loc: loc,
      text: methodDecl.emittedName, boolValue: value.body[0].isSym("?~"),
      external: isSuper,
      children: @[receiver])
    for i in 2 ..< value.body.len:
      result.children.add analysis.analyzeExpr(value.body[i], bindings,
                                                methodDecl.params[i - 2].typ)
    return
  if value.head.kind != vkSymbol:
    if (value.head.isPath(["gene", "dom", "render"]) or
        value.head.isPath(["dom", "render"])):
      if value.body.len != 1:
        raise webError(loc, "dom/render expects one node value")
      return WebExpr(kind: wekDomRender, typ: webType(wtkAny), loc: loc,
        children: @[analysis.analyzeExpr(value.body[0], bindings,
                                         webType(wtkNode))])
    for listenerOp in ["add_event_listener", "remove_event_listener"]:
      if not (value.head.isPath(["gene", "dom", listenerOp]) or
              value.head.isPath(["dom", listenerOp])):
        continue
      # The one browser capability progressive enhancement actually needs. It
      # is a compiler-owned typed intrinsic, not a member on `Any`: the target
      # is checked, the event type is a `Str`, and the handler is a checked
      # `Callback` so a wrong arity or return fails here rather than at the
      # first click.
      if value.body.len != 3:
        raise webError(loc, "dom/" & listenerOp &
          " expects a target, an event type, and a handler")
      for key, _ in value.props:
        if key != "capture":
          raise webError(loc, "dom/" & listenerOp & " accepts only ^capture")
      let handlerType = webType(wtkCallback)
      handlerType.params = @[webType(wtkAny)]
      handlerType.returnType = webType(wtkNil)
      return WebExpr(kind: wekDomListener, typ: webType(wtkNil), loc: loc,
        text: listenerOp,
        children: @[
          analysis.analyzeExpr(value.body[0], bindings, webType(wtkDomTarget)),
          analysis.analyzeExpr(value.body[1], bindings, webType(wtkStr)),
          analysis.analyzeExpr(value.body[2], bindings, handlerType),
          analysis.analyzeExpr(value.props.getOrDefault("capture", FALSE),
                               bindings, webType(wtkBool))])
    if value.head.kind == vkNode and value.head.head.isSym("path") and
        value.head.body.len >= 3 and value.head.body[0].isSym("gene") and
        value.head.body[1].isSym("ns"):
      var callee = analysis.analyzeExpr(value.head, bindings)
      callee.typ = WebType(kind: wtkCallable, name: "bare",
                           returnType: webType(wtkAny))
      return analysis.analyzeCallableInvocation(value, callee, bindings, loc)
    if value.head.kind == vkNode and value.head.head.isSym("path") and not
        (value.head.body.len == 2 and value.head.body[0].kind == vkSymbol and
         analysis.enumDecls.hasKey(value.head.body[0].symVal)):
      var segments: seq[string]
      for segment in value.head.body:
        if segment.kind != vkSymbol:
          raise webError(loc, "web stdlib path must resolve statically")
        segments.add segment.symVal
      if segments.len > 0 and segments[0] == "gene": segments.delete(0)
      let builtin = segments.join("/")
      if analysis.signatures.hasKey(builtin):
        return analysis.analyzeKnownCall(value, bindings, expected, builtin,
          analysis.signatures[builtin], loc)
      if segments.len > 0 and segments[0] == "actor":
        raise webError(loc,
          "actors are outside the web profile: actors require the VM scheduler")
      if segments.len > 0 and segments[0] in ["channel", "supervisor"]:
        raise webError(loc,
          "actors and channels are outside the web profile: they require the VM scheduler")
      if segments.len > 0 and segments[0] in
          ["ffi", "c", "C", "dl", "native"]:
        raise webError(loc,
          "FFI is outside the web profile: browsers cannot load native libraries")
      if segments.len > 0 and segments[0] in
          ["fs", "net", "process", "env"]:
        raise webError(loc,
          "host I/O is outside the web profile: browser authority must cross an explicit JS boundary")
      if builtin in ["freeze", "thaw"]:
        raise webError(loc,
          "deep freeze/thaw is outside the web profile: it requires persistent structural sharing")
      var paramTypes: seq[WebType]
      var returnType: WebType
      case builtin
      of "to_str":
        const displayable = {wtkStr, wtkInt, wtkF64, wtkBool, wtkNil,
                             wtkSym}
        result = WebExpr(kind: wekBuiltin, typ: webType(wtkStr), loc: loc,
                         text: builtin)
        for item in value.body:
          let part = analysis.analyzeExpr(item, bindings)
          var kinds: set[WebTypeKind]
          if part.typ.kind == wtkUnion:
            for member in part.typ.members: kinds.incl member.kind
          else:
            kinds.incl part.typ.kind
          if not (kinds <= displayable):
            raise webError(loc, "web to_str displays Str, Int, F64, Bool, Nil, " &
              "and Sym values, got " & typeName(part.typ))
          result.children.add part
        return
      of "actor/spawn":
        raise webError(loc,
          "actors are outside the web profile: actors require the VM scheduler")
      of "str/join":
        if value.body.len == 1:
          paramTypes = @[webType(wtkList, webType(wtkStr))]
        else:
          paramTypes = @[webType(wtkList, webType(wtkStr)), webType(wtkStr)]
        returnType = webType(wtkStr)
      of "str/split":
        paramTypes = @[webType(wtkStr), webType(wtkStr)]
        returnType = webType(wtkList, webType(wtkStr))
      of "str/empty?":
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkBool)
      of "str/byte_size":
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkInt)
      of "str/slice_bytes":
        paramTypes = @[webType(wtkStr), webType(wtkInt), webType(wtkInt)]
        returnType = webType(wtkStr)
      of "str/trim", "str/lower", "str/upper", "url/encode_component",
          "url/decode_component", "html/escape", "html/attr_escape":
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkStr)
      of "str/to_utf8":
        # The same name the VM's `str` namespace has, and that is the point:
        # a module compiled for both backends puts a string on a wire without
        # knowing which side it is on. `binary/from_str` does this on the VM,
        # but `Bytes` has no counterpart here, so the portable pair speaks
        # `(Buffer U8)`.
        paramTypes = @[webType(wtkStr)]
        returnType = WebType(kind: wtkBuffer, name: "U8")
      of "str/from_utf8":
        paramTypes = @[WebType(kind: wtkBuffer, name: "U8")]
        returnType = webType(wtkStr)
      of "str/starts_with?", "str/ends_with?", "str/contains?":
        paramTypes = @[webType(wtkStr), webType(wtkStr)]
        returnType = webType(wtkBool)
      of "json/parse":
        paramTypes = @[webType(wtkStr)]
        returnType = if expected != nil: expected else: webType(wtkAny)
      of "json/stringify":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkStr)
      # gene/math. F64 in, F64 out — deliberately not accepting Int, and not
      # kind-preserving the way the VM's are. Int lowers to `bigint` here, and
      # `Math.floor` on a bigint throws, so a polymorphic signature would
      # compile and then fail at runtime on exactly the argument the annotation
      # invited. Requiring F64 turns that into a compile error instead.
      of "math/floor", "math/ceil", "math/trunc", "math/round", "math/abs",
         "math/sign", "math/sqrt", "math/exp", "math/log", "math/log2",
         "math/log10", "math/sin", "math/cos", "math/tan", "math/asin",
         "math/acos", "math/atan":
        paramTypes = @[webType(wtkF64)]
        returnType = webType(wtkF64)
      of "math/atan2", "math/pow", "math/hypot", "math/min", "math/max":
        paramTypes = @[webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkF64)
      of "math/clamp":
        paramTypes = @[webType(wtkF64), webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkF64)
      # gene/bit. `Int` is `bigint`, so every operation is available; the
      # helpers in web_bit_emit.nim keep the VM's 64-bit range.
      of webBitFolded:
        # Any number of arguments, and a spread List, which is how a caller
        # combines flags it holds in a collection.
        result = WebExpr(kind: wekBuiltin, typ: webType(wtkInt), loc: loc,
                         text: builtin)
        for (argument, spread) in callArguments(value, loc):
          result.patterns.add newBool(spread)
          result.children.add analysis.analyzeExpr(argument, bindings,
            if spread: webType(wtkList, webType(wtkInt)) else: webType(wtkInt))
        return
      of webBitUnary:
        paramTypes = @[webType(wtkInt)]
        returnType = webType(wtkInt)
      of webBitIndexed:
        paramTypes = @[webType(wtkInt), webType(wtkInt)]
        returnType = webType(if builtin == "bit/test?": wtkBool else: wtkInt)
      # Numeric conversions are idempotent, as on the VM. A length can be
      # converted without the caller needing to know its host representation.
      of "to_int":
        paramTypes = @[WebType(kind: wtkUnion,
          members: @[webType(wtkInt), webType(wtkF64)])]
        returnType = webType(wtkInt)
      of "to_float":
        paramTypes = @[WebType(kind: wtkUnion,
          members: @[webType(wtkInt), webType(wtkF64)])]
        returnType = webType(wtkF64)
      of "console/log", "console/warn", "console/error":
        # `Any` rather than `Str`, deliberately: the values worth logging from a
        # DOM handler are the event and the element, and forcing them through
        # string interpolation would print "[object HTMLElement]" instead of
        # something devtools can expand.
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkNil)
      of "dom/prevent_default", "dom/stop_propagation":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkNil)
      # --- document, window, events, storage, timing ----------------------
      # The surface a browser program needs to own its own main loop. Every one
      # of these is checked against lib.dom.d.ts by tools/check_host_bindings.
      of "dom/element":
        # Throws when the id is missing, rather than returning `EventTarget?`.
        # The profile does not narrow a union on a truthiness test, so a
        # nullable return would be unusable — and a missing mount point is a
        # programming error, not a recoverable condition. Same reasoning as
        # `canvas/context` rejecting a non-canvas.
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkDomTarget)
      of "dom/create_element":
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkDomTarget)
      of "dom/create_text":
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkDomTarget)
      of "dom/append":
        paramTypes = @[webType(wtkDomTarget), webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      of "dom/insert_at":
        paramTypes = @[webType(wtkDomTarget), webType(wtkDomTarget), webType(wtkInt)]
        returnType = webType(wtkNil)
      of "dom/remove":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      of "dom/remove_attribute":
        paramTypes = @[webType(wtkDomTarget), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "dom/set_style":
        paramTypes = @[webType(wtkDomTarget), webType(wtkStr), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "dom/set_text":
        paramTypes = @[webType(wtkDomTarget), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "dom/set_attribute":
        paramTypes = @[webType(wtkDomTarget), webType(wtkStr), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "dom/clear", "dom/focus", "dom/scroll_end":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      of "dom/focused?":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkBool)
      of "dom/active_element", "dom/body":
        paramTypes = @[]
        returnType = webType(wtkDomTarget)
      of "dom/connected?":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkBool)
      of "dom/contains?":
        paramTypes = @[webType(wtkDomTarget), webType(wtkDomTarget)]
        returnType = webType(wtkBool)
      of "dom/focusables":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkList, webType(wtkDomTarget))
      of "dom/set_inert":
        paramTypes = @[webType(wtkDomTarget), webType(wtkBool)]
        returnType = webType(wtkNil)
      of "dom/input_value":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkStr)
      of "dom/set_input_value":
        paramTypes = @[webType(wtkDomTarget), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "dom/near_end":
        paramTypes = @[webType(wtkDomTarget), webType(wtkF64)]
        returnType = webType(wtkBool)
      of "dom/scroll_top", "dom/scroll_height":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkF64)
      of "dom/set_scroll_top":
        paramTypes = @[webType(wtkDomTarget), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "dom/text":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkStr)
      of "dom/set_class":
        paramTypes = @[webType(wtkDomTarget), webType(wtkStr), webType(wtkBool)]
        returnType = webType(wtkNil)
      of "dom/window":
        # Keyboard events do not reach an element unless it is focusable and
        # focused, so a game's key handlers belong on the window. Same for
        # `mouseup`: a release outside the canvas must still end the drag.
        paramTypes = @[]
        returnType = webType(wtkDomTarget)
      of "browser/visible?":
        paramTypes = @[]
        returnType = webType(wtkBool)
      of "dom/inner_width", "dom/inner_height":
        paramTypes = @[]
        returnType = webType(wtkF64)
      of "dom/style_value":
        paramTypes = @[webType(wtkDomTarget), webType(wtkStr)]
        returnType = webType(wtkStr)
      of "dom/rect_left", "dom/rect_top", "dom/rect_width", "dom/rect_height":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkF64)
      of "event/code", "event/key":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkStr)
      of "event/shift_key", "event/ctrl_key", "event/alt_key", "event/meta_key",
         "event/repeat", "event/is_composing":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkBool)
      of "event/button", "event/client_x", "event/client_y", "event/delta_y",
         "event/movement_x", "event/movement_y":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkF64)
      of "frame/request":
        # The callback receives the frame timestamp, so a program can pace
        # itself without reaching for a clock separately.
        let onFrame = webType(wtkCallback)
        onFrame.params = @[webType(wtkF64)]
        onFrame.returnType = webType(wtkNil)
        paramTypes = @[onFrame]
        returnType = webType(wtkNil)
      of "time/now":
        paramTypes = @[]
        returnType = webType(wtkF64)
      of "time/after":
        # `($time/after ms (fn [] : Nil …))` — `setTimeout`, and the profile had
        # no way to wait at all: `frame/request` is the next paint, which is not a
        # duration, and `time/now` only reads the clock. A browser has this and a
        # program that has to let something settle needs it.
        #
        # Continuation-passing for the same reason `http/get` is, and the note
        # there is the argument: the callers that matter are event handlers, and
        # the listener ABI is `Callback [Any] Nil` while `spawn` wants an
        # enclosing scope. A `Task`-returning sleep would read better inside an
        # `await` and cannot be started from a handler, which is where waiting is
        # usually wanted.
        let onDue = webType(wtkCallback)
        onDue.params = @[]
        onDue.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkF64), onDue]
        returnType = webType(wtkNil)
      of "time/sleep":
        # `(await ($time/sleep 200.0))` — the same wait as a `Task`, for the code
        # that *can* await: anything not on the listener ABI. A handler cannot
        # (see `http/get`), which is why `time/after` exists beside this rather
        # than instead of it.
        #
        # A bare `Task` is not registered in a `scope`, so nothing cancels it. That
        # is the honest shape for a sleep — `spawn` is what puts work under a
        # scope's cancellation, and this is not work.
        paramTypes = @[webType(wtkF64)]
        returnType = webType(wtkTask, webType(wtkNil))
      of "browser/origin", "browser/hash", "browser/search", "browser/request_id", "browser/platform":
        paramTypes = @[]
        returnType = webType(wtkStr)
      of "browser/replace_url", "browser/push_url":
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkNil)
      of "browser/copy":
        let onDone = webType(wtkCallback)
        onDone.params = @[webType(wtkBool)]
        onDone.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkStr), onDone]
        returnType = webType(wtkNil)
      of "browser/load_module":
        let onLoad = webType(wtkCallback)
        onLoad.params = @[webType(wtkAny)]
        onLoad.returnType = webType(wtkNil)
        let onError = webType(wtkCallback)
        onError.params = @[webType(wtkStr)]
        onError.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkStr), onLoad, onError]
        returnType = webType(wtkNil)
      of "storage/get", "session_storage/get":
        paramTypes = @[webType(wtkStr)]
        returnType = unionType(webType(wtkStr), webType(wtkNil))
      of "storage/set":
        paramTypes = @[webType(wtkStr), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "session_storage/set":
        paramTypes = @[webType(wtkStr), webType(wtkStr)]
        returnType = webType(wtkBool)
      of "session_storage/remove":
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkNil)
      of "image/load":
        # Load-then-callback rather than a Task, for the same reason http/get
        # is: a Task needs an enclosing `scope`, and page bootstrap has none.
        let onLoad = webType(wtkCallback)
        onLoad.params = @[webType(wtkDomTarget)]
        onLoad.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkStr), onLoad]
        returnType = webType(wtkNil)
      of "files/from_input":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkList, webType(wtkAny))
      of "files/from_event":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkList, webType(wtkAny))
      of "files/name", "files/mime":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkStr)
      of "files/size":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkInt)
      of "files/read_base64":
        let callback = webType(wtkCallback)
        callback.params = @[webType(wtkStr)]
        callback.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkAny), webType(wtkInt), callback, callback]
        returnType = webType(wtkDomTarget)
      of "files/cancel":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      # --- WebSocket --------------------------------------------------------
      #
      # The client half of the only persistent bidirectional transport a
      # browser has. The server half is `$http/ws_accept` on the VM side
      # (`src/gene/http_server.nim`), and the two were built together: a
      # client that can only receive text talks to a server that can only send
      # it, and neither gap is visible until something needs to move bytes.
      #
      # **A socket is an `EventTarget`**, which it genuinely is in the DOM, so
      # this needs no new handle type — the emitted helpers cast, exactly as
      # `dom/rect_*` casts to `Element`. Every entry is checked against
      # lib.dom.d.ts's `WebSocket` by tools/check_host_bindings.
      #
      # **Text and binary arrive on separate callbacks**, rather than one
      # `on_message` taking a union. That is not a preference: the profile does
      # not narrow a union on a truthiness test (see `dom/element`), so a
      # handler taking `Str | (Buffer U8)` could not tell which it had. Two
      # callbacks is the shape the type system can actually express, and it
      # also matches how a caller uses them — a protocol's control messages and
      # its bulk payloads are handled in different places.
      of "ws/connect":
        # `binaryType` is set to "arraybuffer" by the helper, because the
        # default is `Blob` and a Blob only yields its bytes through a promise.
        # A protocol that reads a message synchronously in a handler cannot use
        # that, and the failure is a silent one: `event.data` is simply not a
        # buffer.
        paramTypes = @[webType(wtkStr)]
        returnType = webType(wtkDomTarget)
      of "ws/connect_protocol":
        # `new WebSocket(url, protocol)`: the socket offers one subprotocol and
        # the browser fails the handshake unless the server selects it — the
        # server's `ws_accept ^subprotocol`. Same `binaryType` rule as above.
        paramTypes = @[webType(wtkStr), webType(wtkStr)]
        returnType = webType(wtkDomTarget)
      of "ws/on_open", "ws/on_close":
        let onEvent = webType(wtkCallback)
        onEvent.params = @[]
        onEvent.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkDomTarget), onEvent]
        returnType = webType(wtkNil)
      of "ws/on_text":
        let onText = webType(wtkCallback)
        onText.params = @[webType(wtkStr)]
        onText.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkDomTarget), onText]
        returnType = webType(wtkNil)
      of "ws/on_bytes":
        # `(Buffer U8)`, which is the one buffer type an `ArrayBuffer` wraps
        # without a copy or a reinterpretation. A caller wanting wider elements
        # builds its own view; a caller wanting numbers reads them through the
        # binary codecs, which is what `server/blockfmt.gene` already does on
        # the other side.
        let onBytes = webType(wtkCallback)
        onBytes.params = @[WebType(kind: wtkBuffer, name: "U8")]
        onBytes.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkDomTarget), onBytes]
        returnType = webType(wtkNil)
      of "ws/send":
        paramTypes = @[webType(wtkDomTarget), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "ws/send_bytes":
        paramTypes = @[webType(wtkDomTarget),
                       WebType(kind: wtkBuffer, name: "U8")]
        returnType = webType(wtkNil)
      of "ws/close":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      of "ws/open?":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkBool)
      of "ws/buffered":
        # `bufferedAmount`: bytes handed to `send` that have not gone out yet.
        # §10's mitigation for a reliable-ordered transport is "send position at
        # a fixed low rate and keep block transfer on its own logical channel";
        # this is how a sender knows the socket is falling behind rather than
        # finding out from the latency.
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkF64)
      # --- canvas ---------------------------------------------------------
      # Enough of CanvasRenderingContext2D to draw a game: a context handle, a
      # fill and stroke colour, rectangles, and a blit. Every coordinate is
      # F64, never Int, because the DOM takes `number` and a bigint crossing
      # this boundary would throw.
      # --- WebGL2 -----------------------------------------------------------
      # The 3D counterpart of the canvas block below. Every entry is checked
      # against lib.dom.d.ts by tools/check_host_bindings, exactly as the 2D
      # ones are.
      of "gl/context":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkGl)
      of "gl/viewport":
        paramTypes = @[webType(wtkGl), webType(wtkF64), webType(wtkF64),
                       webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "gl/clear_color":
        paramTypes = @[webType(wtkGl), webType(wtkF64), webType(wtkF64),
                       webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "gl/clear":
        # Colour and depth together. Separating them would mean exposing the
        # bitmask, and no renderer here wants one without the other.
        paramTypes = @[webType(wtkGl)]
        returnType = webType(wtkNil)
      of "gl/enable", "gl/disable", "gl/depth_func", "gl/cull_face",
         "gl/generate_mipmap":
        paramTypes = @[webType(wtkGl), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "gl/create_buffer":
        paramTypes = @[webType(wtkGl)]
        returnType = WebType(kind: wtkGlObject, name: "Buffer")
      of "gl/bind_buffer":
        paramTypes = @[webType(wtkGl), webType(wtkStr),
                       WebType(kind: wtkGlObject, name: "Buffer")]
        returnType = webType(wtkNil)
      of "gl/buffer_data":
        # Handled here rather than through `paramTypes` because the element
        # type varies with the call: vertices are `(Buffer F32)` and indices
        # `(Buffer U16)`, and a fixed signature would have to name one. Any
        # buffer is accepted and its own type is checked; what is *not*
        # accepted is a `List`, which would need a copy and a conversion on
        # every upload.
        if value.body.len != 4:
          raise webError(loc, "web gl/buffer_data expects 4 argument(s)")
        let context = analysis.analyzeExpr(value.body[0], bindings,
                                           webType(wtkGl))
        let data = analysis.analyzeExpr(value.body[2], bindings)
        if data.typ.kind != wtkBuffer:
          raise webError(loc, "gl/buffer_data expects a (Buffer T), got " &
            typeName(data.typ))
        var resolved: seq[string]
        for i in [1, 3]:
          if value.body[i].kind != vkString:
            raise webError(loc,
              "gl/buffer_data target and usage must be literal strings")
          let constant = glEnumConstant(value.body[i].strVal)
          if constant.len == 0:
            raise webError(loc, "unknown WebGL enum: " & value.body[i].strVal)
          resolved.add constant
        # Target and usage are resolved to their WebGL constant names here, so
        # the emitter never sees a Gene-side spelling.
        return WebExpr(kind: wekBuiltin, typ: webType(wtkNil), loc: loc,
          text: builtin, keys: resolved, children: @[context, data])
      of "gl/create_shader":
        paramTypes = @[webType(wtkGl), webType(wtkStr)]
        returnType = WebType(kind: wtkGlObject, name: "Shader")
      of "gl/shader_source":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Shader"),
                       webType(wtkStr)]
        returnType = webType(wtkNil)
      of "gl/compile_shader":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Shader")]
        returnType = webType(wtkNil)
      of "gl/shader_compiled?":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Shader")]
        returnType = webType(wtkBool)
      of "gl/shader_log":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Shader")]
        returnType = webType(wtkStr)
      of "gl/create_program":
        paramTypes = @[webType(wtkGl)]
        returnType = WebType(kind: wtkGlObject, name: "Program")
      of "gl/attach_shader":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Program"),
                       WebType(kind: wtkGlObject, name: "Shader")]
        returnType = webType(wtkNil)
      of "gl/link_program", "gl/use_program":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Program")]
        returnType = webType(wtkNil)
      of "gl/program_linked?":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Program")]
        returnType = webType(wtkBool)
      of "gl/program_log":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Program")]
        returnType = webType(wtkStr)
      of "gl/attrib_location":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Program"),
                       webType(wtkStr)]
        returnType = webType(wtkF64)
      of "gl/enable_attrib":
        paramTypes = @[webType(wtkGl), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "gl/attrib_pointer":
        # location, size, component type, normalized, stride, offset
        paramTypes = @[webType(wtkGl), webType(wtkF64), webType(wtkF64),
                       webType(wtkStr), webType(wtkBool), webType(wtkF64),
                       webType(wtkF64)]
        returnType = webType(wtkNil)
      of "gl/uniform_location":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "Program"),
                       webType(wtkStr)]
        returnType = WebType(kind: wtkGlObject, name: "UniformLocation")
      of "gl/uniform_f", "gl/uniform_i":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "UniformLocation"),
                       webType(wtkF64)]
        returnType = webType(wtkNil)
      of "gl/uniform_3f":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "UniformLocation"),
                       webType(wtkF64), webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "gl/uniform_matrix4":
        # The one uniform that takes bulk data, and the reason `(Buffer F32)`
        # had to reach the profile before any of this could be written.
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "UniformLocation"),
                       WebType(kind: wtkBuffer, name: "F32")]
        returnType = webType(wtkNil)
      of "gl/create_vertex_array":
        paramTypes = @[webType(wtkGl)]
        returnType = WebType(kind: wtkGlObject, name: "VertexArray")
      of "gl/bind_vertex_array":
        paramTypes = @[webType(wtkGl),
                       WebType(kind: wtkGlObject, name: "VertexArray")]
        returnType = webType(wtkNil)
      of "gl/create_texture":
        paramTypes = @[webType(wtkGl)]
        returnType = WebType(kind: wtkGlObject, name: "Texture")
      of "gl/bind_texture":
        paramTypes = @[webType(wtkGl), webType(wtkStr),
                       WebType(kind: wtkGlObject, name: "Texture")]
        returnType = webType(wtkNil)
      of "gl/tex_image_2d":
        # Sourced from a loaded image, which is what `$image/load` returns.
        paramTypes = @[webType(wtkGl), webType(wtkStr), webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      of "gl/tex_parameter":
        paramTypes = @[webType(wtkGl), webType(wtkStr), webType(wtkStr),
                       webType(wtkStr)]
        returnType = webType(wtkNil)
      of "gl/draw_arrays":
        paramTypes = @[webType(wtkGl), webType(wtkStr), webType(wtkF64),
                       webType(wtkF64)]
        returnType = webType(wtkNil)
      of "gl/draw_elements":
        paramTypes = @[webType(wtkGl), webType(wtkStr), webType(wtkF64),
                       webType(wtkStr), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "canvas/context":
        # The element is an EventTarget (a canvas is one); the result is the
        # 2D context, which is not.
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkDomCanvas)
      of "canvas/set_size":
        paramTypes = @[webType(wtkDomTarget), webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "audio/context":
        # A `BaseAudioContext` is an `EventTarget`, so the handle needs no type
        # of its own — the same reasoning `canvas/context` uses for its cast.
        paramTypes = @[]
        returnType = webType(wtkDomTarget)
      of "audio/resume", "audio/close":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      of "audio/capture_open", "audio/capture_open_raw":
        let frame = webType(wtkCallback)
        frame.params = @[WebType(kind: wtkBuffer, name: "U8")]
        frame.returnType = webType(wtkNil)
        let level = webType(wtkCallback)
        level.params = @[webType(wtkF64)]
        level.returnType = webType(wtkNil)
        let error = webType(wtkCallback)
        error.params = @[webType(wtkStr)]
        error.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkDomTarget), webType(wtkF64), webType(wtkF64), frame, level, error]
        returnType = webType(wtkDomTarget)
      of "audio/capture_finish", "audio/player_on_start", "audio/player_on_drain":
        let callback = webType(wtkCallback)
        callback.params = @[]
        callback.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkDomTarget), callback]
        returnType = webType(wtkNil)
      of "audio/capture_close", "audio/player_fade_stop":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      of "audio/player_open":
        let error = webType(wtkCallback)
        error.params = @[webType(wtkStr)]
        error.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkDomTarget), webType(wtkF64), error]
        returnType = webType(wtkDomTarget)
      of "audio/player_push":
        paramTypes = @[webType(wtkDomTarget), WebType(kind: wtkBuffer, name: "U8")]
        returnType = webType(wtkNil)
      of "audio/player_queued_ms", "audio/player_played_bytes":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkF64)
      of "speech/recognizer_available?", "speech/synth_available?":
        paramTypes = @[]
        returnType = webType(wtkBool)
      of "speech/voices":
        paramTypes = @[]
        returnType = webType(wtkList, webType(wtkAny))
      of "speech/recognize_start":
        let textCallback = webType(wtkCallback)
        textCallback.params = @[webType(wtkStr)]
        textCallback.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkStr), textCallback, textCallback, textCallback]
        returnType = webType(wtkDomTarget)
      of "speech/recognize_stop", "speech/recognize_abort":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkNil)
      of "speech/speak":
        let started = webType(wtkCallback)
        started.params = @[]
        started.returnType = webType(wtkNil)
        let ended = webType(wtkCallback)
        ended.params = @[webType(wtkStr)]
        ended.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkStr), webType(wtkStr), webType(wtkF64), started, ended]
        returnType = webType(wtkNil)
      of "speech/cancel":
        paramTypes = @[]
        returnType = webType(wtkNil)
      of "audio/tone":
        # context, frequency (Hz), duration (s), gain (0..1)
        paramTypes = @[webType(wtkDomTarget), webType(wtkF64), webType(wtkF64),
                       webType(wtkF64)]
        returnType = webType(wtkNil)
      of "audio/noise":
        # context, duration (s), gain (0..1)
        paramTypes = @[webType(wtkDomTarget), webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "canvas/width", "canvas/height":
        paramTypes = @[webType(wtkDomTarget)]
        returnType = webType(wtkF64)
      of "canvas/set_fill", "canvas/set_stroke":
        paramTypes = @[webType(wtkDomCanvas), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "canvas/set_line_width":
        paramTypes = @[webType(wtkDomCanvas), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "canvas/set_smoothing":
        paramTypes = @[webType(wtkDomCanvas), webType(wtkBool)]
        returnType = webType(wtkNil)
      of "canvas/fill_rect", "canvas/stroke_rect", "canvas/clear_rect":
        paramTypes = @[webType(wtkDomCanvas), webType(wtkF64), webType(wtkF64),
                       webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "canvas/linear_gradient":
        paramTypes = @[webType(wtkDomCanvas), webType(wtkF64), webType(wtkF64),
                       webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkDomGradient)
      of "canvas/add_color_stop":
        paramTypes = @[webType(wtkDomGradient), webType(wtkF64), webType(wtkStr)]
        returnType = webType(wtkNil)
      of "canvas/set_fill_gradient":
        paramTypes = @[webType(wtkDomCanvas), webType(wtkDomGradient)]
        returnType = webType(wtkNil)
      of "canvas/draw_image":
        # The nine-argument form: source rect and destination rect. A tile
        # atlas needs exactly this, and the shorter overloads are a strict
        # subset a caller can express by passing the full rect.
        paramTypes = @[webType(wtkDomCanvas), webType(wtkDomTarget),
                       webType(wtkF64), webType(wtkF64), webType(wtkF64),
                       webType(wtkF64), webType(wtkF64), webType(wtkF64),
                       webType(wtkF64), webType(wtkF64)]
        returnType = webType(wtkNil)
      of "http/request":
        # A result callback handles HTTP refusals and disconnected clients
        # explicitly. Network failure has status 0; HTTP statuses are intact.
        let onResult = webType(wtkCallback)
        onResult.params = @[webType(wtkInt), webType(wtkStr)]
        onResult.returnType = webType(wtkNil)
        paramTypes = @[webType(wtkStr), webType(wtkStr), webType(wtkStr),
                       webType(wtkPropMap), onResult]
        returnType = webType(wtkNil)
      of "http/post_form", "http/get":
        # Continuation-passing rather than `Task`-returning, because the only
        # caller that matters is a DOM event handler: the listener ABI requires
        # `Callback [Any] Nil`, and `spawn` requires an enclosing `scope`, so
        # an async request cannot be started from a handler at all. A success
        # callback can.
        #
        # Only success is a callback. A non-2xx status or a transport failure
        # rethrows on the task queue, which makes it an ordinary uncaught error
        # reaching window.onerror and devtools — the alternative, an optional
        # error callback, makes silently discarding failures the default.
        let onOk = webType(wtkCallback)
        onOk.params = @[webType(wtkStr)]
        onOk.returnType = webType(wtkNil)
        paramTypes =
          if builtin == "http/get": @[webType(wtkStr), onOk]
          else: @[webType(wtkStr), webType(wtkStr), onOk]
        returnType = webType(wtkNil)
      of "size":
        if value.body.len != 1:
          raise webError(loc, "web size expects one value")
        let input = analysis.analyzeExpr(value.body[0], bindings)
        if input.typ.kind in {wtkPropMap, wtkMap}:
          raise webError(loc, "web size expects a list-like value, got Map; use $map_size")
        return WebExpr(kind: wekBuiltin, typ: webType(wtkInt), loc: loc,
          text: "size", children: @[input])
      of "absent?", "present?":
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkBool)
      of "leaf?":
        # The same base case the VM's `leaf?` provides, and for the same
        # reason: a generic walk over view/data trees needs a way to stop at a
        # text value without path-reading a field a Str does not declare.
        paramTypes = @[webType(wtkAny)]
        returnType = webType(wtkBool)
      of "buffer":
        # `(buffer T n)` — n zeroed elements, lowered to `new Float32Array(n)`
        # and friends. Handled here rather than through `paramTypes` because the
        # first argument is a *type name*, not a value: analysing it as an
        # expression would look `F32` up as a binding and fail.
        #
        # Only the sized form. The VM also accepts `(buffer T [items])`, but the
        # element list would have to be `(List Int)` for the integer element
        # types and `(List F64)` for the float ones — an Int/F64 split in the
        # one construct whose whole purpose is to avoid it. Sized allocation is
        # what the hot paths use; a literal buffer can be allocated and
        # assigned.
        if value.body.len != 2:
          raise webError(loc,
            "web buffer expects an element type and a length, as (buffer F32 n)")
        if value.body[0].kind != vkSymbol or
            value.body[0].symVal notin bufferElementTypes:
          raise webError(loc, "Buffer element type must be one of " &
            bufferElementTypes.join(", ") & ", got " & value.body[0].print())
        let bufferType = WebType(kind: wtkBuffer, name: value.body[0].symVal)
        let length = analysis.analyzeExpr(value.body[1], bindings,
          WebType(kind: wtkUnion,
            members: @[webType(wtkInt), webType(wtkF64)]))
        return WebExpr(kind: wekBuiltin, typ: bufferType, loc: loc,
          text: "buffer", keys: @[bufferType.name], children: @[length])
      of "node/head":
        paramTypes = @[webType(wtkNode)]
        returnType = webType(wtkSym)
      of "node/props":
        paramTypes = @[webType(wtkNode)]
        returnType = webType(wtkPropMap)
      of "node/body":
        paramTypes = @[webType(wtkNode)]
        returnType = webType(wtkList, webType(wtkAny))
      of "to_stream":
        if value.body.len != 1:
          raise webError(loc, "web to_stream expects one List")
        let input = analysis.analyzeExpr(value.body[0], bindings)
        if input.typ.kind == wtkStream:
          # Identity, matching the VM: a `=>` stage normalizes an unknown
          # receiver into the lazy tier and must not convert twice.
          return input
        if input.typ.kind != wtkList:
          raise webError(loc, "web to_stream expects a List or Stream")
        return WebExpr(kind: wekBuiltin, typ: webType(wtkStream, input.typ.item),
          loc: loc, text: builtin, children: @[input])
      of "map_size", "map_empty?", "map_map", "map_filter", "map_filter_map", "map_each":
        if builtin in ["map_size", "map_empty?"] and value.body.len != 1:
          raise webError(loc, "web " & builtin & " expects one Map")
        if builtin notin ["map_size", "map_empty?"] and value.body.len != 2:
          raise webError(loc, "web " & builtin & " expects a Map and callback")
        let input = analysis.analyzeExpr(value.body[0], bindings)
        if input.typ.kind notin {wtkPropMap, wtkMap}:
          raise webError(loc, "web " & builtin &
            " expects a Map or a node, got " & typeName(input.typ))
        if builtin == "map_size":
          return WebExpr(kind: wekBuiltin, typ: webType(wtkInt), loc: loc,
            text: "map_size", children: @[input])
        if builtin == "map_empty?":
          return WebExpr(kind: wekBuiltin, typ: webType(wtkBool), loc: loc,
            text: "map_empty?", children: @[input])
        let inputItem = if input.typ.kind == wtkMap: input.typ.params[1]
                        else: webType(wtkAny)
        let callbackExpected = WebType(kind: wtkCallback, name: "callable context",
          params: @[inputItem], returnType: webType(wtkAny))
        let callback = analysis.analyzeExpr(value.body[1], bindings, callbackExpected)
        if builtin == "map_each":
          return WebExpr(kind: wekBuiltin, typ: webType(wtkNil), loc: loc,
            text: "map_each", children: @[input, callback])
        let itemType = if builtin == "map_filter": inputItem
                       elif builtin == "map_filter_map": withoutNil(callback.typ.returnType)
                       else: normalizeMapResult(callback.typ.returnType)
        let resultType = case input.typ.kind
          of wtkMap: WebType(kind: wtkMap, params: @[input.typ.params[0], itemType])
          of wtkPropMap: webType(wtkPropMap)
          else: input.typ
        return WebExpr(kind: wekBuiltin, typ: resultType,
          loc: loc, text: builtin, children: @[input, callback])
      of "map", "filter_map", "filter":
        if value.body.len != 2:
          raise webError(loc, "web " & builtin & " expects a collection and callback")
        let input = analysis.analyzeExpr(value.body[0], bindings)
        if input.typ.kind in {wtkPropMap, wtkMap}:
          let replacement = case builtin
            of "map": "$map_map"
            of "filter": "$map_filter"
            of "filter_map": "$map_filter_map"
            else: "$map_map"
          raise webError(loc, "web " & builtin &
            " expects a list-like value, got Map; use " & replacement)
        if input.typ.kind notin {wtkStream, wtkList}:
          raise webError(loc, "web " & builtin & " expects a List or Stream")
        let inputItem = if input.typ.kind in {wtkList, wtkStream}: input.typ.item
                        else: webType(wtkAny)
        let callbackExpected = WebType(kind: wtkCallback, name: "callable context",
          params: @[inputItem], returnType: webType(wtkAny))
        let callback = analysis.analyzeExpr(value.body[1], bindings, callbackExpected)
        let itemType = if builtin == "filter": inputItem
                       elif builtin == "filter_map": withoutNil(callback.typ.returnType)
                       else: normalizeMapResult(callback.typ.returnType)
        let resultType = webType(input.typ.kind, itemType)
        return WebExpr(kind: wekBuiltin, typ: resultType,
          loc: loc, text: builtin, children: @[input, callback])
      of "each":
        if value.body.len != 2:
          raise webError(loc, "web each expects a sequence and a callback")
        let input = analysis.analyzeExpr(value.body[0], bindings)
        if input.typ.kind in {wtkPropMap, wtkMap}:
          raise webError(loc, "web each expects a list-like value, got Map; use $map_each")
        if input.typ.kind notin {wtkStream, wtkList}:
          raise webError(loc, "web each expects a List or Stream")
        let callbackExpected = WebType(kind: wtkCallback, name: "callable context",
          params: @[input.typ.item], returnType: webType(wtkAny))
        let callback = analysis.analyzeExpr(value.body[1], bindings,
                                            callbackExpected)
        return WebExpr(kind: wekBuiltin, typ: webType(wtkNil), loc: loc,
          text: builtin, children: @[input, callback])
      of "take":
        if value.body.len != 2:
          raise webError(loc, "web take expects a List or Stream and an Int")
        let input = analysis.analyzeExpr(value.body[0], bindings)
        if input.typ.kind notin {wtkList, wtkStream}:
          raise webError(loc, "web take expects a List or Stream")
        let count = analysis.analyzeExpr(value.body[1], bindings,
                                          webType(wtkInt))
        return WebExpr(kind: wekBuiltin, typ: input.typ, loc: loc,
          text: builtin, children: @[input, count])
      of "into":
        if value.body.len != 2:
          raise webError(loc, "web into expects stream and destination")
        let input = analysis.analyzeExpr(value.body[0], bindings)
        if input.typ.kind != wtkStream:
          raise webError(loc, "web into expects a Stream")
        let destinationExpected =
          if value.body[1].kind == vkList and
              (expected == nil or expected.kind != wtkList):
            webType(wtkList, input.typ.item)
          else: expected
        let destination = analysis.analyzeExpr(value.body[1], bindings,
                                                destinationExpected)
        if destination.typ.kind notin {wtkList, wtkPropMap}:
          raise webError(loc, "web into supports mutable List and PropMap destinations")
        return WebExpr(kind: wekBuiltin, typ: destination.typ, loc: loc,
          text: builtin, children: @[input, destination])
      else:
        raise webError(loc, "portable web stdlib does not provide " & builtin)
      if value.body.len != paramTypes.len:
        raise webError(loc, "web " & builtin & " expects " &
          $paramTypes.len & " argument(s)")
      result = WebExpr(kind: wekBuiltin, typ: returnType, loc: loc,
                       text: builtin)
      var indentExpr: WebExpr = nil
      if builtin == "json/stringify":
        # `^^omit_nil` leaves out every nil-valued key at every depth, and
        # `^indent n` re-indents with n spaces per level.
        for key, flag in value.props:
          case key
          of "omit_nil":
            if flag.kind != vkBool:
              raise webError(loc, "web json/stringify ^omit_nil must be Bool")
            result.boolValue = flag.boolVal
          of "indent":
            indentExpr = analysis.analyzeExpr(flag, bindings, webType(wtkInt))
          else:
            raise webError(loc,
              "web json/stringify accepts only ^omit_nil and ^indent")
      # WebGL enum arguments are resolved at compile time. Each one must be a
      # literal from `glEnums`, and the resolved constant names travel in
      # `keys` in argument order — so `INVALID_ENUM` becomes a compile error
      # with a position instead of a frame that silently draws nothing.
      for position in glEnumArgPositions(builtin):
        if position >= value.body.len or value.body[position].kind != vkString:
          raise webError(loc, "web " & builtin & " argument " & $position &
            " must be a literal WebGL enum string")
        let constant = glEnumConstant(value.body[position].strVal)
        if constant.len == 0:
          raise webError(loc, "unknown WebGL enum: " &
            value.body[position].strVal)
        result.keys.add constant
      for i, item in value.body:
        result.children.add analysis.analyzeExpr(item, bindings, paramTypes[i])
      if indentExpr != nil: result.children.add indentExpr
      return
    if value.head.kind == vkNode and value.head.head.isSym("path") and
        value.head.body.len == 2 and value.head.body[0].kind == vkSymbol and
        value.head.body[1].kind == vkSymbol and
        analysis.enumDecls.hasKey(value.head.body[0].symVal):
      let declaration = analysis.enumDecls[value.head.body[0].symVal]
      let variant = findVariant(declaration, value.head.body[1].symVal)
      if value.body.len != variant.payload.len:
        raise webError(loc, "web enum variant " & variant.sourceName &
          " expects " & $variant.payload.len & " value(s)")
      result = WebExpr(kind: wekEnum,
        typ: WebType(kind: wtkNominal, name: declaration.sourceName),
        text: declaration.identityName & "/" & variant.sourceName, loc: loc)
      for i, item in value.body:
        result.children.add analysis.analyzeExpr(item, bindings,
                                                  variant.payload[i])
      return
    if value.head.kind == vkNode and value.head.head.isSym("path") and
        value.head.body.len >= 2 and value.head.body[0].isSym("gene") and
        value.head.body[1].isSym("actor"):
      raise webError(loc,
        "actors are outside the web profile: actors require the VM scheduler")
    if value.head.kind == vkNode and value.head.head.isSym("path") and
        value.head.body.len >= 3 and value.head.body[0].isSym("gene") and
        value.head.body[1].isSym("ns"):
      var callee = analysis.analyzeExpr(value.head, bindings)
      callee.typ = WebType(kind: wtkCallable, name: "bare",
                           returnType: webType(wtkAny))
      return analysis.analyzeCallableInvocation(value, callee, bindings, loc)
    raise webError(loc, "dynamic calls are outside the web profile")
  let name = value.head.symVal
  case name
  of "macro":
    raise webError(loc,
      "local macros are outside the web profile: expansion requires the Gene compiler at runtime")
  of "fn!":
    raise webError(loc,
      "fn! was removed; define a named fexpr with (fn name! ...)")
  of "eval":
    raise webError(loc,
      "eval is outside the web profile: it requires the whole Gene front end in the browser")
  of "supervisor":
    raise webError(loc,
      "actors are outside the web profile: supervisors require the VM scheduler")
  of "import_impl":
    raise webError(loc,
      "import_impl is outside the web profile: web impl visibility must be fixed at compile time")
  of "derive":
    raise webError(loc,
      "derive is outside the web profile: it remains VM module-initialization behavior")
  of "$freeze", "$thaw", "freeze", "thaw":
    raise webError(loc,
      "deep freeze/thaw is outside the web profile: it requires persistent structural sharing")
  of "AtomicCell":
    raise webError(loc,
      "AtomicCell is outside the web profile: the target is single-threaded")
  of "Channel", "ActorRef":
    raise webError(loc,
      name & " is outside the web profile: actors and channels require the VM scheduler")
  else: discard
  if name == "msg":
    if value.body.len == 2 and value.body[0].isSym("Self") and
        value.body[1].kind == vkSymbol:
      if expected == nil and analysis.currentTypeName.len > 0:
        let hint = WebType(kind: wtkCallback, name: "message",
          params: @[WebType(kind: wtkNominal, name: analysis.currentTypeName)],
          returnType: webType(wtkAny))
        return analysis.analyzeCall(value, bindings, hint)
      if expected == nil or expected.kind notin {wtkCallable, wtkCallback} or
          expected.params.len == 0 or expected.restType != nil or
          expected.namedKeys.len > 0:
        raise webError(loc, "web Self message value requires a fixed Callable signature with a statically typed receiver")
      var inner = copyBindings(bindings)
      var args: seq[Value]
      var params: seq[WebParam]
      for i, typ in expected.params:
        let name = "$message_arg_" & $i
        inner[name] = WebBinding(typ: typ)
        args.add newSym(name)
        params.add WebParam(sourceName: name, emittedName: mangleWebName(name), typ: typ)
      let send = newNode(args[0], body = @[newSym("~"), value.body[1]] & args[1 .. ^1])
      let body = analysis.analyzeCall(send, inner, nil)
      let callbackType = WebType(kind: wtkCallback, name: "message",
        params: expected.params, returnType: body.typ)
      return WebExpr(kind: wekMessage, typ: callbackType, loc: loc,
        children: @[WebExpr(kind: wekLambda, typ: callbackType, loc: loc,
          params: params, children: @[body])])
    if value.body.len != 2 or value.body[0].kind != vkSymbol or
        value.body[1].kind != vkSymbol or
        not analysis.protocolDecls.hasKey(value.body[0].symVal):
      raise webError(loc, "web message value requires static Protocol:message")
    let protocol = analysis.protocolDecls[value.body[0].symVal]
    let receiverType = if expected != nil and expected.params.len > 0:
      expected.params[0] else: webType(wtkAny)
    let messageDecl = analysis.concreteWebMessage(receiverType,
      findProtocolMessage(protocol, value.body[1].symVal))
    var callbackType = WebType(kind: wtkCallback, name: "message",
      params: @[webType(wtkAny)], returnType: messageDecl.returnType)
    callbackType.optionalParams = @[false]
    for param in messageDecl.params:
      callbackType.params.add param.typ
      callbackType.optionalParams.add param.optional
    if expected != nil and expected.kind == wtkCallback and
        expected.name == "callable context" and
        expected.params.len == callbackType.params.len and
        accepts(analysis, expected.returnType, callbackType.returnType):
      callbackType = expected
    return WebExpr(kind: wekMessage, typ: callbackType, loc: loc,
      text: messageDecl.symbolName, paramTypes: callbackType.params,
      defaultFactory: (if messageDecl.universalDefault: messageDecl.defaultFactory else: ""))
  if name == "quote":
    if value.body.len != 1:
      raise webError(loc, "web quote expects one datum")
    return analysis.analyzeDatum(value.body[0], loc)
  if name == "quasiquote":
    if value.body.len != 1:
      raise webError(loc, "web quasiquote expects one template")
    return analysis.analyzeTemplate(value.body[0], bindings, loc)
  if name == "range":
    return analysis.analyzePathRange(value, bindings, loc)
  if name == "path":
    if value.body.len < 2:
      raise webError(loc, "web path requires a base and member")
    let marker = analysis.pathToolName(value)
    if marker in webPathMarkers: return pathOp("marker:" & marker, loc)
    if value.body[0].isSym("gene") and value.body[1].isSym("ns"):
      if analysis.currentNamespaceBinding.len == 0:
        raise webError(loc, "$ns is not available here")
      let base = WebExpr(kind: wekBinding, typ: webType(wtkNamespace), loc: loc,
                         text: analysis.currentNamespaceBinding)
      if value.body.len == 2:
        return base
      result = WebExpr(kind: wekPath, typ: webType(wtkAny), loc: loc,
                       children: @[base])
      for i in 2 ..< value.body.len:
        let segment = value.body[i]
        if segment.kind == vkSymbol:
          result.keys.add segment.symVal
        elif segment.kind == vkInt:
          result.keys.add segment.intToString
        elif segment.kind == vkNode and segment.head.isSym("unquote") and
            segment.body.len == 1:
          result.keys.add ""
          result.children.add analysis.analyzeExpr(segment.body[0], bindings)
        else:
          raise webError(loc, "web $ns path segment must be static or `%` dynamic")
      return
    if value.body[0].isSym("gene") and value.body[1].isSym("err_msg"):
      raise webError(loc, "$err_msg was removed; read the message with $err/.message")
    if value.body[0].isSym("gene") and value.body[1].isSym("err"):
      if not bindings.hasKey(WebCatchErrorBindingName):
        raise webError(loc, "$err is only available inside a catch body")
      if value.body.len == 2:
        return analysis.analyzeExpr(newSym(WebCatchErrorBindingName),
                                    bindings, expected)
      var rewritten = @[newSym(WebCatchErrorBindingName)]
      for i in 2 ..< value.body.len:
        rewritten.add value.body[i]
      return analysis.analyzeExpr(newNode(newSym("path"), body = rewritten),
                                  bindings, expected)
    # `recv/.msg` is the zero-argument send `(recv .msg)` — archive/docs/workflows.md
    # prefers it, and the reader lowers the dot segment to a compact internal
    # marker. Desugared here rather than given its own analysis so the two
    # spellings are one code path from this point down: same typing, same
    # method lookup, same diagnostics. Without it every segment reads as a
    # property key and `buf/.len` types as a member that does not exist.
    if needsPathWalk(value, bindings):
      let receiver = analysis.analyzeExpr(value.body[0], bindings)
      let selector = analysis.analyzeSelector(slashParts(value), bindings, loc,
                                              fromSlash = true)
      return pathOp("read", loc, expected, @[receiver, selector])
    let last = value.body[^1]
    if last.kind == vkSymbol and
        ((last.symVal.len > 1 and last.symVal.startsWith("~")) or
         (last.symVal.len > 2 and last.symVal.startsWith("?~"))):
      let optional = last.symVal.startsWith("?~")
      let rest = last.symVal[(if optional: 2 else: 1) .. ^1]
      let receiver =
        if value.body.len == 2: value.body[0]
        else: newNode(newSym("path"), body = value.body[0 .. ^2])
      let callee =
        if rest.len > 1 and rest[0] == '%':
          newNode(newSym("unquote"), body = @[newSym(rest[1 .. ^1])])
        elif qualifiedMessageSplit(rest) > 0:
          let split = qualifiedMessageSplit(rest)
          newNode(newSym("msg"), body = @[newSym(rest[0..<split]), newSym(rest[split + 1..^1])])
        else:
          newSym(rest)
      let desugared = newNode(receiver,
        body = @[newSym(if optional: "?~" else: "~"), callee])
      return analysis.analyzeExpr(desugared, bindings, expected)
    var qualifiedSegments: seq[string]
    var qualified = true
    for segment in value.body:
      if segment.kind != vkSymbol: qualified = false
      else: qualifiedSegments.add segment.symVal
    let qualifiedName = qualifiedSegments.join("/")
    if qualified and analysis.signatures.hasKey(qualifiedName):
      let signature = analysis.signatures[qualifiedName]
      return WebExpr(kind: wekBinding,
        typ: callbackType(signature),
        loc: loc, text: signature.valueName)
    if value.body.len == 2 and value.body[0].kind == vkSymbol and
        value.body[1].kind == vkSymbol and
        analysis.enumDecls.hasKey(value.body[0].symVal):
      let declaration = analysis.enumDecls[value.body[0].symVal]
      let variant = findVariant(declaration, value.body[1].symVal)
      if variant.payload.len != 0:
        raise webError(loc, "web enum payload variant must be called")
      return WebExpr(kind: wekEnum,
        typ: WebType(kind: wtkNominal, name: declaration.sourceName),
        text: declaration.identityName & "/" & variant.sourceName, loc: loc)
    result = WebExpr(kind: wekPath, loc: loc)
    result.children.add analysis.analyzeExpr(value.body[0], bindings)
    for i in 1 ..< value.body.len:
      let segment = value.body[i]
      if segment.kind == vkSymbol:
        result.keys.add segment.symVal
      elif segment.kind == vkInt:
        result.keys.add segment.intToString
      elif segment.kind == vkNode and segment.head.isSym("unquote") and
          segment.body.len == 1:
        result.keys.add ""
        result.children.add analysis.analyzeExpr(segment.body[0], bindings)
      else:
        raise webError(loc, "web path segment must be static or `%` dynamic")
    let baseType = result.children[0].typ
    if baseType.kind == wtkList and result.keys.len == 1:
      result.typ = baseType.item
    elif baseType.kind == wtkNominal and baseType.name == "Call":
      result.typ = if expected != nil: expected else: webType(wtkAny)
    elif baseType.kind in {wtkNominal, wtkUnion} and result.keys.len == 1:
      if result.keys[0].len > 0 and
          result.keys[0].allCharsInSet({'0'..'9'}):
        result.typ = analysis.findBodyType(baseType, parseInt(result.keys[0]))
      else:
        result.typ = analysis.pathFieldType(baseType, result.keys[0])
      if result.typ == nil:
        raise webError(loc, "web type " & typeName(baseType) & " has no field " &
          result.keys[0])
    elif baseType.kind == wtkNominal and result.keys.len > 1:
      var current = baseType
      for key in result.keys:
        if key.len == 0: current = webType(wtkAny)
        else:
          let found = analysis.pathFieldType(current, key)
          current = if found == nil: webType(wtkAny) else: found
      result.typ = current
    elif expected != nil:
      result.typ = expected
    else:
      result.typ = webType(wtkAny)
    return
  if name == "Path":
    return analysis.analyzeSelector(value.body, bindings, loc, value, expected)
  if name == "new":
    if value.body.len < 1 or value.body[0].kind != vkSymbol or
        not analysis.typeDecls.hasKey(value.body[0].symVal):
      raise webError(loc, "web new expects a declared type")
    let declaration = analysis.typeDecls[value.body[0].symVal]
    let constructor = analysis.findConstructor(declaration)
    if constructor == nil:
      raise webError(loc, "web type " & declaration.sourceName &
        " has no constructor")
    if not acceptsWebArity(constructor.params, value.body.len - 1):
      raise webError(loc, "web constructor " & declaration.sourceName &
        " expects " & $constructor.params.len & " argument(s)")
    result = WebExpr(kind: wekNew,
      typ: WebType(kind: wtkNominal, name: declaration.sourceName),
      loc: loc, text: declaration.emittedName, boolValue: true)
    for i in 1 ..< value.body.len:
      result.children.add analysis.analyzeExpr(value.body[i], bindings,
        constructor.params[i - 1].typ)
    return
  if name == "fail":
    if value.body.len != 1:
      raise webError(loc, "web fail expects one error value")
    var errorValue = analysis.analyzeExpr(value.body[0], bindings)
    if errorValue.typ.kind == wtkStr:
      # `(fail "message")` raises an AdHocError, as on the VM.
      errorValue = WebExpr(kind: wekNew,
        typ: WebType(kind: wtkNominal, name: "AdHocError"), loc: loc,
        text: analysis.typeDecls["AdHocError"].emittedName, immutable: true,
        keys: @["_msg"], propCount: 1, children: @[errorValue])
    if errorValue.typ.kind != wtkNominal or
        errorValue.typ.name notin analysis.errorTypes:
      raise webError(loc, "web fail value must implement Error or be a Str")
    return WebExpr(kind: wekFail, typ: webType(wtkNever), loc: loc,
      children: @[errorValue])
  if name == "try":
    var i = 0
    var tryForms: seq[Value]
    while i < value.body.len and not (value.body[i].isSym("catch") or
                                      value.body[i].isSym("unwind") or
                                      value.body[i].isSym("ensure")):
      tryForms.add value.body[i]
      inc i
    if tryForms.len == 0:
      raise webError(loc, "web try requires a body")
    analysis.enterBindingScope()
    var tryBindings = copyBindings(bindings)
    let tryBody = analysis.analyzeSequence(tryForms, tryBindings, expected, loc)
    result = WebExpr(kind: wekTry, typ: tryBody.typ, loc: loc,
                     children: @[tryBody])
    # Only the protected body's own declarations are visible to *all* clauses.
    # Keep the original binding types and mutability; storage starts at nil
    # in case control leaves before the initializer completes.
    for _, binding in tryBindings.mpairs:
      if binding.scopeId == analysis.bindingScopeId and not binding.branchOnly:
        result.protectedNames.add binding.emittedName
        # A non-returning initializer leaves a readable nil, not a Never
        # expression (which would suppress a handler's return entirely).
        if binding.typ.kind == wtkNever: binding.typ = webType(wtkNil)
    result.protectedNames.sort()
    while i < value.body.len and value.body[i].isSym("catch"):
      inc i
      if i >= value.body.len:
        raise webError(loc, "web catch requires an error type")
      let errorType = value.body[i]
      if errorType.kind in {vkNil, vkBool, vkInt, vkFloat, vkString,
                            vkChar, vkList, vkMap, vkSet, vkHashMap} or
          errorType.isSym("_") or
          (errorType.kind == vkNode and errorType.props.len > 0):
        raise webError(loc,
          "web catch requires an error type; use Error to catch every recoverable error")
      let rejected = nonErrorCatchTypeMessage(errorType)
      if rejected.len > 0:
        raise webError(loc, rejected)
      inc i
      var catchForms: seq[Value]
      while i < value.body.len and not (value.body[i].isSym("catch") or
                                        value.body[i].isSym("unwind") or
                                        value.body[i].isSym("ensure")):
        catchForms.add value.body[i]
        inc i
      analysis.enterBindingScope()
      var catchBindings = copyBindings(tryBindings)
      catchBindings[WebCatchErrorBindingName] =
        WebBinding(typ: webType(wtkAny))
      let catchBody = analysis.analyzeSequence(catchForms, catchBindings,
                                               expected, loc)
      result.patterns.add errorType
      result.keys.add "catch"
      result.children.add catchBody
      result.typ = unionType(result.typ, catchBody.typ)
    if i < value.body.len and value.body[i].isSym("unwind"):
      inc i
      var unwindForms: seq[Value]
      while i < value.body.len and not (value.body[i].isSym("unwind") or
                                        value.body[i].isSym("ensure") or
                                        value.body[i].isSym("catch")):
        unwindForms.add value.body[i]
        inc i
      result.children.add analysis.analyzeBlock(unwindForms, tryBindings, nil, loc)
      result.keys.add "unwind"
    if i < value.body.len:
      if not value.body[i].isSym("ensure"):
        raise webError(loc,
          "try clauses are ordered catch..., then unwind, then ensure; unexpected " &
          value.body[i].print())
      inc i
      var ensureForms: seq[Value]
      while i < value.body.len:
        if value.body[i].isSym("unwind") or value.body[i].isSym("ensure") or
            value.body[i].isSym("catch"):
          raise webError(loc,
            "try clauses are ordered catch..., then unwind, then ensure; unexpected " &
            value.body[i].print())
        ensureForms.add value.body[i]
        inc i
      result.children.add analysis.analyzeBlock(ensureForms, tryBindings, nil, loc)
      result.keys.add "ensure"
    return
  if name == "yield":
    if analysis.generatorDepth == 0:
      raise webError(loc, "yield requires an explicit ^^generator declaration")
    if value.body.len != 1:
      raise webError(loc, "yield expects one value")
    let yielded = analysis.analyzeExpr(value.body[0], bindings,
      analysis.currentYield)
    return WebExpr(kind: wekYield, typ: webType(wtkNil), loc: loc,
                   children: @[yielded])
  if name == "scope":
    inc analysis.scopeDepth
    var scopeBindings = copyBindings(bindings)
    let body = analysis.analyzeSequence(value.body, scopeBindings,
                                        expected, loc)
    dec analysis.scopeDepth
    return WebExpr(kind: wekScope, typ: body.typ, loc: loc,
                   children: @[body])
  if name == "spawn":
    if analysis.scopeDepth == 0 or value.body.len != 1:
      raise webError(loc, "web spawn expects one expression inside scope")
    let body = analysis.analyzeExpr(value.body[0], bindings)
    return WebExpr(kind: wekSpawn, typ: webType(wtkTask, body.typ), loc: loc,
                   children: @[body])
  if name == "await":
    if value.body.len != 1:
      raise webError(loc, "web await expects one Task")
    let task = analysis.analyzeExpr(value.body[0], bindings)
    if task.typ.kind != wtkTask:
      raise webError(loc, "web await expects Task, got " & typeName(task.typ))
    return WebExpr(kind: wekAwait, typ: task.typ.item, loc: loc,
                   children: @[task])
  if name == "fn" and value.body.len > 0 and value.body[0].kind == vkList:
    # An inline callback. The profile has had `Callback` types since P2 but no
    # way to write one, so every callback had to be a named top-level function
    # — which closes over nothing, and therefore cannot carry the one thing a
    # callback usually needs: the values from the site that registered it.
    #
    # A named `(fn name [...] ...)` is a declaration handled elsewhere; the
    # parameter list in body[0] is what distinguishes the two.
    # An annotation-free callback is admitted only where the expected type
    # already names every parameter and the result — which is exactly how the
    # `=>` pipeline stage arrives, and the only position where there is nothing
    # left for an annotation to say.
    let inferred = value.body.len >= 2 and not value.body[1].isSym(":") and
      expected != nil and expected.kind in {wtkCallback, wtkCallable} and
      value.body[0].listItems.len == expected.params.len
    if not inferred and (value.body.len < 4 or not value.body[1].isSym(":")):
      raise webError(loc,
        "web callback requires annotated parameters, a return type, and a body")
    if webGeneratorMarker(value, loc):
      raise webError(loc,
        "web callback cannot be a generator: name it and use (fn ^^generator name ...)")
    analysis.validateCallableProps(value, loc, "callback")
    var params =
      if inferred: inferredParams(analysis, value.body[0], expected, loc)
      else: parseParams(analysis, value.body[0], loc)
    let returnType =
      if inferred and expected.kind == wtkCallable: webType(wtkAny)
      elif inferred: expected.returnType
      else: analysis.parseAnnotation(value.body[2], loc)
    # Copied, not shared: the body may shadow and rebind freely, and those
    # bindings must not escape into the enclosing scope.
    var inner = copyBindings(bindings)
    analysis.enterBindingScope()
    analysis.analyzeParameterBindings(params, inner)
    let savedReturn = analysis.currentReturn
    let savedGeneratorDepth = analysis.generatorDepth
    analysis.generatorDepth = 0
    analysis.currentReturn = returnType
    var bodyForms: seq[Value]
    for i in (if inferred: 1 else: 3) ..< value.body.len:
      bodyForms.add value.body[i]
    let bodyExpected = if returnType.isStatementType: nil else: returnType
    let body = analysis.analyzeSequence(bodyForms, inner, bodyExpected, loc)
    analysis.currentReturn = savedReturn
    analysis.generatorDepth = savedGeneratorDepth
    if not returnType.isStatementType:
      requireType(analysis, loc, body.typ, returnType, "return of web callback")
    if usesAsyncPrimitive(body):
      # The value's type is `Callback`, which carries no asyncness, so a caller
      # would drop the `await` and hand a Promise to a typed boundary — the
      # same rule `checkFunctionValueRefs` enforces for named functions.
      raise webError(loc,
        "web callback cannot await: Callback types carry no asyncness")
    var callbackType = webType(wtkCallback)
    callbackType.checkedErrors = value.props.hasKey("errors")
    callbackType.errorTypes = analysis.webErrorRow(value, loc)
    for param in params:
      callbackType.params.add param.typ
      callbackType.optionalParams.add param.optional
    callbackType.returnType =
      if inferred and returnType.kind == wtkAny and
          not containsForm(value, "return"):
        body.typ
      else: returnType
    var children = @[body]
    for param in params:
      if param.defaultExpr != nil: children.add param.defaultExpr
    return WebExpr(kind: wekLambda, typ: callbackType, loc: loc,
                   params: params, children: children)
  if name == "do":
    let marker = value.props.getOrDefault("macro_result", FALSE)
    if marker.kind == vkBool and marker.boolVal:
      result = analysis.analyzeBlock(value.body, bindings, expected, loc)
      result.boolValue = macroResultNeedsScope(value)
      return
    return analysis.analyzeSequence(value.body, bindings, expected, loc)
  if name in ["let", "var"]:
    if value.body.len > 0:
      let glued = gluedAnnotationProblem(value.body[0],
        if value.body.len > 1: value.body[1] else: NIL)
      if glued.len > 0: raise webError(loc, glued)
    if value.body.len notin [2, 4]:
      raise webError(loc, "web " & name &
        " expects a pattern, optional type annotation, and value")
    let pattern = value.body[0]
    var declared: WebType = nil
    var initializerIndex = 1
    if value.body.len == 4:
      if not value.body[1].isSym(":"):
        raise webError(loc, "web " & name & " annotation requires `:`")
      declared = analysis.parseAnnotation(value.body[2], loc)
      initializerIndex = 3
    let initializer = analysis.analyzeExpr(value.body[initializerIndex],
                                            bindings, declared)
    let typ = if declared == nil: initializer.typ else: declared
    if pattern.kind == vkSymbol:
      let bindingName = pattern.symVal
      analysis.declareWebBinding(bindings, bindingName, typ, name == "var", loc)
      return WebExpr(kind: wekBind, typ: typ, loc: loc,
        text: emittedBinding(bindingName, bindings[bindingName]), mutable: name == "var",
        children: @[initializer])
    let pins = webBindingNames(bindings)
    bindPattern(analysis, pattern, typ, bindings, name == "var")
    return WebExpr(kind: wekBind, typ: typ, loc: loc,
      mutable: name == "var", children: @[initializer], patterns: @[pattern],
      patternScopes: @[WebPatternScope(bindings: webBindingNames(bindings), pins: pins)])
  if name == "set":
    if value.body.len == 2 and value.body[0].kind == vkNode and
        value.body[0].head.isSym("path"):
      let target = value.body[0]
      if target.body.len < 2: raise webError(loc, "set requires a nonempty Path")
      for i in 1 ..< target.body.len:
        let seg = target.body[i]
        if seg.kind == vkSymbol and (seg.symVal.startsWith("~") or seg.symVal.startsWith("?~")):
          raise webError(loc, "set cannot assign through a message segment")
      let parts = slashParts(target)
      let base = analysis.analyzeExpr(target.body[0], bindings)
      let selector = analysis.analyzeSelector(parts, bindings, loc, fromSlash = true)
      var hint: WebType
      if parts.len == 1 and not needsPathWalk(target, bindings):
        if base.typ.kind == wtkList: hint = base.typ.item
        elif base.typ.kind in {wtkNominal, wtkUnion} and parts[0].kind == vkString:
          hint = analysis.pathFieldType(base.typ, parts[0].strVal)
      let assigned = analysis.analyzeExpr(value.body[1], bindings, hint)
      return WebExpr(kind: wekSetPath, typ: (if expected != nil: expected else: assigned.typ),
                     loc: loc, children: @[base, selector, assigned])
    if value.body.len != 2 or value.body[0].kind != vkSymbol:
      raise webError(loc, "web set expects a bare binding or slash path and value")
    let bindingName = value.body[0].symVal
    if not bindings.hasKey(bindingName):
      raise webError(loc, "set of unresolved web binding: " & bindingName)
    requireWebBinding(bindingName, bindings[bindingName], loc)
    if not bindings[bindingName].mutable:
      raise webError(loc, "cannot set immutable web binding: " & bindingName)
    let assigned = analysis.analyzeExpr(value.body[1], bindings,
                                        bindings[bindingName].typ)
    return WebExpr(kind: wekSet, typ: assigned.typ, loc: loc,
      text: emittedBinding(bindingName, bindings[bindingName]), children: @[assigned])
  if name == "if_present":
    # (if_present name expr body... [else body...]): `expr` once, `name` bound
    # to its present value in the body only, with the value's type minus Nil.
    # The body and the else clause are blocks, as in the VM.
    if value.props.len != 0:
      raise webError(loc, "if_present does not accept props")
    let split = tryDecodeIfPresent(value)
    if not split.valid:
      raise webError(loc, "web if_present " & split.reason)
    let clauses = split.clauses
    let binder = clauses.binder
    if binder.kind != vkSymbol or binder.symVal.len == 0 or
        '/' in binder.symVal or binder.symVal[0] in {'$', '.', '~', '^', '@', ':'} or
        binder.symVal == "_" or binder.symVal.endsWith("?") or
        binder.symVal.endsWith("..."):
      raise webError(loc, "if_present binding must be a plain local name, got " &
        binder.print())
    let tested = analysis.analyzeHeader(clauses.tested, bindings)
    analysis.enterBindingScope()
    var presentBindings = copyBindings(bindings)
    analysis.declareWebBinding(presentBindings, binder.symVal,
      withoutAbsent(tested.typ), true, loc)
    let present = analysis.analyzeSequence(clauses.body, presentBindings, expected, loc)
    let absent =
      if clauses.hasElse:
        analysis.analyzeBlock(clauses.elseBody, bindings, expected, loc)
      else:
        WebExpr(kind: wekNil, typ: webType(wtkNil), loc: loc)
    return WebExpr(kind: wekIfPresent, typ: unionType(present.typ, absent.typ),
      loc: loc, text: presentBindings[binder.symVal].emittedName,
      children: @[tested, present, absent])
  if name == "if_yes":
    raise webError(loc,
      "if_yes was removed; use if, which runs every expression of the " &
      "selected arm")
  if name == "if_not":
    if value.body.len < 2:
      raise webError(loc, "web if_not expects a condition and body")
    let condition = analysis.analyzeHeader(value.body[0], bindings)
    let branch = analysis.analyzeBlock(value.body.toOpenArray(1,
      value.body.high), bindings, expected, loc)
    let nilExpr = WebExpr(kind: wekNil, typ: webType(wtkNil), loc: loc)
    return WebExpr(kind: wekIf, typ: unionType(branch.typ, nilExpr.typ),
      loc: loc, children: @[condition, nilExpr, branch])
  if name == "while":
    if value.body.len < 1:
      raise webError(loc, "web while expects a condition")
    let condition = analysis.analyzeHeader(value.body[0], bindings)
    inc analysis.loopDepth
    let body = analysis.analyzeBlock(value.body.toOpenArray(1, value.body.high),
                                     bindings, nil, loc)
    dec analysis.loopDepth
    return WebExpr(kind: wekWhile, typ: webType(wtkNil), loc: loc,
      children: @[condition, body])
  if name == "loop":
    inc analysis.loopDepth
    let body = analysis.analyzeBlock(value.body, bindings, nil, loc)
    dec analysis.loopDepth
    return WebExpr(kind: wekLoop, typ: webType(wtkNil), loc: loc,
      children: @[body])
  if name == "repeat":
    if value.body.len < 1:
      raise webError(loc, "web repeat expects a count")
    var countIndex = 0
    var indexName = ""
    if value.body.len >= 3 and value.body[0].kind == vkSymbol and
        value.body[1].isSym("in"):
      indexName = value.body[0].symVal
      countIndex = 2
    let count = analysis.analyzeHeader(value.body[countIndex], bindings, webType(wtkInt))
    inc analysis.loopDepth
    var loopBindings = copyBindings(bindings)
    analysis.enterBindingScope()
    if indexName.len > 0:
      analysis.declareWebBinding(loopBindings, indexName, webType(wtkInt), false, loc)
    let bodyStart = countIndex + 1
    var bodyForms: seq[Value]
    for i in bodyStart ..< value.body.len: bodyForms.add value.body[i]
    let body = analysis.analyzeSequence(bodyForms, loopBindings, nil, loc)
    dec analysis.loopDepth
    let loopIndexEmitted = if indexName.len > 0: loopBindings[indexName].emittedName else: ""
    return WebExpr(kind: wekRepeat, typ: webType(wtkNil), loc: loc,
      text: loopIndexEmitted, children: @[count, body])
  if name in ["for", "map_for"]:
    let mapFamily = name == "map_for"
    if value.body.len < 3 or not value.body[1].isSym("in"):
      raise webError(loc, "web " & name & " requires `" & name & " pattern in iterable`")
    let iterable = analysis.analyzeHeader(value.body[2], bindings)
    if mapFamily:
      if iterable.typ.kind notin {wtkPropMap, wtkMap, wtkNil}:
        raise webError(loc, "web map_for expects a Map or nil, got " &
          typeName(iterable.typ))
    elif iterable.typ.kind in {wtkPropMap, wtkMap}:
      raise webError(loc, "web for cannot iterate a Map; use " &
        "(map_for [key value] in …)")
    var itemType: WebType
    case iterable.typ.kind
    of wtkList, wtkStream: itemType = iterable.typ.item
    of wtkPropMap:
      itemType = webType(wtkList, webType(wtkAny))
    of wtkMap:
      itemType = webType(wtkList, webType(wtkAny))
    of wtkRange: itemType = webType(wtkInt)
    of wtkStr: itemType = webType(wtkStr)
    of wtkNil: itemType = webType(wtkAny)
    else: raise webError(loc, "web " & name & " cannot iterate " & typeName(iterable.typ))
    inc analysis.loopDepth
    var loopBindings = copyBindings(bindings)
    analysis.enterBindingScope()
    var patternBindings = initTable[string, WebBinding]()
    let pattern = value.body[0]
    var pairParts: seq[Value]
    if pattern.kind == vkList:
      for part in pattern.listItems:
        if not part.isSym(","): pairParts.add part
    if iterable.typ.kind in {wtkPropMap, wtkMap} and pairParts.len == 2 and
        not (pairParts[1].kind == vkSymbol and
             pairParts[1].symVal.endsWith("...")) and
        not (pairParts[1].kind == vkNode and pairParts[1].head.isSym("...")):
      let keyType = if iterable.typ.kind == wtkPropMap: webType(wtkStr)
                    else: iterable.typ.params[0]
      let valueType = if iterable.typ.kind == wtkPropMap: webType(wtkAny)
                      else: iterable.typ.params[1]
      bindPattern(analysis, pairParts[0], keyType, patternBindings)
      bindPattern(analysis, pairParts[1], valueType, patternBindings)
    else:
      bindPattern(analysis, pattern, itemType, patternBindings)
    for name, binding in patternBindings:
      loopBindings[name] = binding
    var bodyForms: seq[Value]
    for i in 3 ..< value.body.len: bodyForms.add value.body[i]
    let body = analysis.analyzeSequence(bodyForms, loopBindings, nil, loc)
    dec analysis.loopDepth
    return WebExpr(kind: wekFor, typ: webType(wtkNil), loc: loc,
      boolValue: mapFamily,
      text: if value.body[0].kind == vkSymbol and not value.body[0].isSym("_"):
              emittedBinding(value.body[0].symVal, patternBindings[value.body[0].symVal])
            else: "",
      patterns: @[value.body[0]], children: @[iterable, body],
      patternScopes: @[WebPatternScope(bindings: webBindingNames(patternBindings),
        pins: webBindingNames(bindings))])
  if name in ["break", "continue"]:
    if value.body.len != 0:
      raise webError(loc, "web " & name & " expects no arguments")
    if analysis.loopDepth == 0:
      raise webError(loc, name & " is only valid inside a web loop")
    return WebExpr(kind: if name == "break": wekBreak else: wekContinue,
      typ: webType(wtkNever), loc: loc)
  if name == "match":
    var requireExhaustive = true
    for key, prop in value.props:
      if key != "exhaustive":
        raise webError(loc, "web match only accepts ^exhaustive")
      if prop.kind != vkBool:
        raise webError(loc, "web match ^exhaustive requires a literal Bool")
      requireExhaustive = prop.boolVal
    let split = tryDecodeMatch(value)
    if not split.valid:
      raise webError(loc, "web match " & split.reason)
    let clauses = split.clauses
    let matched = analysis.analyzeHeader(clauses.value, bindings)
    result = WebExpr(kind: wekMatch, loc: loc, children: @[matched])
    var resultType: WebType = nil
    var hasCatchAll = false
    var enumCoverage: WebEnumMatchCoverage
    for arm in clauses.arms:
      var armBindings = copyBindings(bindings)
      analysis.enterBindingScope()
      if isIrrefutableWebPattern(arm.header):
        hasCatchAll = true
      else:
        analysis.analyzeWebEnumMatchPattern(arm.header, bindings, enumCoverage)
      result.patterns.add analysis.normalizeWebPattern(arm.header)
      result.keys.add "when"
      bindPattern(analysis, arm.header, matched.typ, armBindings)
      let analyzed = analysis.analyzeSequence(arm.body, armBindings,
                                               expected, loc)
      result.patternScopes.add WebPatternScope(bindings: webBindingNames(armBindings),
        pins: webBindingNames(bindings))
      result.children.add analyzed
      resultType = if resultType == nil: analyzed.typ
                   else: unionType(resultType, analyzed.typ)
    if clauses.hasElse:
      result.patterns.add Value()
      result.keys.add "else"
      let analyzed = analysis.analyzeBlock(clauses.elseBody, bindings, expected, loc)
      result.patternScopes.add nil
      result.children.add analyzed
      resultType = if resultType == nil: analyzed.typ
                   else: unionType(resultType, analyzed.typ)
    if requireExhaustive and not clauses.hasElse and not hasCatchAll:
      let check = analysis.webEnumExhaustiveness(matched.typ, enumCoverage)
      if not check.exhaustive:
        if check.missing.len > 0:
          raise webError(loc,
            "web match is not exhaustive; missing " & check.missing &
            "; add them, else, a binding arm, or ^!exhaustive")
        raise webError(loc,
          "web match is not exhaustive; add else, a binding arm, or ^!exhaustive")
    result.typ = if resultType == nil: webType(wtkNever) else: resultType
    return
  if name == "return":
    if value.body.len > 1:
      raise webError(loc, "web return expects zero or one value")
    if analysis.generatorDepth > 0:
      if value.body.len == 1 and value.body[0].kind != vkNil:
        raise webError(loc, "generator return takes no value")
      return WebExpr(kind: wekReturn, typ: webType(wtkNever), loc: loc,
        children: @[analysis.analyzeExpr(NIL, bindings)])
    # Same rule as the VM compiler: under a `Nil` signature the frame
    # yields the declared unit, so a returned value could only be discarded.
    if analysis.currentReturn != nil and
        analysis.currentReturn.isStatementType and value.body.len == 1 and
        value.body[0].kind notin {vkNil}:
      raise webError(loc,
        "return in a Nil function takes no value; " &
        "use (return) or (return nil)")
    let returned = if value.body.len == 0:
      WebExpr(kind: wekNil, typ: webType(wtkNil), loc: loc)
    else: analysis.analyzeExpr(value.body[0], bindings, analysis.currentReturn)
    if analysis.currentReturn != nil and
        not analysis.currentReturn.isStatementType:
      requireType(analysis, loc, returned.typ, analysis.currentReturn,
        "web return")
    return WebExpr(kind: wekReturn, typ: webType(wtkNever), loc: loc,
      children: @[returned])
  if name == "if":
    let split = tryDecodeIf(value)
    if not split.valid:
      raise webError(loc, "web if " & split.reason)
    let clauses = split.clauses
    let nilExpr = WebExpr(kind: wekNil, typ: webType(wtkNil), loc: loc)
    let condition = analysis.analyzeHeader(clauses.condition, bindings)
    if clauses.arms.len == 0:
      if not clauses.hasElse:
        # `(if cond)` only evaluates the condition and yields nil.
        return WebExpr(kind: wekIf, typ: webType(wtkNil), loc: loc,
                       children: @[condition, nilExpr, nilExpr])
      let absent = analysis.analyzeBlock(clauses.elseBody, bindings, expected, loc)
      return WebExpr(kind: wekIf, typ: unionType(nilExpr.typ, absent.typ),
                     loc: loc, children: @[condition, nilExpr, absent])
    var no = nilExpr
    if clauses.hasElse:
      no = analysis.analyzeBlock(clauses.elseBody, bindings, expected, loc)
    for i in countdown(clauses.arms.high, 0):
      let arm = clauses.arms[i]
      let armCondition =
        if i == 0: condition
        else: analysis.analyzeHeader(arm.header, bindings)
      let yes = analysis.analyzeBlock(arm.body, bindings, expected, loc)
      no = WebExpr(kind: wekIf, typ: unionType(yes.typ, no.typ), loc: loc,
                   children: @[armCondition, yes, no])
    return no
  if name in ["!", "&&", "||", "??"]:
    if name == "!":
      if value.body.len != 1:
        raise webError(loc, "web ! expects one operand")
      return WebExpr(kind: wekNot, typ: webType(wtkBool), loc: loc,
        children: @[analysis.analyzeExpr(value.body[0], bindings)])
    if value.body.len == 0:
      if name == "&&":
        return WebExpr(kind: wekBool, typ: webType(wtkBool), loc: loc,
                       boolValue: true)
      return WebExpr(kind: wekNil, typ: webType(wtkNil), loc: loc)
    let kind = case name
      of "&&": wekAnd
      of "||": wekOr
      else: wekCoalesce
    result = analysis.analyzeExpr(value.body[0], bindings)
    for i in 1 ..< value.body.len:
      var rightBindings = copyBindings(bindings)
      let right = analysis.analyzeExpr(value.body[i], rightBindings)
      for name, binding in rightBindings:
        if not bindings.hasKey(name):
          bindings[name] = binding
          bindings[name].branchOnly = true
      let joined = if kind == wekCoalesce:
                     unionType(withoutAbsent(result.typ), right.typ)
                   else: unionType(result.typ, right.typ)
      result = WebExpr(kind: kind, typ: joined,
        loc: loc, children: @[result, right])
    if expected != nil and not accepts(analysis, expected, result.typ):
      raise webError(loc, "web " & name & " operands do not join into " &
        typeName(expected))
    return
  # The closed operator set of design §7.4. `//` is the truncated remainder,
  # not integer division: `%` is the unquote prefix and `mod` names the module
  # form, so `%` never denotes arithmetic and is deliberately absent here.
  if name in ["+", "-", "*", "/", "//", "<", "<=", ">", ">=",
              "==", "!=", "same?"]:
    if value.body.len != 2:
      raise webError(loc, "web operator '" & name & "' expects two operands")
    let left = analysis.analyzeExpr(value.body[0], bindings)
    let right = analysis.analyzeExpr(value.body[1], bindings,
      if left.typ.kind == wtkCallable: nil else: left.typ)
    if name in ["==", "!=", "same?"] and
        ((left.typ.kind == wtkCallback and left.typ.name == "Path") or
         (right.typ.kind == wtkCallback and right.typ.name == "Path")):
      raise webError(loc,
        "web Path equality and identity are unavailable in this profile")
    if not sameType(left.typ, right.typ):
      raise webError(loc, "web operator '" & name & "' requires identical types")
    if name in ["+", "-", "*", "/", "//", "<", "<=", ">", ">="] and
        left.typ.kind notin {wtkInt, wtkF64}:
      raise webError(loc, "web operator '" & name & "' requires Int or F64")
    let resultType =
      if name in ["<", "<=", ">", ">=", "==", "!=", "same?"]:
        webType(wtkBool)
      else: left.typ
    return WebExpr(kind: wekBinary, typ: resultType, loc: loc, text: name,
                   children: @[left, right])
  if analysis.aliases.hasKey(name):
    raise webError(loc, "type alias '" & name & "' is not constructible")
  if analysis.typeDecls.hasKey(name):
    let declaration = analysis.typeDecls[name]
    result = WebExpr(kind: wekNew,
      typ: WebType(kind: wtkNominal, name: name), loc: loc,
      text: declaration.emittedName, immutable: value.nodeImmutable)
    var seen = initHashSet[string]()
    for key, fieldValue in value.props:
      var fieldType: WebType
      for field in analysis.analysisFields(declaration):
        if field.sourceName == key: fieldType = field.typ
      if fieldType == nil:
        raise webError(loc, "unknown field ^" & key & " for web type " & name)
      seen.incl key
      result.keys.add key
      result.children.add analysis.analyzeExpr(fieldValue, bindings, fieldType)
      inc result.propCount
    for field in analysis.analysisFields(declaration):
      if not field.optional and field.sourceName notin seen:
        raise webError(loc, "missing required field ^" & field.sourceName &
          " for web type " & name)
    let bodySchema = analysis.analysisBodySchema(declaration)
    if value.body.len < bodySchema.fixed.len or
        (bodySchema.rest == nil and value.body.len > bodySchema.fixed.len):
      raise webError(loc, "web type " & name & " body expects " &
        $bodySchema.fixed.len &
        (if bodySchema.rest == nil: " value(s)" else: " or more values"))
    for i, bodyValue in value.body:
      let bodyType = if i < bodySchema.fixed.len: bodySchema.fixed[i]
                     else: bodySchema.rest
      result.children.add analysis.analyzeExpr(bodyValue, bindings, bodyType)
    return
  var signature: WebFunctionSig
  var resolvedName = name
  if not analysis.signatures.hasKey(resolvedName) and
      analysis.currentNamespace.len > 0:
    let qualified = (analysis.currentNamespace & @[name]).join("/")
    if analysis.signatures.hasKey(qualified): resolvedName = qualified
  if bindings.hasKey(name) and bindings[name].typ.kind == wtkCallback:
    signature = WebFunctionSig(params: bindings[name].typ.params,
      returnType: bindings[name].typ.returnType,
      callName: emittedBinding(name, bindings[name]),
      valueName: emittedBinding(name, bindings[name]))
    if bindings[name].typ.optionalParams.anyIt(it):
      for i, typ in bindings[name].typ.params:
        signature.namedParams.add WebParam(typ: typ, optional: bindings[name].typ.optionalParams[i])
  elif not bindings.hasKey(name) and analysis.signatures.hasKey(resolvedName):
    signature = analysis.signatures[resolvedName]
  else:
    raise webError(loc, "call to unknown or unsupported web function: " & name)
  result = analysis.analyzeKnownCall(value, bindings, expected, resolvedName,
                                     signature, loc)

proc analyzePipeline(analysis: WebAnalysis, value: Value,
                     bindings: var Table[string, WebBinding],
                     expected: WebType): WebExpr =
  var local = copyBindings(bindings)
  var forms: seq[Value]
  proc freshTemp(): string =
    while true:
      inc analysis.nextPipelineTemp
      result = "__gene_pipeline_web_" & $analysis.nextPipelineTemp
      if not local.hasKey(result) and
          not analysis.signatures.hasKey(result) and
          not analysis.constants.hasKey(result):
        return

  var tempName = freshTemp()
  forms.add newNode(newSym("let"),
    body = @[newSym(tempName), value.pipelineInitial])
  for i, sourceStage in value.pipelineStages:
    var stage = sourceStage
    if stage.slot.kind != pskHead and stage.head.kind == vkSymbol and
        stage.head.symVal.isDotMessageDescriptor:
      raise webError(stage.sourceLoc,
        "leading '" & stage.head.symVal & "' in a pipeline stage has no " &
        "receiver; use a head slot: (a -> _ " & stage.head.symVal & ")")
    if stage.slot.kind != pskHead and stage.head.kind == vkSymbol and
        (stage.head.symVal in CoreSpecialFormNames or
         stage.head.symVal.endsWith("!")):
      raise webError(stage.sourceLoc,
        "pipeline stages must be eager calls or dot sends; syntax head '" &
        stage.head.symVal & "' has no pipeline evaluation contract")
    var expr: Value
    case stage.kind
    of pstCall:
      expr = materializePipelineStage(stage, newSym(tempName),
                                      value.pipelineImmutable)
    of pstIterate:
      # An `=>` stage evaluates its callee and arguments once, so each one
      # becomes its own `let` ahead of the callback the emitter inlines.
      let hoist = hoistIterateStage(stage, freshTemp,
        proc(head: Value): bool =
          # Declared web functions and compiler arithmetic heads cannot be
          # rebound. Keeping those heads preserves their static signatures;
          # actual callback bindings and every fixed argument are captured.
          (head.kind == vkNode and head.head.isSym("msg")) or
          (head.kind == vkNode and head.head.isSym("fn") and
             stage.body.len == 0 and stage.props.len == 0) or
          (head.kind == vkSymbol and not local.hasKey(head.symVal) and
            (analysis.signatures.hasKey(head.symVal) or
             head.symVal in ["+", "-", "*", "/", "%", "==", "!=", "<",
                            "<=", ">", ">="])))
      for (name, hoistedValue) in hoist.hoisted:
        forms.add newNode(newSym("let"), body = @[newSym(name), hoistedValue])
      stage = hoist.stage
      expr = materializeIterateStage(stage, newSym(tempName), freshTemp(),
                                     value.pipelineImmutable)
    if i == value.pipelineStages.high:
      forms.add expr
    else:
      let nextName = freshTemp()
      forms.add newNode(newSym("let"),
        body = @[newSym(nextName), expr])
      tempName = nextName
  analysis.analyzeSequence(forms, local, expected, analysis.locFor(value))

proc analyzeExpr(analysis: WebAnalysis, value: Value,
                 bindings: var Table[string, WebBinding],
                 expected: WebType = nil): WebExpr =
  let loc = analysis.locFor(value)
  if loc.hasSourceLoc:
    analysis.currentLoc = loc
  case value.kind
  of vkNil:
    result = WebExpr(kind: wekNil, typ: webType(wtkNil), loc: loc)
  of vkBool:
    result = WebExpr(kind: wekBool, typ: webType(wtkBool), loc: loc,
                     boolValue: value.boolVal)
  of vkString:
    result = WebExpr(kind: wekStr, typ: webType(wtkStr), loc: loc,
                     text: value.strVal)
  of vkRegex:
    result = pathOp("regex", loc)
    result.keys = @[value.regexPattern, value.regexFlags]
  of vkFloat:
    result = WebExpr(kind: wekF64, typ: webType(wtkF64), loc: loc,
                     text: $value.floatVal)
  of vkInt:
    result = WebExpr(kind: wekInt, typ: webType(wtkInt), loc: loc,
                     text: value.intToString)
  of vkSymbol:
    if '/' in value.symVal and not bindings.hasKey(value.symVal):
      let parts = value.symVal.split('/')
      if parts.len > 1 and bindings.hasKey(parts[0]):
        # Reuse the reader's message/index markers. Splitting into raw symbols
        # turns `text/.trim` into a lookup for a field literally named .trim.
        return analysis.analyzeExpr(desugarPath(value.symVal),
                                    bindings, expected)

    if not bindings.hasKey(value.symVal) and analysis.pathToolName(value) in webPathMarkers:
      return pathOp("marker:" & analysis.pathToolName(value), loc)
    if bindings.hasKey(value.symVal):
      requireWebBinding(value.symVal, bindings[value.symVal], loc)
      result = WebExpr(kind: wekBinding, typ: bindings[value.symVal].typ, loc: loc,
                       text: emittedBinding(value.symVal, bindings[value.symVal]))
    elif analysis.signatures.hasKey(value.symVal):
      let signature = analysis.signatures[value.symVal]
      # A `Callback` type is positional and has nowhere to put a name, so a
      # function taken as a value would be invoked positionally through it —
      # which is precisely the call the VM refuses ("expects 0..0 argument(s),
      # got 1"). Reaching the callee by name is the only way to supply a named
      # argument, so a reference that leaves the name behind is rejected here.
      if signature.namedParams.anyIt(it.named and not it.optional) and
          (expected == nil or expected.kind != wtkCallable):
        raise webError(loc, "web function '" & value.symVal &
          "' declares named parameters and cannot be used as a value; " &
          "a Callback type is positional")
      # A callback type carries no asyncness, so a caller invoking it through
      # the binding would drop the `await` and hand a Promise to a typed
      # boundary. Whether this callee is async is only known after propagation,
      # so record the reference and check it there.
      analysis.functionValueRefs.add WebFunctionValueRef(name: value.symVal,
                                                         loc: loc)
      result = WebExpr(kind: wekBinding,
        typ: callbackType(signature),
        loc: loc, text: signature.valueName)
    elif analysis.namespaceValues.hasKey(value.symVal):
      let binding = analysis.namespaceValues[value.symVal]
      result = WebExpr(kind: wekBinding, typ: binding.typ, loc: loc,
                       text: binding.emittedName)
    elif analysis.constants.hasKey(value.symVal):
      let constant = analysis.constants[value.symVal]
      result = WebExpr(kind: wekBinding, typ: constant.typ, loc: loc,
                       text: constant.emittedName)
    elif expected != nil and expected.kind == wtkCallable and
        analysis.typeDecls.hasKey(value.symVal):
      result = WebExpr(kind: wekBinding, typ: webType(wtkAny), loc: loc,
        text: analysis.typeDecls[value.symVal].emittedName)
    elif expected != nil and expected.kind == wtkCallable and
        value.symVal in ["+", "-", "*", "/", "//", "<", "<=", ">", ">=", "==", "!="]:
      if expected.name == "bare" or expected.restType != nil or
          expected.namedKeys.len > 0:
        raise webError(loc, "web native callable value requires a fixed positional Callable signature")
      var inner = copyBindings(bindings)
      var arguments: seq[Value]
      var params: seq[WebParam]
      for i, typ in expected.params:
        let name = "$callable_arg_" & $i
        inner[name] = WebBinding(typ: typ)
        arguments.add newSym(name)
        params.add WebParam(sourceName: name, emittedName: mangleWebName(name), typ: typ)
      let body = analysis.analyzeCall(newNode(value, body = arguments), inner, nil)
      result = WebExpr(kind: wekLambda,
        typ: WebType(kind: wtkCallback, params: expected.params, returnType: body.typ),
        loc: loc, params: params, children: @[body])
    else:
      raise webError(loc, "unresolved web binding: " & value.symVal)
  of vkList:
    var itemType = if expected != nil and expected.kind == wtkList:
                     expected.item else: nil
    result = WebExpr(kind: wekList, loc: loc,
                     immutable: value.listImmutable)
    for item in value.listItems:
      let analyzed = analysis.analyzeExpr(item, bindings, itemType)
      if itemType == nil: itemType = analyzed.typ
      requireType(analysis, loc, analyzed.typ, itemType, "list item")
      result.children.add analyzed
    if itemType == nil:
      raise webError(loc, "empty web list requires an expected (List T) type")
    result.typ = webType(wtkList, itemType)
  of vkMap:
    result = WebExpr(kind: wekPropMap, typ: webType(wtkPropMap), loc: loc,
                     immutable: value.mapImmutable)
    for key, item in value.mapEntries:
      result.keys.add key
      result.children.add analysis.analyzeExpr(item, bindings)
  of vkHashMap:
    var keyType, valueType: WebType
    if expected != nil and expected.kind == wtkMap:
      keyType = expected.params[0]
      valueType = expected.params[1]
    result = WebExpr(kind: wekMap, loc: loc)
    for entry in value.hashMapEntries:
      let key = analysis.analyzeExpr(entry.key, bindings, keyType)
      let acceptedValue =
        if valueType == nil: nil
        else: WebType(kind: wtkUnion,
          members: @[valueType, webType(wtkNil)])
      let item = analysis.analyzeExpr(entry.val, bindings, acceptedValue)
      if keyType == nil: keyType = key.typ
      if valueType == nil and item.typ.kind != wtkNil: valueType = item.typ
      requireType(analysis, loc, key.typ, keyType, "map key")
      if valueType != nil:
        requireType(analysis, loc, item.typ,
          WebType(kind: wtkUnion, members: @[valueType, webType(wtkNil)]),
          "map value")
      result.children.add key
      result.children.add item
    if keyType == nil or valueType == nil:
      if expected == nil or expected.kind != wtkMap:
        raise webError(loc, "empty web Map requires an expected (Map K V) type")
      keyType = expected.params[0]
      valueType = expected.params[1]
    result.typ = WebType(kind: wtkMap, params: @[keyType, valueType])
  of vkNode:
    result = analysis.analyzeCall(value, bindings, expected)
  of vkPipeline:
    if value.pipelineIsFunction:
      inc analysis.nextPipelineTemp
      let name = "\x00gene_pipeline_parameter_" & $analysis.nextPipelineTemp
      result = analysis.analyzeCall(pipelineFunctionForm(value, name),
                                    bindings, expected)
    else:
      result = analysis.analyzePipeline(value, bindings, expected)
  else:
    raise webError(loc, $value.kind & " is outside the web profile")
  if expected != nil:
    if expected.kind == wtkCallable:
      result = WebExpr(kind: wekCheck, typ: expected, loc: loc, children: @[result])
    elif hasBoundSelf(expected) or
        (result.typ.kind == wtkAny and expected.kind != wtkAny):
      result = WebExpr(kind: wekCheck, typ: expected, loc: loc,
        children: @[result])
    requireType(analysis, loc, result.typ, expected, "web expression")

proc awaitsAtRuntime(expr: WebExpr): bool =
  ## Every construct the emitter lowers with a JS `await`: the enclosing
  ## function has to be `async` or the emitted module does not parse. A call is
  ## included when its callee is async, which is what makes asyncness a property
  ## of the call graph rather than of one body. Only meaningful once
  ## `resolveAsync` has settled every call site.
  if expr == nil: return false
  if expr.kind in {wekAwait, wekScope}: return true
  if expr.kind in {wekCall, wekCallableCall} and expr.boolValue: return true
  for child in expr.children:
    if awaitsAtRuntime(child): return true

proc usesAsyncPrimitive(expr: WebExpr): bool =
  ## The two forms that make a function async on their own. `spawn` is not one:
  ## it is only legal inside a `scope`, which already is.
  if expr == nil: return false
  if expr.kind in {wekAwait, wekScope}: return true
  for child in expr.children:
    if usesAsyncPrimitive(child): return true

proc checkFunctionValueRefs(analysis: WebAnalysis) =
  # Forward callees' asyncness is settled now. Defaults run inside the same
  # synchronous callable as its body and cannot introduce an implicit await.
  for defaultExpr in analysis.synchronousDefaults:
    if awaitsAtRuntime(defaultExpr):
      raise webError(defaultExpr.loc,
        "web async parameter defaults are limited to top-level functions")
  analysis.synchronousDefaults.setLen(0)
  for reference in analysis.functionValueRefs:
    if analysis.signatures.hasKey(reference.name) and
        analysis.signatures[reference.name].async:
      raise webError(reference.loc, "web async function '" & reference.name &
        "' cannot be used as a callback value: callback types are synchronous")
  analysis.functionValueRefs.setLen(0)

proc resolveAsync(analysis: WebAnalysis, functions: openArray[WebFunction]) =
  ## Asyncness is a property of the call graph: the emitter writes `await` at a
  ## call site because the *callee* is async, so the caller must be async too,
  ## transitively and across module boundaries.
  ##
  ## One reverse-edge worklist pass over the edges recorded during analysis
  ## settles this in O(functions + call sites). Re-analyzing every body until the
  ## flags converge costs a full analysis pass per link in the longest caller
  ## chain, which is quadratic on a chain of mutually calling functions.
  var callers = initTable[string, seq[string]]()
  for site in analysis.callSites:
    if site.caller.len == 0: continue # a method body cannot become async
    callers.mgetOrPut(site.callee, @[]).add site.caller
  var asyncNames = initHashSet[string]()
  var pending: seq[string]
  proc mark(name: string) =
    if name.len == 0 or name in asyncNames: return
    asyncNames.incl name
    pending.add name
  # An imported signature already carries its own module's resolved asyncness,
  # which is what carries the property across the module graph.
  for name, signature in analysis.signatures:
    if signature.async: mark(name)
  for fn in functions:
    if usesAsyncPrimitive(fn.body): mark(fn.sourceName)
    for param in fn.params:
      if param.defaultExpr != nil and usesAsyncPrimitive(param.defaultExpr):
        mark(fn.sourceName)
  while pending.len > 0:
    let callee = pending.pop()
    if not callers.hasKey(callee): continue
    for caller in callers[callee]: mark(caller)
  for fn in functions:
    if fn.sourceName notin asyncNames: continue
    fn.async = true
    var signature = analysis.signatures[fn.sourceName]
    signature.async = true
    analysis.signatures[fn.sourceName] = signature
    if fn.generator:
      raise webError(fn.loc, "web generator '" & fn.sourceName &
        "' cannot be async: GeneStream wraps a synchronous iterator")
  # Each call site recorded whatever the callee's flag was mid-pass; rewrite them
  # all from the settled signatures.
  for site in analysis.callSites:
    site.expr.boolValue = analysis.signatures[site.callee].async
  analysis.callSites.setLen(0)
  analysis.checkFunctionValueRefs()

proc rejectAsyncBody(body: WebExpr, loc: SourceLoc, label: string) =
  ## Only top-level functions carry an `async` flag through to emission — a
  ## method or constructor has nowhere to put one, and a send has nowhere to put
  ## the matching `await`. Reject instead of emitting an `await` in a plain
  ## method body.
  if awaitsAtRuntime(body):
    raise webError(loc, "web async is limited to top-level functions: " &
      label & " cannot use scope/await or call an async function")

proc analyzeWebUnitWithImports(unit: SourceUnit, sourcePath: string,
                               imported: Table[string, WebFunctionSig],
                               importedTypes: Table[string, WebTypeDecl],
                               importedEnums: Table[string, WebEnumDecl],
                               importedProtocols: Table[string, WebProtocolDecl],
                               importedMacros: Table[string,
                                 Table[string, MacroDef]],
                               macroExports: var Table[string, MacroDef],
                               embedded = false,
                               hostModule = false,
    importedConstants: Table[string, WebConstant] =
      initTable[string, WebConstant](),
    importedAliases: Table[string, WebType] = initTable[string, WebType]()): WebModule =
  var frontEnd: ExpandedSourceUnit
  try:
    # The web graph has no package identity. A module's file name is what its
    # artifacts are named by, and is the same in every checkout.
    frontEnd = expandSourceUnitMacros(unit, importedMacros,
      gensymModule = "web::" & splitFile(sourcePath).name)
  except GeneError as error:
    # Every expansion failure, a macro's Panic included, is a profile
    # diagnostic; the loader reports it as a CompileError.
    let failure = newException(WebProfileError, error.msg)
    failure.causeType = error.causeType
    failure.causeMessage = error.causeMessage
    raise failure
  macroExports = frontEnd.macroExports
  var analysis = WebAnalysis(
    unit: frontEnd.expanded,
    hostModule: hostModule,
    signatures: imported,
    constants: importedConstants, aliases: importedAliases,
    typeDecls: importedTypes,
    enumDecls: importedEnums,
    protocolDecls: importedProtocols,
    errorTypes: initHashSet[string](),
    protocolImplTargets: initHashSet[string]())
  for name, declaration in importedTypes:
    if declaration.implementsError:
      analysis.errorTypes.incl name
    if declaration.faultBranch:
      analysis.faultTypes.incl name
    for protocolName in declaration.implementedProtocols:
      analysis.protocolImplTargets.incl(protocolName & "\x1f" & name)
  let errorDeclaration = parseWebProtocolDecl(analysis,
    read("(protocol Error (message message [] : Str ^errors [] (?? self/_msg \"\")))"),
    SourceLoc(sourceName: "<builtin Error>", line: 1, col: 1))
  errorDeclaration.identity = "gene.Error"
  for message in errorDeclaration.messages:
    message.identity = "gene.Error\x1fmessage"
    message.ownerIdentity = "gene.Error"
    message.symbolName = "$gene_error_message"
    message.defaultFactory = "$gene_error_message_default"
  analysis.protocolDecls["Error"] = errorDeclaration
  for name in ["Throwable", "TypeFault", "ContractViolation", "Panic", "HostFault",
               "HostError"]:
    analysis.errorTypes.incl name
  for name in ["TypeFault", "ContractViolation", "Panic", "HostFault"]:
    analysis.faultTypes.incl name
  # The constructible built-ins: `(Error ^_msg "x")`, `(RuntimeFault ...)`,
  # and the rest of WebBuiltinErrors, plus the host wrappers.
  let builtinLoc = SourceLoc(sourceName: "<builtin errors>", line: 1, col: 1)
  proc builtinDecl(name, js, parent: string, fault: bool, fields: string): WebTypeDecl =
    result = WebTypeDecl(sourceName: name, emittedName: js, loc: builtinLoc,
      originId: "builtin:" & name, implementsError: true, faultBranch: fault,
      parentName: parent)
    if parent.len == 0:
      result.fields.add WebField(sourceName: "_msg", emittedName: "_msg",
        typ: parseWebType(newSym("Str?"), builtinLoc), optional: true)
      result.fields.add WebField(sourceName: "_cause", emittedName: "_cause",
        typ: parseWebType(newSym("Throwable?"), builtinLoc), optional: true)
    if fields.len > 0:
      for key, annotation in read(fields).mapEntries:
        let typ = parseWebType(annotation, builtinLoc)
        result.fields.add WebField(sourceName: key, emittedName: mangleWebName(key),
          typ: typ, optional: typeAllowsNil(typ))
  for entry in WebBuiltinErrors:
    analysis.errorTypes.incl entry.name
    if entry.fault: analysis.faultTypes.incl entry.name
    analysis.typeDecls[entry.name] =
      builtinDecl(entry.name, entry.js, entry.parent, entry.fault, entry.fields)
  analysis.typeDecls["HostError"] =
    builtinDecl("HostError", "$gene_host_error", "Error", false, "{^value Any}")
  analysis.typeDecls["HostFault"] =
    builtinDecl("HostFault", "$gene_host_fault", "Fault", true, "{^value Any}")
  for name in ["TypeFault", "ContractViolation"]:
    let declaration = WebTypeDecl(sourceName: name,
      emittedName: if name == "TypeFault": "$gene_type_fault" else: "$gene_contract_type",
      originId: "builtin:" & name, implementsError: true, faultBranch: true)
    declaration.fields.add WebField(sourceName: "_msg", emittedName: "_msg",
      typ: parseWebType(newSym("Str?"), SourceLoc()), optional: true)
    declaration.fields.add WebField(sourceName: "where", emittedName: "where", typ: webType(wtkStr))
    for field in ["expected", "actual"]:
      declaration.fields.add WebField(sourceName: field, emittedName: field,
        typ: if name == "TypeFault": webType(wtkStr) else: webType(wtkAny))
    declaration.fields.add WebField(sourceName: "_cause", emittedName: "_cause",
      typ: parseWebType(newSym("Throwable?"), SourceLoc()), optional: true)
    analysis.typeDecls[name] = declaration
  analysis.protocolDecls["Callable"] = WebProtocolDecl(
    sourceName: "Callable", emittedName: "Callable",
    messages: @[WebProtocolMessage(sourceName: "apply",
      symbolName: "$gene_callable_apply",
      params: @[WebParam(sourceName: "call", emittedName: "call",
        typ: WebType(kind: wtkNominal, name: "Call"))], returnType: webType(wtkAny))])
  if analysis.unit.forms.len == 0:
    raise webError(SourceLoc(sourceName: sourcePath, line: 1, col: 1),
      "web build requires a module")
  let moduleForm = analysis.unit.forms[0]
  let moduleLoc = analysis.locFor(moduleForm,
                                  analysis.unit.formLocs[0])
  if moduleForm.kind != vkNode or not moduleForm.head.isSym("mod") or
      moduleForm.body.len != 1 or moduleForm.body[0].kind != vkSymbol:
    raise webError(moduleLoc, "web build requires `(mod name ^profile web)`")
  if hostModule:
    # An embedded standard-library module is written once for both backends.
    # Its header names the module and documents it with `@doc`, but `^profile
    # web` would be a lie: the VM runs the same source.
    rejectUnknownProps(moduleForm, moduleLoc, "mod",
                       ["profile", "errors_mode"])
  else:
    if not moduleForm.props.hasKey("profile") or
        not moduleForm.props["profile"].isSym("web"):
      raise webError(moduleLoc, "web module requires `^profile web`")
    rejectUnknownProps(moduleForm, moduleLoc, "mod",
                       ["profile", "errors_mode"])
  if moduleForm.props.hasKey("errors_mode") and not moduleForm.props["errors_mode"].isSym("dynamic"):
    raise webError(moduleLoc,
      "web backend does not yet support warning/strict error analysis; use the native VM")
  result = WebModule(name: moduleForm.body[0].symVal,
                     sourcePath: sourcePath, embedded: embedded,
                     hostModule: hostModule, loc: moduleLoc)
  # Imported constants are emitted as local `const`s: the value is a literal,
  # so copying it is exact and avoids a cross-module read the profile has no
  # initialization order for.
  for name, constant in importedConstants:
    result.constants.add constant
  var aliasNames: seq[string]
  for i in 1 ..< analysis.unit.forms.len:
    let form = analysis.unit.forms[i]
    if form.kind == vkNode and form.head.isSym("alias"):
      let loc = analysis.locFor(form, analysis.unit.formLocs[i])
      if form.body.len != 2 or form.body[0].kind != vkSymbol:
        raise webError(loc, "alias requires a name and one type expression")
      rejectUnknownProps(form, loc, "alias", [])
      let name = form.body[0].symVal
      if name == "Self" or analysis.aliases.hasKey(name) or analysis.typeDecls.hasKey(name):
        raise webError(loc, "duplicate or reserved type alias: " & name)
      analysis.aliases[name] = parseWebType(form.body[1], loc)
      aliasNames.add name
  for name in aliasNames:
    result.aliases[name] = analysis.aliases[name]
  # Declaration names and schemas are collected before executable bodies so
  # annotations, construction, recursion, and sends resolve independent of
  # source order.
  for i in 1 ..< analysis.unit.forms.len:
    let form = analysis.unit.forms[i]
    let loc = analysis.locFor(form, analysis.unit.formLocs[i])
    if form.kind != vkNode or form.head.kind != vkSymbol: continue
    if form.head.symVal == "type":
      let declaration = parseWebTypeDecl(analysis, form, loc)
      if analysis.typeDecls.hasKey(declaration.sourceName):
        raise webError(loc, "duplicate web type: " & declaration.sourceName)
      analysis.typeDecls[declaration.sourceName] = declaration
      result.types.add declaration
    elif form.head.symVal == "enum":
      let declaration = parseWebEnumDecl(analysis, form, loc)
      if analysis.enumDecls.hasKey(declaration.sourceName):
        raise webError(loc, "duplicate web enum: " & declaration.sourceName)
      analysis.enumDecls[declaration.sourceName] = declaration
      result.enums.add declaration
    elif form.head.symVal == "protocol":
      let declaration = parseWebProtocolDecl(analysis, form, loc)
      if analysis.protocolDecls.hasKey(declaration.sourceName):
        raise webError(loc, "duplicate web protocol: " & declaration.sourceName)
      analysis.protocolDecls[declaration.sourceName] = declaration
      result.protocols.add declaration
  for _, declaration in analysis.protocolDecls:
    if declaration.sourceName != "Error":
      result.visibleProtocols.add declaration
  analysis.resolveWebProtocols()
  # An error type is one whose parent chain reaches the built-in `Error`.
  var inheritedErrors = true
  while inheritedErrors:
    inheritedErrors = false
    for name, declaration in analysis.typeDecls:
      if (declaration.errorRoot or declaration.parentName in analysis.errorTypes) and
          name notin analysis.errorTypes:
        analysis.errorTypes.incl name
        declaration.implementsError = true
        inheritedErrors = true
      if (declaration.faultBranch or declaration.parentName in analysis.faultTypes) and
          name notin analysis.faultTypes:
        analysis.faultTypes.incl name
        declaration.faultBranch = true
        inheritedErrors = true
  # The backend keeps `message` on an internal symbol-keyed slot, so that a
  # Gene error, a RuntimeFault node and a host exception all answer one runtime
  # call. A type's own `message` override fills that slot; an error root with
  # no override gets the inherited body.
  for declaration in result.types:
    if declaration.sourceName notin analysis.errorTypes: continue
    var overrideForm = NIL
    var kept: seq[WebMethod]
    for methodDecl in declaration.methods:
      if methodDecl.sourceName == "message":
        if not methodDecl.declaresOverride:
          raise webError(methodDecl.loc, "message 'message' on " &
            declaration.sourceName & " replaces the inherited one; mark it ^^override")
        if methodDecl.params.len != 0 or methodDecl.returnType.kind != wtkStr:
          raise webError(methodDecl.loc, "message 'message' on " &
            declaration.sourceName & " has incompatible signature; expected [] : Str")
        if not methodDecl.sourceForm.props.hasKey("errors") or
            methodDecl.sourceForm.props["errors"].kind != vkList or
            methodDecl.sourceForm.props["errors"].listItems.len != 0:
          raise webError(methodDecl.loc, "message 'message' on " &
            declaration.sourceName & " has incompatible checked error row; expected ^errors []")
        var props = initPropTable()
        for key, item in methodDecl.sourceForm.props:
          if key != "override": props[key] = item
        overrideForm = newNode(methodDecl.sourceForm.head, props = props,
                               body = methodDecl.sourceForm.body)
      else: kept.add methodDecl
    if overrideForm.kind == vkNil and not declaration.errorRoot: continue
    declaration.methods = kept
    var body = @[newSym("Error"), newSym("for"), newSym(declaration.sourceName)]
    if overrideForm.kind != vkNil: body.add overrideForm
    let implementation = parseWebImplDecl(analysis, newNode(newSym("impl"), body = body),
                                          declaration.loc)
    result.impls.add implementation
    analysis.protocolImplTargets.incl("Error\x1f" & declaration.sourceName)
  analysis.validateDirectWebMethods(result.types)
  for _, declaration in analysis.typeDecls:
    result.visibleTypes.add declaration
  for _, declaration in analysis.enumDecls:
    result.visibleEnums.add declaration
  for i in 1 ..< analysis.unit.forms.len:
    let form = analysis.unit.forms[i]
    let loc = analysis.locFor(form, analysis.unit.formLocs[i])
    if form.kind == vkNode and form.head.isSym("impl"):
      let implementation = parseWebImplDecl(analysis, form, loc)
      result.impls.add implementation
      if implementation.protocolName == "Callable" and
          not result.protocols.anyIt(it.sourceName == "Callable"):
        result.protocols.add analysis.protocolDecls["Callable"]
      analysis.protocolImplTargets.incl(
        implementation.protocolName & "\x1f" & implementation.targetName)
      if implementation.protocolName == "Error":
        raise webError(loc,
          "Error is a type, not a protocol; declare (type " &
          implementation.targetName & " : Error ...)")
      elif analysis.typeDecls.hasKey(implementation.targetName):
        analysis.typeDecls[implementation.targetName].implementedProtocols.add(
          implementation.protocolName)
  analysis.implementations = result.impls
  analysis.resolveWebImplementations()
  var headers: seq[tuple[form: Value, fn: WebFunction]]
  let moduleResult = result
  proc registerConstant(form: Value, loc: SourceLoc): WebConstant =
    ## `(const name value)` / `(const name : T value)` where `value` is a
    ## literal, and the same shapes spelled `let`. Only literals qualify: the
    ## profile has no module-initialization phase (archive/docs/workflows.md
    ## §2), and a computed initializer would need the ordering and cycle
    ## contract that phase was excluded to avoid. A literal has no such hazard,
    ## so it lowers to a plain JS `const`.
    ##
    ## **`const` is what this branch has always meant** (design §12.1). A
    ## top-level `let` here is a compile-time constant while the same source on
    ## the VM is a runtime slot, which is one word meaning two things depending
    ## on which backend reads it. `const` means the one thing on both. `let`
    ## still compiles, so no existing module breaks.
    let keyword = form.head.symVal
    var body = form.body
    if body.len notin {2, 4} or body[0].kind != vkSymbol:
      raise webError(loc,
        "web " & keyword & " expects a name and a literal value")
    let name = body[0].symVal
    var declared: WebType = nil
    var valueIndex = 1
    if body.len == 4:
      if not body[1].isSym(":"):
        raise webError(loc, "web " & keyword & " type annotation requires ':'")
      declared = analysis.parseAnnotation(body[2], loc)
      valueIndex = 3
    var empty = initTable[string, WebBinding]()
    let value = analysis.analyzeExpr(body[valueIndex], empty, declared)
    if not value.isLiteralConstant:
      raise webError(loc, "top-level '" & keyword & "' requires a literal " &
        "value: the web profile has no module-initialization phase, so a " &
        "computed constant would need an evaluation order it does not define")
    if analysis.signatures.hasKey(name) or
        analysis.constants.hasKey(name):
      raise webError(loc, "duplicate web declaration: " & name)
    result = WebConstant(sourceName: name, emittedName: mangleWebName(name),
                         typ: value.typ, value: value, loc: loc)
    analysis.constants[name] = result

  proc registerFunction(form: Value, namespacePath: seq[string],
                        loc: SourceLoc) =
    if form.body.len > 0 and form.body[0].kind == vkSymbol and
        form.body[0].symVal.len > 1 and form.body[0].symVal.endsWith("!"):
      raise webError(loc,
        "fexpr '" & form.body[0].symVal & "' is outside the web profile: " &
        "it requires a live evaluator and retained call syntax")
    let fn = parseFunctionHeader(analysis, form)
    analysis.validateCallableProps(form, loc, "function " & fn.sourceName)
    fn.checkedErrors = form.props.hasKey("errors")
    fn.errorTypes = analysis.webErrorRow(form, loc)
    let memberName = fn.sourceName
    if namespacePath.len > 0:
      fn.namespacePath = namespacePath
      fn.sourceName = (namespacePath & @[memberName]).join("/")
      fn.emittedName = mangleWebName((namespacePath & @[memberName]).join("$"))
    else:
      fn.publicExport = not (analysis.hostModule and form.props.hasKey("private"))
    if analysis.signatures.hasKey(fn.sourceName):
      raise webError(loc, "duplicate web function: " & fn.sourceName)
    if analysis.constants.hasKey(fn.sourceName):
      raise webError(loc, "duplicate web declaration: " & fn.sourceName &
        " is already a module constant")
    var paramTypes: seq[WebType]
    var anyNamed = false
    for param in fn.params:
      paramTypes.add param.typ
      if param.named or param.optional: anyNamed = true
    if fn.namedRest.namedRest: anyNamed = true
    analysis.signatures[fn.sourceName] = WebFunctionSig(
      params: paramTypes,
      namedParams: (if anyNamed: fn.params else: @[]),
      namedRest: fn.namedRest,
      returnType: fn.returnType,
      callName: (if anyNamed or fn.checkedErrors: fn.emittedName else: "$gene_impl_" & fn.emittedName),
      valueName: fn.emittedName, generator: fn.generator and not anyNamed and not fn.checkedErrors,
      async: fn.async)
    headers.add (form, fn)

  proc registerNamespace(form: Value, parentPath: seq[string],
                         loc: SourceLoc) =
    if form.body.len < 1 or form.body[0].kind != vkSymbol:
      raise webError(loc, "web ns requires a static name")
    rejectUnknownProps(form, loc, "ns", [])
    let path = parentPath & @[form.body[0].symVal]
    let declaration = WebNamespace(sourceName: form.body[0].symVal,
      emittedName: mangleWebName(path.join("$")), path: path)
    moduleResult.namespaces.add declaration
    if path.len == 1:
      analysis.namespaceValues[path[0]] = WebBinding(
        typ: webType(wtkNamespace), emittedName: declaration.emittedName)
    for i in 1 ..< form.body.len:
      let member = form.body[i]
      let memberLoc = analysis.locFor(member, loc)
      if member.kind != vkNode or member.head.kind != vkSymbol:
        raise webError(memberLoc,
          "web ns accepts only static fn and nested ns declarations")
      if member.head.isSym("fn"):
        if member.body.len > 0 and member.body[0].kind == vkNode and
            member.body[0].head.isSym("path"):
          raise webError(memberLoc,
            "qualified fn declarations inside a web ns body are not yet " &
            "supported; declare the extension after the ns form")
        registerFunction(member, path, memberLoc)
        declaration.functions.add headers[^1].fn
      elif member.head.isSym("ns"):
        registerNamespace(member, path, memberLoc)
      else:
        raise webError(memberLoc, "web ns member '" & member.head.symVal &
          "' is outside the static namespace profile")

  proc findNamespaceByPath(module: WebModule,
                           path: seq[string]): WebNamespace =
    for namespace in module.namespaces:
      if namespace.path == path:
        return namespace

  proc registerQualifiedFunction(form: Value, loc: SourceLoc) =
    if form.body.len == 0 or form.body[0].kind != vkNode or
        not form.body[0].head.isSym("path"):
      raise webError(loc, "web qualified fn requires a path name")
    let path = form.body[0]
    var segments: seq[string]
    for segment in path.body:
      if segment.kind == vkSymbol:
        segments.add segment.symVal
      elif segment.kind == vkNode and segment.head.isSym("unquote") and
          segment.body.len == 1 and segment.body[0].kind == vkSymbol and
          analysis.constants.hasKey(segment.body[0].symVal):
        let constant = analysis.constants[segment.body[0].symVal]
        if constant.value.kind != wekStr:
          raise webError(loc,
            "web dynamic namespace segment must resolve to a literal Str")
        segments.add constant.value.text
      else:
        raise webError(loc,
          "web namespace extension requires static or module-literal path " &
          "segments; other dynamic extension needs the web initialization phase")
    if segments.len < 2:
      raise webError(loc, "web qualified fn requires a target and member name")
    let targetPath = segments[0 ..< segments.high]
    let memberName = segments[^1]
    let target = findNamespaceByPath(moduleResult, targetPath)
    if target == nil:
      raise webError(loc, "web namespace extension target must be a statically " &
        "declared namespace in this module")
    var body = form.body
    body[0] = newSym(memberName)
    let simpleForm = newNode(form.head, form.props, body, form.meta,
                             form.nodeImmutable)
    registerFunction(simpleForm, targetPath, loc)
    headers[^1].fn.extensionDeclaration = true
    target.functions.add(headers[^1].fn)

  for i in 1 ..< analysis.unit.forms.len:
    let form = analysis.unit.forms[i]
    let loc = analysis.locFor(form, analysis.unit.formLocs[i])
    if form.kind != vkNode:
      raise webError(loc, "top-level executable data is outside the web profile")
    if form.head.isPath(["js", "fn"]):
      if result.embedded:
        # Generated routes serve compiler output only. A `^from` specifier
        # inside an embedded block is either a bare specifier the server
        # cannot guarantee, or a hand-written host shim wearing a URL — and
        # admitting the second is how the one-authored-file property dies.
        raise webError(loc, "js/fn is outside an embedded web module: " &
          "generated routes serve compiler output, not authored files")
      let extern = parseWebExtern(analysis, form, loc)
      if analysis.signatures.hasKey(extern.sourceName):
        raise webError(loc, "duplicate web binding: " & extern.sourceName)
      var paramTypes: seq[WebType]
      for param in extern.params: paramTypes.add param.typ
      analysis.signatures[extern.sourceName] = WebFunctionSig(
        params: paramTypes, returnType: extern.returnType,
        callName: extern.emittedName, valueName: extern.emittedName,
        external: true)
      result.externs.add extern
      continue
    if form.head.kind != vkSymbol:
      raise webError(loc, "top-level form is outside the web profile")
    if form.head.symVal == "import":
      if form.isPathImport:
        analysis.registerPathImport(form, loc)
        continue
      if result.embedded:
        # A relative path here would name a second file a human has to write
        # and keep in sync, which is exactly the product this form exists to
        # refuse. Compile-time macro imports disappear before emission and are
        # a different thing, but they are a host-module concern.
        raise webError(loc, "import is outside an embedded web module: " &
          "the block sees the web prelude and its own declarations only")
      var webImport = parseWebImport(form, loc, sourcePath)
      if webImport.selections.len == 0:
        result.imports.add webImport
        continue
      if importedMacros.hasKey(webImport.sourcePath):
        let macros = importedMacros[webImport.sourcePath]
        var runtimeSelections: seq[WebImportSelection]
        for selection in webImport.selections:
          if not macros.hasKey(selection.sourceName):
            runtimeSelections.add selection
        webImport.selections = runtimeSelections
      var runtimeSelections: seq[WebImportSelection]
      for selection in webImport.selections:
        if importedAliases.hasKey(selection.localName):
          if webImport.reexport: result.aliases[selection.localName] = importedAliases[selection.localName]
        else: runtimeSelections.add selection
      webImport.selections = runtimeSelections
      if webImport.selections.len > 0:
        result.imports.add webImport
      continue
    if form.head.symVal == "fn!":
      raise webError(loc,
        "fn! was removed; define a named fexpr with (fn name! ...)")
    if form.head.symVal in ["type", "enum", "protocol", "impl", "alias"]:
      continue
    case form.head.symVal
    of "derive":
      raise webError(loc,
        "derive is outside the web profile: it remains VM module-initialization behavior")
    of "import_impl":
      raise webError(loc,
        "import_impl is outside the web profile: web impl visibility must be fixed at compile time")
    of "ns":
      registerNamespace(form, @[], loc)
      continue
    else: discard
    if form.head.symVal in ["const", "let"]:
      result.constants.add registerConstant(form, loc)
      continue
    if form.head.symVal == "fn" and form.body.len > 0 and
        form.body[0].kind == vkNode and form.body[0].head.isSym("path"):
      registerQualifiedFunction(form, loc)
      continue
    if form.head.symVal != "fn":
      let hint =
        if form.head.symVal == "var":
          ": module-level state has no initialization order here; " &
          "use (const name <literal>) for a constant"
        else: ""
      raise webError(loc, "top-level '" & form.head.symVal &
        "' is outside the web profile" & hint)
    registerFunction(form, @[], loc)
  for header in headers:
    var bindings = initTable[string, WebBinding]()
    analysis.currentReturn = header.fn.returnType
    analysis.currentNamespace =
      if header.fn.extensionDeclaration: @[] else: header.fn.namespacePath
    analysis.currentNamespaceBinding = ""
    if header.fn.namespacePath.len > 0:
      let namespace = findNamespaceByPath(result, header.fn.namespacePath)
      if namespace != nil:
        analysis.currentNamespaceBinding = namespace.emittedName
    analysis.currentFunction = header.fn.sourceName
    analysis.analyzeParameterBindings(header.fn.params, bindings, allowAsync = true)
    if header.fn.namedRest.namedRest:
      let rest = header.fn.namedRest
      if bindings.hasKey(rest.sourceName):
        raise webError(rest.loc, "duplicate web parameter: " & rest.sourceName)
      bindings[rest.sourceName] = WebBinding(typ: webType(wtkPropMap),
        scopeId: analysis.bindingScopeId, emittedName: rest.emittedName)
    if header.fn.generator:
      if header.fn.returnType.kind != wtkStream:
        raise webError(header.fn.loc,
          "web generator return annotation must be (Stream Item Error)")
      inc analysis.generatorDepth
      analysis.currentYield = header.fn.returnType.item
    let forms = header.form.body
    var bodyExprs: seq[WebExpr]
    for i in 4 ..< forms.len:
      let expected = if i == forms.high and not header.fn.generator and
                        not header.fn.returnType.isStatementType:
                       header.fn.returnType
                     else: nil
      bodyExprs.add analysis.analyzeExpr(forms[i], bindings, expected)
    if bodyExprs.len == 0:
      raise webError(header.fn.loc, "web function requires a body")
    if bodyExprs.len == 1:
      header.fn.body = bodyExprs[0]
    else:
      header.fn.body = WebExpr(kind: wekDo, typ: bodyExprs[^1].typ,
                               loc: header.fn.loc, children: bodyExprs)
    if header.fn.generator:
      dec analysis.generatorDepth
      analysis.currentYield = nil
    elif not header.fn.returnType.isStatementType:
      requireType(analysis, header.fn.loc, header.fn.body.typ,
                  header.fn.returnType,
                  "return of " & header.fn.sourceName)
    result.functions.add header.fn
  analysis.currentFunction = ""
  analysis.resolveAsync(result.functions)
  analysis.currentReturn = nil
  analysis.currentNamespace = @[]
  analysis.currentNamespaceBinding = ""
  for declaration in result.types:
    let selfType = WebType(kind: wtkNominal, name: declaration.sourceName)
    analysis.annotationSelf = selfType
    analysis.currentTypeName = declaration.sourceName
    for methodDecl in declaration.methods:
      var bindings = initTable[string, WebBinding]()
      bindings["self"] = WebBinding(typ: selfType)
      analysis.analyzeParameterBindings(methodDecl.params, bindings)
      var forms: seq[Value]
      for i in 4 ..< methodDecl.sourceForm.body.len:
        forms.add methodDecl.sourceForm.body[i]
      analysis.currentReturn = methodDecl.returnType
      analysis.currentTypeName = declaration.sourceName
      analysis.validateCallableProps(methodDecl.sourceForm, methodDecl.loc,
        "message " & methodDecl.sourceName, allowOverride = true)
      methodDecl.checkedErrors = methodDecl.sourceForm.props.hasKey("errors")
      methodDecl.errorTypes = analysis.webErrorRow(methodDecl.sourceForm, methodDecl.loc)
      if methodDecl.generator:
        if methodDecl.returnType.kind != wtkStream:
          raise webError(methodDecl.loc, "generator return annotation must admit Stream")
        inc analysis.generatorDepth
        analysis.currentYield = methodDecl.returnType.item
      methodDecl.body = analysis.analyzeSequence(forms, bindings,
        (if methodDecl.generator or methodDecl.returnType.isStatementType: nil
         else: methodDecl.returnType), methodDecl.loc)
      if methodDecl.generator:
        dec analysis.generatorDepth
        analysis.currentYield = nil
      elif not methodDecl.returnType.isStatementType:
        requireType(analysis, methodDecl.loc, methodDecl.body.typ,
                    methodDecl.returnType,
                    "return of message " & methodDecl.sourceName)
      rejectAsyncBody(methodDecl.body, methodDecl.loc,
        "message " & methodDecl.sourceName)
    if declaration.constructor != nil:
      var bindings = initTable[string, WebBinding]()
      bindings["self"] = WebBinding(typ: selfType)
      analysis.analyzeParameterBindings(declaration.constructor.params, bindings)
      var forms: seq[Value]
      for i in 1 ..< declaration.constructor.sourceForm.body.len:
        forms.add declaration.constructor.sourceForm.body[i]
      analysis.currentReturn = nil
      analysis.currentTypeName = declaration.sourceName
      analysis.validateCallableProps(declaration.constructor.sourceForm,
        declaration.constructor.loc, "constructor " & declaration.sourceName)
      declaration.constructor.checkedErrors = declaration.constructor.sourceForm.props.hasKey("errors")
      declaration.constructor.errorTypes = analysis.webErrorRow(declaration.constructor.sourceForm,
                                                                declaration.constructor.loc)
      declaration.constructor.body = analysis.analyzeSequence(forms, bindings,
        nil, declaration.constructor.loc)
      rejectAsyncBody(declaration.constructor.body,
        declaration.constructor.loc, "constructor " & declaration.sourceName)
  for protocol in result.protocols:
    for message in protocol.ownMessages:
      if message.defaultFactory.len == 0: continue
      let selfType = WebType(kind: wtkAny, name: "bound Self")
      let fn = WebFunction(sourceName: protocol.sourceName & ":" & message.sourceName,
        emittedName: message.defaultFactory, params: bindWebParams(message.params, selfType),
        returnType: bindWebSelf(message.returnType, selfType), loc: message.loc,
        generator: message.generator)
      analysis.annotationSelf = (if protocol.universal: nil else: selfType)
      analysis.currentReturn = fn.returnType
      analysis.currentTypeName = ""
      analysis.inProtocolDefault = true
      fn.checkedErrors = message.sourceForm.props.hasKey("errors")
      fn.errorTypes = analysis.webErrorRow(message.sourceForm, message.loc)
      var bindings = initTable[string, WebBinding]()
      bindings["self"] = WebBinding(typ: selfType)
      analysis.analyzeParameterBindings(fn.params, bindings)
      var forms: seq[Value]
      for i in 4 ..< message.sourceForm.body.len: forms.add message.sourceForm.body[i]
      if fn.generator:
        if fn.returnType.kind != wtkStream:
          raise webError(fn.loc, "generator return annotation must admit Stream")
        inc analysis.generatorDepth
        analysis.currentYield = fn.returnType.item
      fn.body = analysis.analyzeSequence(forms, bindings, nil, message.loc)
      if fn.generator:
        dec analysis.generatorDepth
        analysis.currentYield = nil
      rejectAsyncBody(fn.body, message.loc, "protocol default " & fn.sourceName)
      result.defaultBodies.add fn
      analysis.inProtocolDefault = false
  for implementation in result.impls:
    let selfType = case implementation.targetName
      of "Nil": webType(wtkNil)
      of "Str": webType(wtkStr)
      of "List": webType(wtkList, webType(wtkAny))
      else: WebType(kind: wtkNominal, name: implementation.targetName)
    for implMethod in implementation.methods:
      if implMethod.inheritedTargetName.len > 0 or implMethod.defaultBody: continue
      analysis.annotationSelf = implMethod.annotationSelf
      analysis.currentTypeName = implementation.targetName
      var bindings = initTable[string, WebBinding]()
      bindings["self"] = WebBinding(typ:
        (if implMethod.defaultBody: implMethod.annotationSelf else: selfType))
      analysis.analyzeParameterBindings(implMethod.params, bindings)
      var forms: seq[Value]
      for i in 4 ..< implMethod.sourceForm.body.len:
        forms.add implMethod.sourceForm.body[i]
      analysis.currentReturn = implMethod.returnType
      analysis.currentTypeName = implementation.targetName
      analysis.validateCallableProps(implMethod.sourceForm, implMethod.loc,
        "protocol message " & implMethod.message.sourceName)
      implMethod.checkedErrors = implMethod.sourceForm.props.hasKey("errors")
      implMethod.errorTypes = analysis.webErrorRow(implMethod.sourceForm, implMethod.loc)
      if implMethod.generator:
        if implMethod.returnType.kind != wtkStream:
          raise webError(implMethod.loc, "generator return annotation must admit Stream")
        inc analysis.generatorDepth
        analysis.currentYield = implMethod.returnType.item
      implMethod.body = analysis.analyzeSequence(forms, bindings,
        (if implMethod.generator or implMethod.returnType.isStatementType or implMethod.defaultBody: nil
         else: implMethod.returnType), implMethod.loc)
      if implMethod.generator:
        dec analysis.generatorDepth
        analysis.currentYield = nil
      elif not implMethod.returnType.isStatementType and not implMethod.defaultBody:
        requireType(analysis, implMethod.loc, implMethod.body.typ,
                    implMethod.returnType,
                    "return of protocol message " &
                      implMethod.message.sourceName)
      rejectAsyncBody(implMethod.body, implMethod.loc,
        "protocol message " & implMethod.message.sourceName)
  # Method bodies were analyzed after propagation, so their references are
  # already checkable against settled signatures.
  analysis.checkFunctionValueRefs()
  analysis.currentReturn = nil
  analysis.currentTypeName = ""
  analysis.annotationSelf = nil
  # Gene exports retain raw alias templates for use-site expansion. TypeScript
  # needs the local expansion so erased alias imports do not leave free names.
  for name, target in result.aliases:
    result.emittedAliases[name] = analysis.expandWebAliases(target)

proc analyzeWebModuleWithImports(source, sourcePath: string,
                                 imported: Table[string, WebFunctionSig],
                                 importedTypes: Table[string, WebTypeDecl],
                                 importedEnums: Table[string, WebEnumDecl],
                                 importedProtocols: Table[string, WebProtocolDecl],
                                 importedMacros: Table[string,
                                   Table[string, MacroDef]],
                                 macroExports: var Table[string, MacroDef],
    importedConstants: Table[string, WebConstant] =
      initTable[string, WebConstant](),
    importedAliases: Table[string, WebType] = initTable[string, WebType](),
    hostModule = false): WebModule =
  analyzeWebUnitWithImports(readAllWithLocs(source, sourcePath), sourcePath,
    imported, importedTypes, importedEnums, importedProtocols, importedMacros,
    macroExports, hostModule = hostModule,
    importedConstants = importedConstants, importedAliases = importedAliases)

proc analyzeWebModule*(source, sourcePath: string): WebModule =
  var macroExports: Table[string, MacroDef]
  analyzeWebModuleWithImports(source, sourcePath,
    initTable[string, WebFunctionSig](),
    initTable[string, WebTypeDecl](),
    initTable[string, WebEnumDecl](),
    initTable[string, WebProtocolDecl](),
    initTable[string, Table[string, MacroDef]](), macroExports)

proc line(emitter: var WebEmitter, text = "") =
  emitter.lines.add repeat(' ', emitter.indent * 2) & text
  emitter.lineLocs.add emitter.currentLoc

proc temp(emitter: var WebEmitter): string =
  result = "$t" & $emitter.nextTemp
  inc emitter.nextTemp

proc jsString(value: string): string =
  $(%value)

proc truthy(value: string, typescript = false): string =
  if value == "true": return "(true)"
  if value in ["false", "null", "undefined"]: return "(false)"
  # Gene truthiness applies to every value. TS may know an operand is a
  # non-Bool literal; compare through unknown without changing JS semantics.
  let operand = if typescript: "(" & value & " as unknown)" else: value
  "(" & operand & " !== false && " & operand & " != null)"

proc isRepeatable(value: string): bool =
  ## True when a JS expression can be interpolated twice with no second
  ## evaluation: a bare identifier, a keyword literal, or a numeric literal.
  ## Anything else — a call, a property read that may hit a getter, arithmetic —
  ## must be bound to a temp before `truthy` doubles it.
  if value.len == 0: return false
  if value in ["true", "false", "null", "undefined"]: return true
  var i = 0
  if value[0] in {'A'..'Z', 'a'..'z', '_', '$'}:
    while i < value.len and value[i] in {'A'..'Z', 'a'..'z', '0'..'9', '_', '$'}:
      inc i
    return i == value.len
  while i < value.len and value[i] in {'0'..'9', '.', 'n'}:
    inc i
  i > 0 and i == value.len

proc truthyExpr(emitter: var WebEmitter, value: string): string =
  ## `truthy` interpolates its operand twice, so a condition that can evaluate
  ## must be bound first. Without this, `(if (f) …)` and `(while (f) …)` call
  ## `f` twice per test — a miscompilation whenever `f` has an effect.
  if isRepeatable(value): truthy(value, emitter.typescript)
  else:
    let slot = emitter.temp()
    emitter.line("const " & slot & " = " & value & ";")
    truthy(slot, emitter.typescript)

proc isJsIdent(name: string): bool =
  if name.len == 0: return false
  if name[0] notin {'A'..'Z', 'a'..'z', '_', '$'}: return false
  for ch in name:
    if ch notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '$'}: return false
  true

proc isNumericKey(key: string): bool =
  ## Index segments, including the from-the-end form (design §1/§2 `users/-1`).
  ## A leading `-` counts: a negative segment is still a body/element index and
  ## never a property name, so the nominal-property branch must skip it too.
  if key.len == 0: return false
  let digits = if key[0] == '-': key[1 .. ^1] else: key
  digits.len > 0 and digits.allCharsInSet({'0'..'9'})

proc isNonNegativeNumericKey(key: string): bool =
  key.len > 0 and key.allCharsInSet({'0'..'9'})

proc directRead(emitter: WebEmitter, expr: WebExpr, base: string,
                segments: seq[string]): string =
  ## `$gene_get` is a six-branch generic helper, and on a path the analysis has
  ## already resolved every one of those branches is dead. Emitting the property
  ## read directly is what lets V8 see a monomorphic access instead of a
  ## megamorphic call — the difference is the bulk of the web profile's gap to
  ## hand-written JS on a hot loop.
  ##
  ## Only a single proven hop qualifies. `analyzeExpr` types a path of one
  ## segment and falls back to `Any` beyond that, so a longer path has no
  ## proven intermediate type to reason about. Returns "" when the general
  ## helper must be kept.
  if expr.keys.len != 1: return ""
  let baseType = expr.children[0].typ
  if baseType == nil: return ""
  let key = expr.keys[0]
  if key.len > 0:
    # A declared class: never a node (no `$gene_node`), never nil (`T?` is a
    # union, not a nominal), and the field name is stored unmangled by the
    # constructor's `Object.assign`, so the camelCase fallback cannot fire.
    # Numeric keys are excluded: those mean body slots, not properties.
    if baseType.kind == wtkNominal and baseType.name in emitter.nominalTypes and
        not isNumericKey(key):
      return (if isJsIdent(key): base & "." & key
              else: base & "[" & jsString(key) & "]")
    if baseType.kind == wtkList and isNonNegativeNumericKey(key):
      return base & "[" & key & "]"
    # A from-the-end segment stays on the fast path; only the index arithmetic
    # differs, and `$gene_at` inlines to the same monomorphic access.
    if baseType.kind == wtkList and isNumericKey(key):
      return "$gene_at(" & base & ", " & key & ")"
    return ""
  # Dynamic `%` index into a list. A plain array carries no `$gene_body` and no
  # `$gene_node`, so only the bigint coercion is live — and only for `Int`.
  if baseType.kind != wtkList: return ""
  let indexType = expr.children[1].typ
  if indexType == nil or segments.len != 1: return ""
  # `$gene_at` rather than `[...]`: the index is dynamic, so it may be negative
  # at runtime, and a bare read would silently miss the from-the-end slot the VM
  # returns. It inlines to the same monomorphic access this fast path exists for
  # (measured at parity with `[]` on both a plain Array and a Float64Array).
  case indexType.kind
  of wtkF64: return "$gene_at(" & base & ", " & segments[0] & ")"
  of wtkInt: return "$gene_at(" & base & ", Number(" & segments[0] & "))"
  else: return ""

proc bindingTarget(emitter: WebEmitter, name: string, mutable: bool,
                   typ: WebType = nil): string =
  if name in emitter.protectedNames: return name
  result = (if mutable: "let " else: "const ") & name
  if emitter.typescript and typ != nil: result.add ": " & tsType(typ)

proc emitPattern(emitter: var WebEmitter, pattern: Value, target: string,
                 declarations: var seq[string], scope: WebPatternScope = nil,
                 mutable = false): string =
  template recur(p, t, d: untyped): untyped =
    emitter.emitPattern(p, t, d, scope, mutable)
  template boundName(name: string): string =
    (if scope != nil and scope.bindings.hasKey(name): scope.bindings[name]
     else: mangleWebName(name))
  template pinName(name: string): string =
    (if scope != nil and scope.pins.hasKey(name): scope.pins[name]
     else: mangleWebName(name))
  case pattern.kind
  of vkNil: target & " === null"
  of vkBool: target & " === " & (if pattern.boolVal: "true" else: "false")
  of vkInt: target & " === " & pattern.intToString & "n"
  of vkFloat: target & " === " & $pattern.floatVal
  of vkString: target & " === " & jsString(pattern.strVal)
  of vkSymbol:
    if pattern.symVal == "_":
      "true"
    else:
      declarations.add emitter.bindingTarget(boundName(pattern.symVal), mutable) &
        " = " & target & ";"
      "true"
  of vkList:
    var tests = @["Array.isArray(" & target & ")"]
    var items: seq[Value]
    for item in pattern.listItems:
      if not item.isSym(","): items.add item
    var restIndex = -1
    for i, item in items:
      if item.kind == vkSymbol and item.symVal.endsWith("..."):
        if restIndex >= 0:
          raise newException(WebProfileError,
            "web list pattern accepts at most one rest binding")
        restIndex = i
    if restIndex < 0:
      for i, item in items:
        tests.add recur(item, target & "[" & $i & "]",
                                      declarations)
      tests.add target & ".length === " & $items.len
    else:
      let suffixCount = items.len - restIndex - 1
      tests.add target & ".length >= " & $(items.len - 1)
      for i in 0 ..< restIndex:
        tests.add recur(items[i], target & "[" & $i & "]",
                                      declarations)
      let restName = items[restIndex].symVal[0 .. ^4]
      if restName != "_":
        declarations.add emitter.bindingTarget(boundName(restName), mutable) & " = " &
          target & ".slice(" & $restIndex & ", " & target & ".length - " &
          $suffixCount & ");"
      for i in (restIndex + 1) ..< items.len:
        let suffixOffset = items.len - i
        tests.add recur(items[i],
          target & "[" & target & ".length - " & $suffixOffset & "]",
          declarations)
    "(" & tests.join(" && ") & ")"
  of vkMap:
    var tests = @[target & " != null", "typeof " & target & " === \"object\""]
    for key, item in pattern.mapEntries:
      tests.add "Object.prototype.hasOwnProperty.call(" & target & ", " &
        jsString(key) & ")"
      tests.add recur(item, target & "[" & jsString(key) & "]",
                                    declarations)
    "(" & tests.join(" && ") & ")"
  of vkNode:
    if pattern.head.isSym("path") and pattern.body.len == 2 and
        pattern.body[0].kind == vkSymbol and pattern.body[1].kind == vkSymbol:
      target & "?.$gene_tag === " &
        jsString(pattern.body[0].symVal & "/" & pattern.body[1].symVal)
    elif pattern.head.isSym("unquote") and pattern.body.len == 1 and
        pattern.body[0].kind == vkSymbol:
      target & " === " & pinName(pattern.body[0].symVal)
    elif pattern.head.isSym("not") and pattern.body.len == 1:
      var ignored: seq[string]
      "!(" & recur(pattern.body[0], target, ignored) & ")"
    elif pattern.head.isSym("|") and pattern.body.len >= 2:
      var alternatives: seq[string]
      for item in pattern.body:
        var localDecls: seq[string]
        alternatives.add recur(item, target, localDecls)
      "(" & alternatives.join(" || ") & ")"
    elif pattern.head.isSym("&") and pattern.body.len >= 2:
      var tests: seq[string]
      for item in pattern.body:
        tests.add recur(item, target, declarations)
      "(" & tests.join(" && ") & ")"
    elif pattern.head.kind == vkNode and pattern.head.head.isSym("path"):
      var parts: seq[string]
      for item in pattern.head.body:
        if item.kind == vkSymbol: parts.add item.symVal
      let tag = parts.join("/")
      var tests = @[target & "?.$gene_tag === " & jsString(tag),
                    target & ".$gene_values.length === " & $pattern.body.len]
      for i, item in pattern.body:
        tests.add recur(item,
          target & ".$gene_values[" & $i & "]", declarations)
      "(" & tests.join(" && ") & ")"
    elif pattern.head.kind == vkSymbol:
      var bodyPatterns: seq[Value]
      for item in pattern.body:
        if item.kind == vkNode and item.head.isSym("...") and
            item.body.len == 1 and item.body[0].kind == vkSymbol:
          bodyPatterns.add newSym(item.body[0].symVal & "...")
        else:
          bodyPatterns.add item
      # One pattern form over two representations, as in the VM: a plain symbol
      # head matches a type instance *and* Gene node data carrying that head.
      # Gene node data is the shape the VM raises builtin errors as, which is
      # what lets `$err/message` read the same value here. Listed
      # props must be present (extra props in the data are ignored) and the body
      # must match exactly.
      let nodeTarget = if emitter.typescript: "(" & target & " as any)" else: target
      let nodeTest = "($gene_is_node(" & target & ") && " & nodeTarget &
        ".head === Symbol.for(" & jsString(pattern.head.symVal) & "))"
      var tests: seq[string]
      if pattern.head.symVal in emitter.nominalTypes:
        tests.add "(" & target & " instanceof " &
          mangleWebName(pattern.head.symVal) & " || " & nodeTest & ")"
      else:
        tests.add nodeTest
      for key, item in pattern.props:
        tests.add "$gene_has_field(" & target & ", " & jsString(key) & ")"
        tests.add recur(item,
          "$gene_field(" & target & ", " & jsString(key) & ")", declarations)
      tests.add recur(newList(bodyPatterns),
        "$gene_body_of(" & target & ")", declarations)
      "(" & tests.join(" && ") & ")"
    else:
      raise newException(WebProfileError, "unsupported emitted web pattern")
  else:
    raise newException(WebProfileError,
      "unsupported emitted web pattern kind: " & $pattern.kind)


proc emitCatchType(emitter: var WebEmitter, errorType: Value,
                   target: string): string =
  ## Catch syntax names a type, not a destructuring pattern. The caught value is
  ## already a Throwable (the prologue wrapped host throws), so the roots test
  ## its branch; built-ins test their runtime representation and user types
  ## their class.
  if errorType.kind == vkSymbol:
    let name = errorType.symVal
    let value = if emitter.typescript: "(" & target & " as any)" else: target
    case name
    of "Throwable": return "true"
    of "Error": return "$gene_is_error(" & target & ")"
    of "Fault": return "($gene_branch_of(" & target & ") === \"fault\")"
    of "Panic": return "(" & value & "?.[Symbol.for(\"gene.panic\")] === true)"
    of "RuntimeFault":
      # Its subtypes and the generated helpers' JS-typed RuntimeFaults carry
      # the static marker.
      return "(" & value & "?.head === Symbol.for(\"RuntimeFault\") || " &
        value & "?.constructor?.$gene_runtime === true)"
    of "TypeFault":
      # MessageFault and CallKindFault are TypeFaults on the VM.
      return "(" & target & " instanceof $gene_type_fault || " & target &
        " instanceof $gene_message_fault || " & target & " instanceof $gene_call_kind_fault)"
    else: discard
    let builtin = webBuiltinErrorJs(name)
    return target & " instanceof " & (if builtin.len > 0: builtin else: mangleWebName(name))
  if errorType.kind == vkNode and errorType.head.isSym("|") and
      errorType.body.len >= 2:
    var alternatives: seq[string]
    for item in errorType.body:
      alternatives.add emitter.emitCatchType(item, target)
    return "(" & alternatives.join(" || ") & ")"
  raise newException(WebProfileError,
    "unsupported web catch error type: " & errorType.print())

proc emitExpr(emitter: var WebEmitter, expr: WebExpr): string

proc emitOperands(emitter: var WebEmitter, first, second: WebExpr):
    tuple[left, right: string] =
  ## Emit two operands in source order. When the right operand hoists
  ## statements (a `do` with a binding, an `if`, a `try`), the left operand has
  ## to be computed before them, or its effects would run second. The left value
  ## is then bound to a temporary inserted ahead of those statements.
  var left = emitter.emitExpr(first)
  let mark = emitter.lines.len
  let right = emitter.emitExpr(second)
  if emitter.lines.len > mark and
      not (left.len > 0 and left.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '_', '$'})):
    let name = emitter.temp()
    emitter.lines.insert(repeat(' ', emitter.indent * 2) & "const " & name &
      " = " & left & ";", mark)
    emitter.lineLocs.insert(emitter.currentLoc, mark)
    left = name
  (left, right)

proc beginWebErrorGuard(emitter: var WebEmitter, checked: bool) =
  if checked:
    emitter.line("try {")
    inc emitter.indent

proc endWebErrorGuard(emitter: var WebEmitter, checked: bool,
                       errors: seq[WebType], label: string) =
  if not checked: return
  dec emitter.indent
  var validators: seq[string]
  for error in errors: validators.add validatorName(error)
  emitter.line("} catch (error) { throw $gene_error_contract(error, [" &
    validators.join(", ") & "], " & jsString(label) & "); }")

proc emitFixedParameterBindings(emitter: var WebEmitter, params: seq[WebParam],
                                 label: string, arguments = "arguments", offset = 0) =
  var missing: seq[string]
  for i, param in params:
    let check = validatorName(param.typ) & "(" & param.emittedName & ", " &
      jsString(label & " argument " & param.sourceName) & ")"
    if param.optional:
      let omitted = emitter.temp()
      missing.add omitted
      emitter.line("const " & omitted & " = " & arguments & ".length <= " & $(i + offset) &
        " || $gene_is_missing(" & param.emittedName & ");")
      emitter.line("if (!" & omitted & ") " & param.emittedName & " = " & check & ";")
    else:
      missing.add ""
      emitter.line(param.emittedName & " = " & check & ";")
  for i, param in params:
    if not param.optional: continue
    emitter.line("if (" & missing[i] & ") {")
    inc emitter.indent
    let value = if param.hasDefault: emitter.emitExpr(param.defaultExpr) else: "null"
    emitter.line(param.emittedName & " = " & validatorName(param.typ) & "(" & value &
      ", " & jsString(label & " default " & param.sourceName) & ");")
    dec emitter.indent
    emitter.line("}")
    if emitter.typescript:
      emitter.line(param.emittedName & " = " & param.emittedName & " as " & tsType(param.typ) & ";")

proc emitCheckedReturn(emitter: var WebEmitter, typ: WebType, body, label: string) =
  if typ.isStatementType:
    emitter.line("void " & body & ";")
    emitter.line("return " & statementUnit(typ) & ";")
  else:
    emitter.line("return " & validatorName(typ) & "(" & body & ", " & jsString(label) & ");")

proc fixedParamDeclaration(param: WebParam, typescript: bool): string =
  param.emittedName & (if typescript:
    (if param.optional: "?" else: "") & ": " & tsType(param.typ) else: "")

proc emitMessageResult(emitter: var WebEmitter, body: WebExpr,
                        returnType: WebType, generator: bool, label: string) =
  let previousReturn = emitter.currentReturnType
  emitter.currentReturnType = if generator: nil else: returnType
  if generator:
    # The public method binds arguments/defaults now; only this inner body is
    # suspended. Lexical self and parameters stay attached to this invocation.
    let cursor = emitter.temp()
    emitter.line("const " & cursor & " = (function*()" &
      (if emitter.typescript: ": Generator<" & tsType(returnType.item) & ", void, unknown>"
       else: "") & " {")
    inc emitter.indent
    let value = emitter.emitExpr(body)
    emitter.line("void " & value & ";")
    dec emitter.indent
    emitter.line("})();")
    emitter.emitCheckedReturn(returnType, "new GeneStream(" & cursor & ")", label)
  else:
    let value = emitter.emitExpr(body)
    emitter.emitCheckedReturn(returnType, value, label)
  emitter.currentReturnType = previousReturn

include ./web_path_emit

proc emitExpr(emitter: var WebEmitter, expr: WebExpr): string =
  case expr.kind
  of wekNil: "null"
  of wekMissing: "$gene_missing"
  of wekCallableCall:
    let target = emitter.temp()
    emitter.line("const " & target & " = " & emitter.emitExpr(expr.children[0]) & ";")
    var named, args, splices: seq[string]
    for i, key in expr.keys:
      let saved = emitter.temp()
      emitter.line("const " & saved & " = " & emitter.emitExpr(expr.children[i + 1]) & ";")
      named.add "[" & jsString(key) & "]: " & saved
    for i in expr.propCount + 1 ..< expr.children.high:
      let saved = emitter.temp()
      emitter.line("const " & saved & " = " & emitter.emitExpr(expr.children[i]) & ";")
      args.add saved
    for flag in expr.patterns: splices.add(if flag.boolVal: "true" else: "false")
    let call = "$gene_invoke_callable(" & target & ", [" & args.join(", ") & "], {" &
      named.join(", ") & "}, " & emitter.emitExpr(expr.children[^1]) &
      ", [" & splices.join(", ") & "])"
    if expr.boolValue: "await " & call else: call
  of wekBool: (if expr.boolValue: "true" else: "false")
  of wekStr: jsString(expr.text)
  of wekSym: "Symbol.for(" & jsString(expr.text) & ")"
  of wekInt: expr.text & "n"
  of wekF64: expr.text
  of wekBinding: expr.text
  of wekList:
    var items: seq[string]
    for child in expr.children:
      let item = emitter.emitExpr(child)
      if child.kind in {wekNil, wekBool, wekStr, wekSym, wekInt, wekF64}:
        items.add item
      else:
        # Later children may emit statements (try, if, lazy pulls). Evaluate
        # this child now so those statements cannot overtake it.
        let saved = emitter.temp()
        emitter.line("const " & saved & " = " & item & ";")
        items.add saved
    let literal = "[" & items.join(", ") & "]"
    if expr.immutable: "Object.freeze(" & literal & ")" else: literal
  of wekPropMap:
    var entries: seq[string]
    for i, child in expr.children:
      entries.add "[" & jsString(expr.keys[i]) & ", " & emitter.emitExpr(child) & "]"
    let literal = "$gene_prop_map([" & entries.join(", ") & "])"
    if expr.immutable: "Object.freeze(" & literal & ")" else: literal
  of wekMap:
    var entries: seq[string]
    var i = 0
    while i < expr.children.len:
      entries.add "[" & emitter.emitExpr(expr.children[i]) & ", " &
        emitter.emitExpr(expr.children[i + 1]) & "]"
      inc i, 2
    "new GeneMap([" & entries.join(", ") & "])"
  of wekNode:
    var props: seq[string]
    for i in 0 ..< expr.propCount:
      props.add "[" & jsString(expr.keys[i]) & "]: " & emitter.emitExpr(expr.children[i])
    var body: seq[string]
    for i in expr.propCount ..< expr.children.len - (if expr.external: 1 else: 0):
      body.add emitter.emitExpr(expr.children[i])
    let head = if expr.external: emitter.emitExpr(expr.children[^1])
               else: "Symbol.for(" & jsString(expr.text) & ")"
    "new GeneNode(" & head & ", {" &
      props.join(", ") &
      "}, [" & body.join(", ") & "], " &
      (if expr.immutable: "true" else: "false") & ")"
  of wekRange:
    "new GeneRange(" & emitter.emitExpr(expr.children[0]) & ", " &
      emitter.emitExpr(expr.children[1]) & ", " &
      emitter.emitExpr(expr.children[2]) & ", " &
      (if expr.boolValue: "true" else: "false") & ", " &
      (if expr.startExcluded: "true" else: "false") & ")"
  of wekCall:
    var arguments: seq[string]
    if expr.argumentOrder.len > 0:
      arguments.setLen(expr.children.len)
      for index in expr.argumentOrder:
        # The checked entry validates after every argument expression ran.
        # Moving an Any boundary into argument evaluation would suppress later
        # argument effects when an early value has the wrong type.
        let child = expr.children[index]
        let value = emitter.emitExpr(
          if child.kind == wekCheck: child.children[0] else: child)
        let stored = emitter.temp()
        emitter.line("const " & stored & " = " & value & ";")
        arguments[index] =
          if emitter.typescript and child.kind == wekCheck:
            "(" & stored & " as any)" # validated by the checked entry
          else: stored
      for i, child in expr.children:
        if arguments[i].len == 0: arguments[i] = emitter.emitExpr(child)
    else:
      for i, child in expr.children:
        let argument = emitter.emitExpr(child)
        if expr.external:
          arguments.add validatorName(expr.paramTypes[i]) & "(" & argument &
            ", " & jsString(expr.text & " JS argument " & $(i + 1)) & ")"
        else:
          arguments.add argument
    var call = expr.text & "(" & arguments.join(", ") & ")"
    if expr.immutable: call = "new GeneStream(" & call & ")"
    if expr.boolValue: call = "await " & call
    if expr.external or expr.immutable or expr.typ.kind == wtkStream:
      validatorName(expr.typ) & "(" & call & ", " &
        jsString(expr.text & " JS return") & ")"
    else:
      call
  of wekBuiltin:
    var arguments: seq[string]
    for child in expr.children: arguments.add emitter.emitExpr(child)
    case expr.text
    of "error_message": "$gene_error_text(" & arguments[0] & ")"
    of "any_message":
      "$gene_any_message(" & arguments[0] & (if expr.boolValue: ", true" else: "") & ")"
    of "namespace_lookup": "$gene_namespace_lookup(" & arguments.join(", ") & ")"
    of "str/join": arguments[0] & ".join(" & (if arguments.len == 1: "\"\"" else: arguments[1]) & ")"
    of "str/split": arguments[0] & ".split(" & arguments[1] & ")"
    of "str/trim": arguments[0] & ".trim()"
    of "str/empty?": "(" & arguments[0] & ".length === 0)"
    of "str/byte_size": "BigInt($gene_str_to_utf8(" & arguments[0] & ").length)"
    of "str/slice_bytes": "$gene_str_slice_bytes(" & arguments.join(", ") & ")"
    of "str/lower": "$gene_ascii_lower(" & arguments[0] & ")"
    of "str/upper": "$gene_ascii_upper(" & arguments[0] & ")"
    of "str/starts_with?": arguments[0] & ".startsWith(" & arguments[1] & ")"
    of "str/ends_with?": arguments[0] & ".endsWith(" & arguments[1] & ")"
    of "str/contains?": arguments[0] & ".includes(" & arguments[1] & ")"
    of "str/to_utf8": "$gene_str_to_utf8(" & arguments[0] & ")"
    of "str/from_utf8": "$gene_str_from_utf8(" & arguments[0] & ")"
    of "url/encode_component": "encodeURIComponent(" & arguments[0] & ")"
    of "url/decode_component": "decodeURIComponent(" & arguments[0] & ")"
    of "html/escape", "html/attr_escape":
      "$gene_html_escape(" & arguments[0] & ")"
    of "json/parse": "$gene_json_parse(" & arguments[0] & ")"
    of "json/stringify":
      let indentArg = if arguments.len > 1: arguments[1] else: ""
      let omitArg = if expr.boolValue: "true" else: "false"
      if indentArg.len > 0:
        "$gene_json_stringify(" & arguments[0] & ", " & omitArg & ", " &
          indentArg & ")"
      elif expr.boolValue:
        "$gene_json_stringify(" & arguments[0] & ", true)"
      else:
        "$gene_json_stringify(" & arguments[0] & ")"
    # gene/math lowers straight to `Math`, which is where the semantics were
    # borrowed from: the VM's floor/ceil/round follow C and JS rather than
    # rounding to an integer type, so the two backends agree by construction
    # instead of by a translation layer that could drift.
    of "math/floor": "Math.floor(" & arguments[0] & ")"
    of "math/ceil": "Math.ceil(" & arguments[0] & ")"
    of "math/trunc": "Math.trunc(" & arguments[0] & ")"
    # JS Math.round breaks ties toward +Infinity; the VM's rounds half away
    # from zero. They differ only on negative halves (-2.5), and agreeing with
    # the VM is what the conformance suite is for.
    of "math/round": "$gene_math_round(" & arguments[0] & ")"
    of "math/abs": "Math.abs(" & arguments[0] & ")"
    of "math/sign": "Math.sign(" & arguments[0] & ")"
    of "math/sqrt": "$gene_math_sqrt(" & arguments[0] & ")"
    of "math/exp": "$gene_math_unary(" & arguments[0] & ", \"math/exp\", Math.exp)"
    of "math/log": "$gene_math_log(" & arguments[0] & ", \"math/log\", Math.log)"
    of "math/log2": "$gene_math_log(" & arguments[0] & ", \"math/log2\", Math.log2)"
    of "math/log10":
      "$gene_math_log(" & arguments[0] & ", \"math/log10\", Math.log10)"
    of "math/sin": "$gene_math_unary(" & arguments[0] & ", \"math/sin\", Math.sin)"
    of "math/cos": "$gene_math_unary(" & arguments[0] & ", \"math/cos\", Math.cos)"
    of "math/tan": "$gene_math_unary(" & arguments[0] & ", \"math/tan\", Math.tan)"
    of "math/asin": "$gene_math_arc(" & arguments[0] & ", \"math/asin\", Math.asin)"
    of "math/acos": "$gene_math_arc(" & arguments[0] & ", \"math/acos\", Math.acos)"
    of "math/atan": "Math.atan(" & arguments[0] & ")"
    of "math/atan2": "Math.atan2(" & arguments[0] & ", " & arguments[1] & ")"
    of "math/pow": "$gene_math_pow(" & arguments[0] & ", " & arguments[1] & ")"
    of "math/hypot":
      "$gene_math_binary(" & arguments[0] & ", " & arguments[1] &
        ", \"math/hypot\", Math.hypot)"
    of "math/min": "Math.min(" & arguments[0] & ", " & arguments[1] & ")"
    of "math/max": "Math.max(" & arguments[0] & ", " & arguments[1] & ")"
    of "math/clamp":
      "$gene_math_clamp(" & arguments[0] & ", " & arguments[1] & ", " &
        arguments[2] & ")"
    of "buffer": "new " & jsTypedArrayName(expr.keys[0]) & "(" &
      "$gene_buffer_length(" & arguments[0] & "))"
    of webBitFolded:
      for i, spread in expr.patterns:
        if spread.boolVal: arguments[i] = "..." & arguments[i]
      "$gene_bit_" & expr.text[4 .. ^1] & "(" & arguments.join(", ") & ")"
    of webBitUnary, webBitIndexed:
      "$gene_bit_" & expr.text[4 .. ^1].strip(chars = {'?'}) & "(" &
        arguments.join(", ") & ")"
    of "to_int": "$gene_to_int(" & arguments[0] & ")"
    of "to_str": "$gene_to_str(" & arguments.join(", ") & ")"
    # Widening needs no guard: `Number` on a bigint is exact below 2^53 and the
    # nearest double above it, which is what the VM's `float64(intVal)` does.
    of "to_float": "Number(" & arguments[0] & ")"
    of "absent?": "(" & arguments[0] & " == null)"
    of "present?": "(" & arguments[0] & " != null)"
    of "leaf?": "$gene_leaf(" & arguments[0] & ")"
    of "console/log": "console.log(" & arguments[0] & ")"
    of "console/warn": "console.warn(" & arguments[0] & ")"
    of "console/error": "console.error(" & arguments[0] & ")"
    of "dom/element": "$gene_dom_element(" & arguments[0] & ")"
    of "dom/create_element": "document.createElement(" & arguments[0] & ")"
    of "dom/create_text": "document.createTextNode(" & arguments[0] & ")"
    of "dom/append":
      let parent = if emitter.typescript: "(" & arguments[0] & " as Node)" else: arguments[0]
      let child = if emitter.typescript: "(" & arguments[1] & " as Node)" else: arguments[1]
      "(" & parent & ".appendChild(" & child & "), undefined)"
    of "dom/insert_at":
      "$gene_dom_insert_at(" & arguments.join(", ") & ")"
    of "dom/remove":
      let child = if emitter.typescript: "(" & arguments[0] & " as Node)" else: arguments[0]
      "(" & child & ".parentNode?.removeChild(" & child & "), undefined)"
    of "dom/remove_attribute":
      let element = if emitter.typescript: "(" & arguments[0] & " as Element)" else: arguments[0]
      "(" & element & ".removeAttribute(" & arguments[1] & "), undefined)"
    of "dom/set_style":
      let element = if emitter.typescript: "(" & arguments[0] & " as HTMLElement)" else: arguments[0]
      "(" & element & ".style.setProperty(" & arguments[1] & ", " & arguments[2] & "), undefined)"
    of "dom/set_text":
      let node = if emitter.typescript: "(" & arguments[0] & " as Node)" else: arguments[0]
      "(" & node & ".textContent = " & arguments[1] & ", undefined)"
    of "dom/set_attribute":
      let element = if emitter.typescript: "(" & arguments[0] & " as Element)" else: arguments[0]
      "(" & element & ".setAttribute(" & arguments[1] & ", " & arguments[2] & "), undefined)"
    of "dom/clear", "dom/focus", "dom/scroll_end", "dom/near_end",
       "dom/scroll_top", "dom/scroll_height", "dom/set_scroll_top":
      let element = if emitter.typescript:
        "(" & arguments[0] & " as HTMLElement)" else: arguments[0]
      case expr.text
      of "dom/clear": "(" & element & ".replaceChildren(), undefined)"
      of "dom/focus": "(" & element & ".focus(), undefined)"
      of "dom/scroll_end":
        "(" & element & ".scrollTop = " & element & ".scrollHeight, undefined)"
      of "dom/scroll_top": element & ".scrollTop"
      of "dom/scroll_height": element & ".scrollHeight"
      of "dom/set_scroll_top":
        "(" & element & ".scrollTop = " & arguments[1] & ", undefined)"
      else:
        "(" & element & ".scrollHeight - " & element & ".scrollTop - " &
          element & ".clientHeight <= " & arguments[1] & ")"
    of "dom/input_value", "dom/set_input_value":
      let element = if emitter.typescript:
        "(" & arguments[0] & " as HTMLInputElement | HTMLTextAreaElement)"
        else: arguments[0]
      if expr.text == "dom/input_value": element & ".value"
      else: "(" & element & ".value = " & arguments[1] & ", undefined)"
    of "dom/text":
      let node = if emitter.typescript: "(" & arguments[0] & " as Node)" else: arguments[0]
      "(" & node & ".textContent ?? \"\")"
    of "dom/set_class":
      let node = if emitter.typescript: "(" & arguments[0] & " as Element)" else: arguments[0]
      "(" & node & ".classList.toggle(" & arguments[1] & ", " &
        arguments[2] & "), undefined)"
    of "dom/window": "window"
    of "dom/active_element": "(document.activeElement ?? document.body)"
    of "dom/body": "document.body"
    of "dom/connected?":
      let node = if emitter.typescript: "(" & arguments[0] & " as Node)" else: arguments[0]
      node & ".isConnected"
    of "dom/contains?":
      let node = if emitter.typescript: "(" & arguments[0] & " as Node)" else: arguments[0]
      let child = if emitter.typescript: "(" & arguments[1] & " as Node)" else: arguments[1]
      node & ".contains(" & child & ")"
    of "dom/set_inert":
      let node = if emitter.typescript: "(" & arguments[0] & " as HTMLElement)" else: arguments[0]
      "(" & node & ".inert = " & arguments[1] & ", undefined)"
    of "dom/focusables":
      let node = if emitter.typescript: "(" & arguments[0] & " as Element)" else: arguments[0]
      "Array.from(" & node & ".querySelectorAll('button, input, select, textarea, a[href], [tabindex]')).filter(el => !el.hasAttribute('disabled') && el.getAttribute('tabindex') !== '-1' && el.getClientRects().length > 0)"
    of "browser/origin": "window.location.origin"
    of "browser/hash": "window.location.hash"
    of "browser/search": "window.location.search"
    of "browser/request_id": "crypto.randomUUID()"
    of "browser/platform":
      # navigator.userAgentData is not in TypeScript's DOM library yet.
      let agent = if emitter.typescript: "(navigator as any)" else: "navigator"
      "(typeof navigator === \"undefined\" ? \"\" : String(" & agent &
        ".userAgentData?.platform ?? navigator.platform ?? \"\"))"
    of "browser/load_module":
      "(import(" & arguments[0] & ").then(" & arguments[1] &
        ", $gene_load_error => " & arguments[2] &
        "(String($gene_load_error?.message ?? $gene_load_error))), undefined)"
    of "browser/replace_url":
      "(history.replaceState(null, \"\", " & arguments[0] & "), undefined)"
    of "browser/push_url":
      "(history.pushState(null, \"\", " & arguments[0] & "), undefined)"
    of "browser/copy": "$gene_clipboard_copy(" & arguments.join(", ") & ")"
    of "session_storage/get": "$gene_session_storage_get(" & arguments[0] & ")"
    of "session_storage/set": "$gene_session_storage_set(" & arguments.join(", ") & ")"
    of "session_storage/remove": "$gene_session_storage_remove(" & arguments[0] & ")"
    of "dom/focused?":
      let element = if emitter.typescript:
        "(" & arguments[0] & " as Element)" else: arguments[0]
      "(" & element & ".ownerDocument?.activeElement === " & arguments[0] & ")"
    of "event/shift_key", "event/ctrl_key", "event/alt_key", "event/meta_key",
       "event/repeat", "event/is_composing":
      let event = if emitter.typescript:
        "(" & arguments[0] & " as KeyboardEvent)" else: arguments[0]
      let property = case expr.text
        of "event/shift_key": "shiftKey"
        of "event/ctrl_key": "ctrlKey"
        of "event/alt_key": "altKey"
        of "event/meta_key": "metaKey"
        of "event/repeat": "repeat"
        else: "isComposing"
      "Boolean(" & event & "." & property & ")"
    of "browser/visible?": "(document.visibilityState === \"visible\")"
    of "dom/inner_width": "window.innerWidth"
    of "dom/style_value":
      let element = if emitter.typescript: "(" & arguments[0] & " as Element)" else: arguments[0]
      "getComputedStyle(" & element & ").getPropertyValue(" & arguments[1] & ").trim()"
    of "dom/inner_height": "window.innerHeight"
    of "dom/rect_left": "$gene_dom_rect(" & arguments[0] & ", \"left\")"
    of "dom/rect_top": "$gene_dom_rect(" & arguments[0] & ", \"top\")"
    of "dom/rect_width": "$gene_dom_rect(" & arguments[0] & ", \"width\")"
    of "dom/rect_height": "$gene_dom_rect(" & arguments[0] & ", \"height\")"
    of "event/code": "$gene_event_str(" & arguments[0] & ", \"code\")"
    of "event/key": "$gene_event_str(" & arguments[0] & ", \"key\")"
    of "event/button": "$gene_event_num(" & arguments[0] & ", \"button\")"
    of "event/client_x": "$gene_event_num(" & arguments[0] & ", \"clientX\")"
    of "event/client_y": "$gene_event_num(" & arguments[0] & ", \"clientY\")"
    of "event/delta_y": "$gene_event_num(" & arguments[0] & ", \"deltaY\")"
    # Pointer motion since the previous event, which is what a look control
    # needs: absolute coordinates stop changing once the pointer is locked or
    # reaches a screen edge, and a drag-look built on them sticks there.
    of "event/movement_x": "$gene_event_num(" & arguments[0] & ", \"movementX\")"
    of "event/movement_y": "$gene_event_num(" & arguments[0] & ", \"movementY\")"
    of "frame/request": "(requestAnimationFrame(" & arguments[0] & "), undefined)"
    of "time/now": "performance.now()"
    # Argument order flips: Gene reads "after this long, do this", `setTimeout`
    # takes the callback first.
    of "time/after":
      "(setTimeout(" & arguments[1] & ", " & arguments[0] & "), undefined)"
    of "time/sleep":
      "new GeneTask(new Promise((resolve) => setTimeout(resolve, " &
        arguments[0] & ")))"
    of "storage/get": "localStorage.getItem(" & arguments[0] & ")"
    of "storage/set":
      "(localStorage.setItem(" & arguments[0] & ", " & arguments[1] & "), undefined)"
    of "image/load":
      "$gene_image_load(" & arguments[0] & ", " & arguments[1] & ")"
    of "files/from_input": "$gene_files_input(" & arguments[0] & ")"
    of "files/from_event": "$gene_files_event(" & arguments[0] & ")"
    of "files/name": "$gene_file(" & arguments[0] & ").name"
    of "files/mime": "$gene_file(" & arguments[0] & ").type"
    of "files/size": "BigInt($gene_file(" & arguments[0] & ").size)"
    of "files/read_base64": "$gene_file_read(" & arguments.join(", ") & ")"
    of "files/cancel": "$gene_file_cancel(" & arguments[0] & ")"
    # --- WebSocket ---
    of "ws/connect": "$gene_ws_connect(" & arguments[0] & ")"
    of "ws/connect_protocol":
      "$gene_ws_connect_protocol(" & arguments[0] & ", " & arguments[1] & ")"
    of "ws/on_open":
      "$gene_ws_on(" & arguments[0] & ", \"open\", " & arguments[1] & ")"
    of "ws/on_close":
      "$gene_ws_on(" & arguments[0] & ", \"close\", " & arguments[1] & ")"
    of "ws/on_text":
      "$gene_ws_on_text(" & arguments[0] & ", " & arguments[1] & ")"
    of "ws/on_bytes":
      "$gene_ws_on_bytes(" & arguments[0] & ", " & arguments[1] & ")"
    of "ws/send":
      "$gene_ws_send(" & arguments[0] & ", " & arguments[1] & ")"
    of "ws/send_bytes":
      "$gene_ws_send(" & arguments[0] & ", " & arguments[1] & ")"
    of "ws/close": "$gene_ws_close(" & arguments[0] & ")"
    of "ws/open?": "$gene_ws_open(" & arguments[0] & ")"
    of "ws/buffered": "$gene_ws_buffered(" & arguments[0] & ")"
    # --- WebGL2 ---
    # Enum arguments were resolved to constant names during analysis and live
    # in `expr.keys`; they are read from the context object here, which is
    # where WebGL defines them.
    of "gl/context": "$gene_gl_context(" & arguments[0] & ")"
    of "gl/viewport":
      arguments[0] & ".viewport(" & arguments[1] & ", " & arguments[2] &
        ", " & arguments[3] & ", " & arguments[4] & ")"
    of "gl/clear_color":
      arguments[0] & ".clearColor(" & arguments[1] & ", " & arguments[2] &
        ", " & arguments[3] & ", " & arguments[4] & ")"
    of "gl/clear":
      arguments[0] & ".clear(" & arguments[0] & ".COLOR_BUFFER_BIT | " &
        arguments[0] & ".DEPTH_BUFFER_BIT)"
    of "gl/enable":
      arguments[0] & ".enable(" & arguments[0] & "." & expr.keys[0] & ")"
    of "gl/disable":
      arguments[0] & ".disable(" & arguments[0] & "." & expr.keys[0] & ")"
    of "gl/depth_func":
      arguments[0] & ".depthFunc(" & arguments[0] & "." & expr.keys[0] & ")"
    of "gl/cull_face":
      arguments[0] & ".cullFace(" & arguments[0] & "." & expr.keys[0] & ")"
    of "gl/generate_mipmap":
      arguments[0] & ".generateMipmap(" & arguments[0] & "." & expr.keys[0] & ")"
    of "gl/create_buffer":
      "$gene_gl_require(" & arguments[0] & ".createBuffer(), \"gl/create_buffer\")"
    of "gl/bind_buffer":
      arguments[0] & ".bindBuffer(" & arguments[0] & "." & expr.keys[0] &
        ", " & arguments[2] & ")"
    of "gl/buffer_data":
      # children are (context, data); target and usage came through `keys`.
      arguments[0] & ".bufferData(" & arguments[0] & "." & expr.keys[0] &
        ", " & arguments[1] & ", " & arguments[0] & "." & expr.keys[1] & ")"
    of "gl/create_shader":
      "$gene_gl_require(" & arguments[0] & ".createShader(" & arguments[0] & "." & expr.keys[0] & "), \"gl/create_shader\")"
    of "gl/shader_source":
      arguments[0] & ".shaderSource(" & arguments[1] & ", " & arguments[2] & ")"
    of "gl/compile_shader":
      arguments[0] & ".compileShader(" & arguments[1] & ")"
    of "gl/shader_compiled?":
      arguments[0] & ".getShaderParameter(" & arguments[1] & ", " &
        arguments[0] & ".COMPILE_STATUS) === true"
    of "gl/shader_log":
      "(" & arguments[0] & ".getShaderInfoLog(" & arguments[1] & ") ?? \"\")"
    of "gl/create_program":
      "$gene_gl_require(" & arguments[0] & ".createProgram(), \"gl/create_program\")"
    of "gl/attach_shader":
      arguments[0] & ".attachShader(" & arguments[1] & ", " & arguments[2] & ")"
    of "gl/link_program": arguments[0] & ".linkProgram(" & arguments[1] & ")"
    of "gl/use_program": arguments[0] & ".useProgram(" & arguments[1] & ")"
    of "gl/program_linked?":
      arguments[0] & ".getProgramParameter(" & arguments[1] & ", " &
        arguments[0] & ".LINK_STATUS) === true"
    of "gl/program_log":
      "(" & arguments[0] & ".getProgramInfoLog(" & arguments[1] & ") ?? \"\")"
    of "gl/attrib_location":
      arguments[0] & ".getAttribLocation(" & arguments[1] & ", " &
        arguments[2] & ")"
    of "gl/enable_attrib":
      arguments[0] & ".enableVertexAttribArray(" & arguments[1] & ")"
    of "gl/attrib_pointer":
      arguments[0] & ".vertexAttribPointer(" & arguments[1] & ", " &
        arguments[2] & ", " & arguments[0] & "." & expr.keys[0] & ", " &
        arguments[4] & ", " & arguments[5] & ", " & arguments[6] & ")"
    of "gl/uniform_location":
      "$gene_gl_require(" & arguments[0] & ".getUniformLocation(" & arguments[1] & ", " & arguments[2] & "), \"gl/uniform_location\")"
    of "gl/uniform_f":
      arguments[0] & ".uniform1f(" & arguments[1] & ", " & arguments[2] & ")"
    of "gl/uniform_i":
      arguments[0] & ".uniform1i(" & arguments[1] & ", " & arguments[2] & ")"
    of "gl/uniform_3f":
      arguments[0] & ".uniform3f(" & arguments[1] & ", " & arguments[2] &
        ", " & arguments[3] & ", " & arguments[4] & ")"
    of "gl/uniform_matrix4":
      arguments[0] & ".uniformMatrix4fv(" & arguments[1] & ", false, " &
        arguments[2] & ")"
    of "gl/create_vertex_array":
      "$gene_gl_require(" & arguments[0] & ".createVertexArray(), \"gl/create_vertex_array\")"
    of "gl/bind_vertex_array":
      arguments[0] & ".bindVertexArray(" & arguments[1] & ")"
    of "gl/create_texture":
      "$gene_gl_require(" & arguments[0] & ".createTexture(), \"gl/create_texture\")"
    of "gl/bind_texture":
      arguments[0] & ".bindTexture(" & arguments[0] & "." & expr.keys[0] &
        ", " & arguments[2] & ")"
    of "gl/tex_image_2d":
      arguments[0] & ".texImage2D(" & arguments[0] & "." & expr.keys[0] &
        ", 0, " & arguments[0] & ".RGBA, " & arguments[0] & ".RGBA, " &
        arguments[0] & ".UNSIGNED_BYTE, " & arguments[2] & ")"
    of "gl/tex_parameter":
      arguments[0] & ".texParameteri(" & arguments[0] & "." & expr.keys[0] &
        ", " & arguments[0] & "." & expr.keys[1] & ", " & arguments[0] &
        "." & expr.keys[2] & ")"
    of "gl/draw_arrays":
      arguments[0] & ".drawArrays(" & arguments[0] & "." & expr.keys[0] &
        ", " & arguments[2] & ", " & arguments[3] & ")"
    of "gl/draw_elements":
      arguments[0] & ".drawElements(" & arguments[0] & "." & expr.keys[0] &
        ", " & arguments[2] & ", " & arguments[0] & "." & expr.keys[1] &
        ", " & arguments[4] & ")"
    of "audio/context": "$gene_audio_context()"
    of "audio/resume": "$gene_audio_resume(" & arguments[0] & ")"
    of "audio/capture_open_raw":
      "$gene_audio_capture_open(" & arguments.join(", ") & ", false)"
    of "audio/capture_open", "audio/capture_finish", "audio/capture_close",
       "audio/player_open", "audio/player_push", "audio/player_fade_stop",
       "audio/player_on_start", "audio/player_on_drain", "audio/player_queued_ms",
       "audio/player_played_bytes":
      "$gene_" & expr.text.replace("/", "_") & "(" & arguments.join(", ") & ")"
    of "audio/close": "$gene_audio_close(" & arguments[0] & ")"
    of "speech/recognizer_available?": "$gene_speech_recognizer_available()"
    of "speech/synth_available?": "$gene_speech_synth_available()"
    of "speech/voices": "$gene_speech_voices()"
    of "speech/recognize_start": "$gene_speech_recognize_start(" & arguments.join(", ") & ")"
    of "speech/recognize_stop": "$gene_speech_recognize_stop(" & arguments[0] & ")"
    of "speech/recognize_abort": "$gene_speech_recognize_abort(" & arguments[0] & ")"
    of "speech/speak": "$gene_speech_speak(" & arguments.join(", ") & ")"
    of "speech/cancel": "$gene_speech_cancel()"
    of "audio/tone":
      "$gene_audio_tone(" & arguments[0] & ", " & arguments[1] & ", " &
        arguments[2] & ", " & arguments[3] & ")"
    of "audio/noise":
      "$gene_audio_noise(" & arguments[0] & ", " & arguments[1] & ", " &
        arguments[2] & ")"
    of "canvas/context": "$gene_canvas_context(" & arguments[0] & ")"
    of "canvas/set_size":
      "$gene_canvas_set_size(" & arguments[0] & ", " & arguments[1] & ", " &
        arguments[2] & ")"
    of "canvas/width": "$gene_canvas_dim(" & arguments[0] & ", \"width\")"
    of "canvas/height": "$gene_canvas_dim(" & arguments[0] & ", \"height\")"
    of "canvas/set_fill": "(" & arguments[0] & ".fillStyle = " & arguments[1] & ", undefined)"
    of "canvas/set_stroke": "(" & arguments[0] & ".strokeStyle = " & arguments[1] & ", undefined)"
    of "canvas/set_line_width": "(" & arguments[0] & ".lineWidth = " & arguments[1] & ", undefined)"
    of "canvas/set_smoothing":
      "(" & arguments[0] & ".imageSmoothingEnabled = " & arguments[1] & ", undefined)"
    of "canvas/fill_rect":
      arguments[0] & ".fillRect(" & arguments[1 .. 4].join(", ") & ")"
    of "canvas/stroke_rect":
      arguments[0] & ".strokeRect(" & arguments[1 .. 4].join(", ") & ")"
    of "canvas/clear_rect":
      arguments[0] & ".clearRect(" & arguments[1 .. 4].join(", ") & ")"
    of "canvas/linear_gradient":
      arguments[0] & ".createLinearGradient(" & arguments[1 .. 4].join(", ") & ")"
    of "canvas/add_color_stop":
      "(" & arguments[0] & ".addColorStop(" & arguments[1] & ", " &
        arguments[2] & "), undefined)"
    of "canvas/set_fill_gradient":
      "(" & arguments[0] & ".fillStyle = " & arguments[1] & ", undefined)"
    of "canvas/draw_image":
      arguments[0] & ".drawImage(" & arguments[1 .. 9].join(", ") & ")"
    of "dom/prevent_default": "$gene_dom_prevent_default(" & arguments[0] & ")"
    of "dom/stop_propagation": "$gene_dom_stop_propagation(" & arguments[0] & ")"
    of "http/get":
      "$gene_http_request(\"GET\", " & arguments[0] & ", null, " &
        arguments[1] & ")"
    of "http/post_form":
      "$gene_http_request(\"POST\", " & arguments[0] & ", " & arguments[1] &
        ", " & arguments[2] & ")"
    of "http/request": "$gene_http_result(" & arguments.join(", ") & ")"
    of "size": "$gene_size(" & arguments[0] & ")"
    of "list_size", "list_empty?", "map_size", "map_empty?":
      var input = arguments[0]
      if expr.boolValue:
        let saved = emitter.temp()
        emitter.line("const " & saved & " = " & input & ";")
        input = saved
      let count = case expr.text
        of "list_size": "BigInt(" & input & ".length)"
        of "list_empty?": "(" & input & ".length === 0)"
        of "map_size": "$gene_map_size(" & input & ")"
        else: "($gene_map_size(" & input & ") === 0n)"
      if expr.boolValue: "(" & input & " == null ? " & input & " : " & count & ")"
      else: count
    of "map_map": "$gene_stream_map(" & arguments[0] & ", " & arguments[1] & ")"
    of "map_filter_map": "$gene_stream_map(" & arguments[0] & ", " & arguments[1] & ", true)"
    of "map_filter": "$gene_stream_filter(" & arguments[0] & ", " & arguments[1] & ")"
    of "map_each": "$gene_stream_each(" & arguments[0] & ", " & arguments[1] & ")"
    of "node/head": arguments[0] & ".head"
    of "node/props": arguments[0] & ".props"
    of "node/body": arguments[0] & ".body"
    of "delete": "$gene_delete(" & arguments[0] & ", " & arguments[1] & ")"
    of "to_stream": "new GeneStream(" & arguments[0] & ".slice()[Symbol.iterator]())"
    of "map": "$gene_stream_map(" & arguments[0] & ", " & arguments[1] & ")"
    of "filter_map": "$gene_stream_map(" & arguments[0] & ", " & arguments[1] & ", true)"
    of "filter": "$gene_stream_filter(" & arguments[0] & ", " & arguments[1] & ")"
    of "take": "$gene_stream_take(" & arguments[0] & ", " & arguments[1] & ")"
    of "into": "$gene_stream_into(" & arguments[0] & ", " & arguments[1] & ")"
    of "each": "$gene_stream_each(" & arguments[0] & ", " & arguments[1] & ")"
    else: raise newException(WebProfileError,
      "internal portable stdlib emitter gap: " & expr.text)
  of wekCheck:
    validatorName(expr.typ) & "(" & emitter.emitExpr(expr.children[0]) &
      ", \"typed boundary\")"
  of wekBinary:
    var (left, right) = emitter.emitOperands(expr.children[0], expr.children[1])
    if expr.text in ["==", "!="] and comparisonNeedsHelper(expr.text,
        expr.children[0].typ, expr.children[1].typ):
      (if expr.text == "!=": "!" else: "") &
        "$gene_equal(" & left & ", " & right & ")"
    elif expr.text == "same?" and comparisonNeedsHelper("same?",
        expr.children[0].typ, expr.children[1].typ):
      "$gene_same(" & left & ", " & right & ")"
    else:
      let op =
        if expr.text == "==": "==="
        elif expr.text == "!=": "!=="
        elif expr.text == "same?": "==="
        elif expr.text == "//": "%" # Gene `//` is the truncated remainder.
        else: expr.text
      # `/` truncates for two Ints (bigint division already does) and `//` is
      # the truncated remainder, but both raise the VM's Gene error on a zero
      # divisor instead of returning Infinity or throwing a JS RangeError.
      let guarded =
        if expr.text in ["/", "//"]: divisorGuard(expr.typ) & "(" & right & ")"
        else: right
      "(" & left & " " & op & " " & guarded & ")"
  of wekNot:
    "!" & emitter.truthyExpr(emitter.emitExpr(expr.children[0]))
  of wekIf:
    let condition = emitter.emitExpr(expr.children[0])
    let guard = emitter.truthyExpr(condition)
    let target = emitter.temp()
    emitter.line("let " & target & ";")
    emitter.line("if " & guard & " {")
    inc emitter.indent
    let yes = emitter.emitExpr(expr.children[1])
    emitter.line(target & " = " & yes & ";")
    dec emitter.indent
    emitter.line("} else {")
    inc emitter.indent
    let no = emitter.emitExpr(expr.children[2])
    emitter.line(target & " = " & no & ";")
    dec emitter.indent
    emitter.line("}")
    target
  of wekIfPresent:
    let tested = emitter.temp()
    emitter.line("const " & tested & " = " & emitter.emitExpr(expr.children[0]) & ";")
    let target = emitter.temp()
    emitter.line("let " & target & ";")
    emitter.line("if (" & tested & " != null) {")
    inc emitter.indent
    emitter.line("let " & expr.text &
      (if emitter.typescript: ": " & tsType(withoutAbsent(expr.children[0].typ)) else: "") &
      " = " & tested & ";")
    let yes = emitter.emitExpr(expr.children[1])
    emitter.line(target & " = " & yes & ";")
    dec emitter.indent
    emitter.line("} else {")
    inc emitter.indent
    let no = emitter.emitExpr(expr.children[2])
    emitter.line(target & " = " & no & ";")
    dec emitter.indent
    emitter.line("}")
    target
  of wekAnd, wekOr, wekCoalesce:
    let left = emitter.emitExpr(expr.children[0])
    let target = emitter.temp()
    emitter.line("let " & target & " = " & left & ";")
    let condition = case expr.kind
      of wekAnd: truthy(target, emitter.typescript)
      of wekOr: "!" & truthy(target, emitter.typescript)
      else: target & " == null"
    emitter.line("if (" & condition & ") {")
    inc emitter.indent
    let right = emitter.emitExpr(expr.children[1])
    emitter.line(target & " = " & right & ";")
    dec emitter.indent
    emitter.line("}")
    target
  of wekDo:
    if expr.boolValue:
      let target = emitter.temp()
      emitter.line("let " & target & ";")
      emitter.line("{")
      inc emitter.indent
      for i in 0 ..< expr.children.high:
        let value = emitter.emitExpr(expr.children[i])
        emitter.line("void " & value & ";")
      let value = emitter.emitExpr(expr.children[^1])
      emitter.line(target & " = " & value & ";")
      dec emitter.indent
      emitter.line("}")
      return target
    for i in 0 ..< expr.children.high:
      let value = emitter.emitExpr(expr.children[i])
      emitter.line("void " & value & ";")
    emitter.emitExpr(expr.children[^1])
  of wekBind:
    let value = emitter.emitExpr(expr.children[0])
    if expr.patterns.len == 0:
      emitter.line(emitter.bindingTarget(expr.text, expr.mutable, expr.typ) & " = " & value & ";")
      expr.text
    else:
      let target = emitter.temp()
      emitter.line("const " & target & " = " & value & ";")
      var declarations: seq[string]
      let patternScope = if expr.patternScopes.len > 0: expr.patternScopes[0] else: nil
      let condition = emitter.emitPattern(expr.patterns[0], target, declarations,
                                          patternScope, expr.mutable)
      emitter.line("if (!(" & condition & ")) throw $gene_match_failure(" & target & ");")
      for declaration in declarations: emitter.line(declaration)
      target
  of wekSet:
    let value = emitter.emitExpr(expr.children[0])
    emitter.line(expr.text & " = " & value & ";")
    expr.text
  of wekWhile:
    emitter.line("while (true) {")
    inc emitter.indent
    let condition = emitter.emitExpr(expr.children[0])
    emitter.line("if (!" & emitter.truthyExpr(condition) & ") break;")
    let body = emitter.emitExpr(expr.children[1])
    if expr.children[1].typ.kind != wtkNever: emitter.line("void " & body & ";")
    dec emitter.indent
    emitter.line("}")
    "null"
  of wekLoop:
    emitter.line("while (true) {")
    inc emitter.indent
    let body = emitter.emitExpr(expr.children[0])
    if expr.children[0].typ.kind != wtkNever: emitter.line("void " & body & ";")
    dec emitter.indent
    emitter.line("}")
    "null"
  of wekRepeat:
    let count = emitter.temp()
    emitter.line("const " & count & " = " & emitter.emitExpr(expr.children[0]) & ";")
    let index = emitter.temp()
    emitter.line("for (let " & index & " = 0n; " & index & " < " & count &
      "; " & index & "++) {")
    inc emitter.indent
    # The web profile's immutable index belongs to this iteration alone.
    if expr.text.len > 0: emitter.line("const " & expr.text & " = " & index & ";")
    let body = emitter.emitExpr(expr.children[1])
    if expr.children[1].typ.kind != wtkNever: emitter.line("void " & body & ";")
    dec emitter.indent
    emitter.line("}")
    "null"
  of wekFor:
    let itemName = if expr.text.len > 0: expr.text else: emitter.temp()
    let source = emitter.emitExpr(expr.children[0])
    let iterable = case expr.children[0].typ.kind
      of wtkPropMap: "$gene_prop_pairs(" & source & ")"
      of wtkMap: "Array.from(" & source & ", entry => [...entry])"
      of wtkList: "(" & source & ").slice()"
      of wtkNil: "(" & source & ", [])"
      else: source
    emitter.line("for (const " & itemName & " of " &
      iterable & ") {")
    inc emitter.indent
    if expr.text.len == 0:
      var declarations: seq[string]
      let condition = emitter.emitPattern(expr.patterns[0], itemName, declarations,
        if expr.patternScopes.len > 0: expr.patternScopes[0] else: nil)
      emitter.line("if (!(" & condition & ")) throw $gene_match_failure(" & itemName & ");")
      for declaration in declarations: emitter.line(declaration)
    let body = emitter.emitExpr(expr.children[1])
    if expr.children[1].typ.kind != wtkNever: emitter.line("void " & body & ";")
    dec emitter.indent
    emitter.line("}")
    "null"
  of wekBreak:
    emitter.line("break;")
    "undefined"
  of wekContinue:
    emitter.line("continue;")
    "undefined"
  of wekReturn:
    let returned = emitter.emitExpr(expr.children[0])
    if emitter.currentReturnType.isStatementType:
      emitter.line("void " & returned & ";")
      emitter.line("return " & statementUnit(emitter.currentReturnType) & ";")
    else:
      emitter.line("return " & returned & ";")
    "undefined"
  of wekFail:
    emitter.line("throw $gene_admit_error(" & emitter.emitExpr(expr.children[0]) & ");")
    "undefined"
  of wekMatch:
    let matched = emitter.temp()
    let target = emitter.temp()
    emitter.line("const " & matched & " = " & emitter.emitExpr(expr.children[0]) & ";")
    emitter.line("let " & target & ";")
    for i in 0 ..< expr.patterns.len:
      var declarations: seq[string]
      let condition = if expr.keys[i] == "else": "true"
                      else: emitter.emitPattern(expr.patterns[i], matched,
                                                declarations,
                                                if i < expr.patternScopes.len: expr.patternScopes[i] else: nil)
      emitter.line((if i == 0: "if" else: "else if") & " (" & condition & ") {")
      inc emitter.indent
      for declaration in declarations: emitter.line(declaration)
      let arm = emitter.emitExpr(expr.children[i + 1])
      emitter.line(target & " = " & arm & ";")
      dec emitter.indent
      emitter.line("}")
    if expr.keys.len == 0 or expr.keys[^1] != "else":
      emitter.line("else { throw $gene_match_failure(" & matched & "); }")
    target
  of wekPath:
    var current = emitter.emitExpr(expr.children[0])
    if "" in expr.keys:
      let base = emitter.temp()
      emitter.line("const " & base & " = " & current & ";")
      current = base
    var dynamicIndex = 1
    var segments: seq[string]
    for key in expr.keys:
      # An Int segment travels as a number, so a Map can reject it while a
      # name segment that happens to be digits stays a key.
      if key.len > 0: segments.add(if isNumericKey(key): key else: jsString(key))
      else:
        let captured = emitter.temp()
        emitter.line("const " & captured & " = " &
          emitter.emitExpr(expr.children[dynamicIndex]) & ";")
        segments.add captured
        inc dynamicIndex
    let direct = emitter.directRead(expr, current, segments)
    if direct.len > 0: direct
    else:
      for segment in segments:
        current = "$gene_get(" & current & ", " & segment & ")"
      current
  of wekSelector, wekPathOp, wekSetPath:
    emitter.emitPathExpr(expr)
  of wekMessage:
    if expr.children.len > 0:
      return "$gene_message_value(" & emitter.emitExpr(expr.children[0]) & ")"
    var params, args: seq[string]
    for i, typ in expr.paramTypes:
      let name = if i == 0: "$receiver" else: "$arg" & $i
      params.add name & (if emitter.typescript: ": " & tsType(typ) else: "")
      if i > 0: args.add name
    let receiver = if emitter.typescript: "($receiver as any)" else: "$receiver"
    let dispatch = receiver & "?.[" & expr.text & "]" &
      (if expr.defaultFactory.len > 0: " ?? " & expr.defaultFactory & "()" else: "")
    "$gene_message_value((" & params.join(", ") & ") => { const $method = " & dispatch &
      "; if (typeof $method !== \"function\") throw new $gene_message_fault(" &
      "{ _msg: \"no applicable message implementation\" }); return $method.call(" & receiver &
      (if args.len > 0: ", " & args.join(", ") else: "") & "); }, " & $expr.typ.requiredCallbackParams & ")"
  of wekSend:
    var receiver = emitter.emitExpr(expr.children[0])
    let superSend = receiver == "super"
    if expr.boolValue:
      let target = emitter.temp()
      let resultName = emitter.temp()
      emitter.line("const " & target & " = " & receiver & ";")
      emitter.line("let " & resultName & " = " & target & ";")
      emitter.line("if (" & target & " != null) {")
      inc emitter.indent
      var unguarded = WebExpr()
      unguarded[] = expr[]
      unguarded.boolValue = false
      unguarded.children = @[WebExpr(kind: wekBinding,
        typ: expr.children[0].typ, text: target, loc: expr.loc)]
      for i in 1 ..< expr.children.len: unguarded.children.add expr.children[i]
      let sent = emitter.emitExpr(unguarded)
      emitter.line(resultName & " = " & sent & ";")
      dec emitter.indent
      emitter.line("}")
      return resultName
    if superSend:
      receiver = "self"
    else:
      let saved = emitter.temp()
      emitter.line("const " & saved & " = " & receiver & ";")
      receiver = saved
    var arguments: seq[string]
    template emitArguments() =
      for i in 1 ..< expr.children.len:
        let argument = emitter.emitExpr(expr.children[i])
        let saved = emitter.temp()
        emitter.line("const " & saved & " = " & argument & ";")
        arguments.add saved
    if expr.eagerArguments:
      emitArguments()
    var resolvedMethod = ""
    if expr.keys.len == 1 or superSend:
      resolvedMethod = emitter.temp()
      let target = if superSend: mangleWebName(expr.children[0].typ.name) & ".prototype"
                   elif emitter.typescript: "(" & receiver & " as any)" else: receiver
      let member = if expr.keys.len > 0:
                     (if superSend: "[" else: "?.[") & expr.keys[0] & "]"
                   else: "." & expr.text
      emitter.line("const " & resolvedMethod & " = " & target & member &
        (if expr.defaultFactory.len > 0: " ?? " & expr.defaultFactory & "()" else: "") & ";")
      emitter.line("if (typeof " & resolvedMethod & " !== \"function\") throw new $gene_message_fault({ _msg: \"no applicable message implementation\" });")
    if not expr.eagerArguments:
      emitArguments()
    if resolvedMethod.len > 0:
      return resolvedMethod & ".call(" & receiver &
        (if arguments.len > 0: ", " & arguments.join(", ") else: "") & ")"
    # Lengths are Gene Int values on every backend. Numeric conversion is an
    # explicit, idempotent operation when a caller wants F64 arithmetic.
    if expr.keys.len == 0 and expr.children[0].typ != nil and expr.children[0].typ.kind == wtkStr:
      case expr.text
      of "split": return receiver & ".split(" & arguments[0] & ")"
      of "trim": return receiver & ".trim()"
      of "lower", "upper": return "$gene_ascii_" & expr.text & "(" & receiver & ")"
      of "empty?": return "(" & receiver & ".length === 0)"
      of "byte_size": return "BigInt($gene_str_to_utf8(" & receiver & ").length)"
      of "slice_bytes": return "$gene_str_slice_bytes(" & receiver & ", " & arguments.join(", ") & ")"
      of "to_utf8": return "$gene_str_to_utf8(" & receiver & ")"
      of "starts_with?": return receiver & ".startsWith(" & arguments[0] & ")"
      of "ends_with?": return receiver & ".endsWith(" & arguments[0] & ")"
      of "contains?": return receiver & ".includes(" & arguments[0] & ")"
      else: discard
    if expr.keys.len == 0 and expr.children[0].typ != nil and expr.children[0].typ.kind == wtkList:
      let target = if emitter.typescript: "(" & receiver & " as any[])"
                   else: receiver
      case expr.text
      of "get": return "$gene_at(" & target & ", " & arguments[0] & ")"
      of "join": return target & ".join(" & (if arguments.len == 0: "\"\"" else: arguments[0]) & ")"
      of "push": return "$gene_list_push(" & target & ", " & arguments[0] & ")"
      of "pop": return target & ".pop()"
      of "clear": return "(" & target & ".splice(0), null)"
      else: discard
    # Buffer messages lower to plain indexed access on the typed array. `get`
    # and `set` become `a[i]` and `a[i] = v` rather than method calls, which is
    # the point of choosing a typed array in the first place: the meshing loop
    # compiles to the same shape a hand-written renderer would use.
    if expr.children[0].typ != nil and expr.children[0].typ.kind == wtkBuffer:
      let target = if emitter.typescript: "(" & receiver & " as any)"
                   else: receiver
      let element = expr.children[0].typ.name
      case expr.text
      of "len": return "BigInt(" & target & ".length)"
      of "get":
        # `$gene_at`, not `target[i]`: a negative index counts from the end on
        # the VM (`readIndex`) and reads `undefined` in JS. Out of range yields
        # `undefined` from both, which is the same `VOID` the VM returns.
        let read = "$gene_at(" & target & ", " & arguments[0] & ")"
        # An integer buffer's elements are `Int`, which is `bigint` here, so the
        # read is converted on the way out. The float buffers are already F64
        # and convert nothing.
        return if bufferElementIsFloat(element): read
               else: "$gene_buffer_int_at(" & target & ", " & arguments[0] & ")"
      of "set":
        # Evaluate all call arguments before checking or mutating, and return
        # the checked input value like the VM rather than JavaScript's length
        # or an invented nil result.
        return "$gene_buffer_set(" & target & ", " & arguments[0] & ", " &
          arguments[1] & ", " & jsString(element) & ")"
      of "fill":
        if arguments.len == 3:
          return "$gene_buffer_fill(" & target & ", " & arguments[0] &
            ", " & jsString(element) & ", " & arguments[1] & ", " & arguments[2] & ")"
        return "$gene_buffer_fill(" & target & ", " & arguments[0] &
          ", " & jsString(element) & ")"
      of "copy_from":
        # `set` with a `subarray` view, which the spec requires to behave as a
        # move when the two share a buffer — the same overlap guarantee
        # `copyBufferItems` gives on the VM.
        if arguments.len == 4:
          return "$gene_buffer_copy(" & target & ", " & arguments.join(", ") & ")"
        return "$gene_buffer_copy(" & target & ", " & arguments[0] & ")"
      else: discard
    if expr.keys.len == 2 and expr.keys[1] == "$builtin":
      return expr.keys[0] & "(" & receiver &
        (if arguments.len > 0: ", " & arguments.join(", ") else: "") & ")"
    if expr.keys.len == 2 and expr.external:
      return expr.keys[1] & ".prototype[" & expr.keys[0] & "].call(" &
        receiver &
        (if arguments.len > 0: ", " & arguments.join(", ") else: "") & ")"
    let member = if expr.keys.len > 0: "[" & expr.keys[0] & "]"
                 else: "." & expr.text
    if expr.keys.len > 0 and emitter.typescript:
      receiver = "(" & receiver & " as any)"
    if expr.boolValue:
      let target = emitter.temp()
      emitter.line("const " & target & " = " & receiver & ";")
      "(" & target & " == null ? " & target & " : " & target & member &
        "(" & arguments.join(", ") & "))"
    else:
      receiver & member & "(" & arguments.join(", ") & ")"
  of wekNew:
    var arguments: seq[string]
    for child in expr.children: arguments.add emitter.emitExpr(child)
    if expr.boolValue:
      expr.text & ".$gene_new(" & arguments.join(", ") & ")"
    else:
      var fields: seq[string]
      for i in 0 ..< expr.propCount:
        let key = expr.keys[i]
        fields.add jsString(key) & ": " & arguments[i]
      var body: seq[string]
      for i in expr.propCount ..< arguments.len:
        body.add(if expr.children[i].kind == wekNil: "null" else: arguments[i])
      "new " & expr.text & "({" & fields.join(", ") & "}, [" &
        body.join(", ") & "], false, " &
        (if expr.immutable: "true" else: "false") & ")"
  of wekEnum:
    let slash = expr.text.find('/')
    let enumName = mangleWebName(expr.text[0 ..< slash])
    let variantName = mangleWebName(expr.text[slash + 1 .. ^1])
    if expr.children.len == 0:
      enumName & "." & variantName
    else:
      var arguments: seq[string]
      for child in expr.children: arguments.add emitter.emitExpr(child)
      enumName & "." & variantName & "(" & arguments.join(", ") & ")"
  of wekDomRender:
    "$gene_dom_render(" & emitter.emitExpr(expr.children[0]) & ")"
  of wekLambda:
    if expr.params.anyIt(it.optional) or expr.typ.checkedErrors:
      let target = emitter.temp()
      let arguments = emitter.temp()
      emitter.line("const " & target & " = (..." & arguments &
        (if emitter.typescript: ": any[]" else: "") & ")" &
        (if emitter.typescript: ": " & tsType(expr.typ.returnType) else: "") & " => {")
      inc emitter.indent
      for i, param in expr.params:
        emitter.line("let " & param.emittedName & (if emitter.typescript: ": any" else: "") &
          " = " & arguments & "[" & $i & "];")
      emitter.beginWebErrorGuard(expr.typ.checkedErrors)
      emitter.emitFixedParameterBindings(expr.params, "callback", arguments)
      let previousReturn = emitter.currentReturnType
      emitter.currentReturnType = expr.typ.returnType
      let value = emitter.emitExpr(expr.children[0])
      emitter.currentReturnType = previousReturn
      emitter.emitCheckedReturn(expr.typ.returnType, value, "callback return")
      emitter.endWebErrorGuard(expr.typ.checkedErrors, expr.typ.errorTypes, "callback")
      dec emitter.indent
      emitter.line("};")
      var order: seq[string]
      for i in 0 ..< expr.params.len: order.add $i
      emitter.line("Object.defineProperty(" & target & ", Symbol.for(\"gene.callable_shape\"), { value: { positionals: " &
        $expr.params.len & ", required: " & $requiredWebParams(expr.params) &
        ", names: [], order: [" & order.join(", ") & "] } });")
      return target
    # An arrow function, so `this` is not rebound — a Gene callback has no
    # receiver, and `function` would silently give it one at a DOM call site.
    # Statements the body needs are emitted into the arrow's own block rather
    # than hoisted out of it, which is what makes the capture correct.
    var params: seq[string]
    for param in expr.params:
      params.add param.emittedName &
        (if emitter.typescript: ": " & tsType(param.typ) else: "")
    let signature = "(" & params.join(", ") & ")" &
      (if emitter.typescript: ": " & tsType(expr.typ.returnType) else: "")
    let savedLines = emitter.lines
    let savedLocs = emitter.lineLocs
    emitter.lines = @[]
    emitter.lineLocs = @[]
    let savedIndent = emitter.indent
    emitter.indent = savedIndent + 1
    emitter.emitFixedParameterBindings(expr.params, "callback")
    let previousReturn = emitter.currentReturnType
    emitter.currentReturnType = expr.typ.returnType
    let bodyValue = emitter.emitExpr(expr.children[0])
    emitter.currentReturnType = previousReturn
    let bodyLines = emitter.lines
    let bodyLocs = emitter.lineLocs
    emitter.indent = savedIndent
    emitter.lines = savedLines
    emitter.lineLocs = savedLocs
    if bodyLines.len == 0:
      # Discarded literal bodies use a block: TypeScript rejects a pure literal
      # on the left of a comma expression. Evaluation and result stay the same.
      signature & " => " & (if expr.typ.returnType.isStatementType:
        "{ void (" & bodyValue & "); return " & statementUnit(expr.typ.returnType) & "; }" else: bodyValue)
    else:
      # The body needed statements, so the arrow is bound to a temp and the
      # call site names it. Always a `const`, never a patched-up line: the
      # emitter owns every line it writes here, so there is nothing to search
      # for and nothing to desync.
      let target = emitter.temp()
      emitter.line("const " & target & " = " & signature & " => {")
      for i, text in bodyLines:
        emitter.lines.add text
        emitter.lineLocs.add bodyLocs[i]
      inc emitter.indent
      emitter.emitCheckedReturn(expr.typ.returnType, bodyValue, "callback return")
      dec emitter.indent
      emitter.line("};")
      target
  of wekDomListener:
    let target = emitter.emitExpr(expr.children[0])
    let eventType = emitter.emitExpr(expr.children[1])
    let handler = emitter.emitExpr(expr.children[2])
    let capture = emitter.emitExpr(expr.children[3])
    "$gene_dom_" & expr.text & "(" & target & ", " & eventType & ", " &
      handler & ", " & capture & ")"
  of wekTry:
    let target = emitter.temp()
    let hasEnsure = expr.keys.len > 0 and expr.keys[^1] == "ensure"
    let hasUnwind = "unwind" in expr.keys
    let unwindIndex = expr.patterns.len + 1
    let hasCleanup = hasEnsure or hasUnwind
    let failed = if hasCleanup: emitter.temp() else: ""
    emitter.line("let " & target & ";")
    # JS catch/finally cannot see declarations inside try. Allocate the
    # shared slots here and assign only after each initializer succeeds.
    for name in expr.protectedNames:
      emitter.protectedNames.incl name
      emitter.line("let " & name & (if emitter.typescript: ": any" else: "") & " = null;")
    if hasCleanup:
      emitter.line("let " & failed & " = false;")
      emitter.line("try {")
      inc emitter.indent
    if expr.patterns.len > 0:
      emitter.line("try {")
      inc emitter.indent
    emitter.line(target & " = " & emitter.emitExpr(expr.children[0]) & ";")
    for name in expr.protectedNames: emitter.protectedNames.excl name
    if expr.patterns.len > 0:
      dec emitter.indent
      emitter.line("}")
      let caught = emitter.temp()
      emitter.line("catch (" & caught & ") {")
      inc emitter.indent
      # Cancellation is a control transfer, never a Throwable. Every other
      # thrown value reaches the clauses as one: a host throw is wrapped as a
      # HostError, or a HostFault for stack or memory exhaustion.
      emitter.line("if ($gene_cancelled(" & caught & ")) throw " & caught & ";")
      emitter.line(caught & " = $gene_wrap_thrown(" & caught & ");")
      for i, errorType in expr.patterns:
        let condition = emitter.emitCatchType(errorType, caught)
        emitter.line((if i == 0: "if" else: "else if") & " (" & condition & ") {")
        inc emitter.indent
        emitter.line("const " & mangleWebName(WebCatchErrorBindingName) &
          " = " & caught & ";")
        emitter.line(target & " = " & emitter.emitExpr(expr.children[i + 1]) & ";")
        dec emitter.indent
        emitter.line("}")
      emitter.line("else { throw " & caught & "; }")
      dec emitter.indent
      emitter.line("}")
    if hasCleanup:
      dec emitter.indent
      let primary = emitter.temp()
      emitter.line("} catch (" & primary & ") { " & failed & " = true; throw " & primary & "; } finally {")
      inc emitter.indent
      if hasUnwind:
        # `unwind` runs only when the try is left by a throw: an uncaught
        # failure, a failing catch body, a panic or a cancellation. Its own
        # failure is dropped so the original continues, as with `ensure`.
        emitter.line("if (" & failed & ") {")
        inc emitter.indent
        emitter.line("try {")
        inc emitter.indent
        let unwound = emitter.emitExpr(expr.children[unwindIndex])
        emitter.line("void " & unwound & ";")
        dec emitter.indent
        emitter.line("} catch (" & emitter.temp() & ") { }")
        dec emitter.indent
        emitter.line("}")
      if hasEnsure:
        emitter.line("try {")
        inc emitter.indent
        let cleanup = emitter.emitExpr(expr.children[^1])
        emitter.line("void " & cleanup & ";")
        dec emitter.indent
        let cleanupError = emitter.temp()
        emitter.line("} catch (" & cleanupError & ") { if (!" & failed & ") throw " & cleanupError & "; }")
      dec emitter.indent
      emitter.line("}")
    target
  of wekYield:
    let yielded = emitter.temp()
    emitter.line("const " & yielded & " = " & emitter.emitExpr(expr.children[0]) & ";")
    emitter.line("yield " & yielded & ";")
    "undefined"
  of wekAwait:
    "await $gene_await(" & emitter.emitExpr(expr.children[0]) & ")"
  of wekSpawn:
    if emitter.scopeStack.len == 0:
      raise newException(WebProfileError, "internal spawn outside scope")
    let task = emitter.temp()
    emitter.line("const " & task & " = $gene_spawn(" & emitter.scopeStack[^1] &
      ", async () => {")
    inc emitter.indent
    let body = emitter.emitExpr(expr.children[0])
    emitter.line("return " & body & ";")
    dec emitter.indent
    emitter.line("});")
    task
  of wekScope:
    let target = emitter.temp()
    let scopeName = emitter.temp()
    emitter.line("const " & target & " = await $gene_scope(async (" &
      scopeName & (if emitter.typescript: ": any" else: "") & ") => {")
    inc emitter.indent
    emitter.scopeStack.add scopeName
    let body = emitter.emitExpr(expr.children[0])
    discard emitter.scopeStack.pop()
    emitter.line("return " & body & ";")
    dec emitter.indent
    emitter.line("});")
    target

proc emitFunction(emitter: var WebEmitter, fn: WebFunction) =
  let previousLoc = emitter.currentLoc
  emitter.currentLoc = fn.loc
  var params: seq[string]
  for param in fn.params:
    let annotation = if emitter.typescript: ": " & tsType(param.typ) else: ""
    params.add param.emittedName & annotation
  if fn.namedRest.namedRest:
    params.add fn.namedRest.emittedName &
      (if emitter.typescript: ": Record<string, any>" else: "")
  let returnAnnotation =
    if emitter.typescript: ": " & tsType(fn.returnType) else: ""
  let implementationReturn = if fn.generator and emitter.typescript:
    ": Generator<" & tsType(fn.returnType.item) & ", void, unknown>"
  elif fn.async and emitter.typescript:
    ": Promise<" & tsType(fn.returnType) & ">"
  else: returnAnnotation
  let functionPrefix = if fn.async and fn.generator: "async function* "
                       elif fn.async: "async function "
                       elif fn.generator: "function* "
                       else: "function "
  emitter.line(functionPrefix &
               "$gene_impl_" & fn.emittedName & "(" & params.join(", ") &
               ")" & implementationReturn & " {")
  inc emitter.indent
  let savedReturnType = emitter.currentReturnType
  emitter.currentReturnType = if fn.generator: nil else: fn.returnType
  let value = emitter.emitExpr(fn.body)
  emitter.currentReturnType = savedReturnType
  if fn.generator:
    emitter.line("void " & value & ";")
  elif fn.returnType.isStatementType:
    # Evaluate the body for effect, then yield the declared unit — the same
    # rule the VM applies in `frameReturn`. A body typed `Never` already
    # returned or threw, so a trailing return would only be dead code.
    if fn.body.typ.kind != wtkNever:
      emitter.line("void " & value & ";")
      emitter.line("return " & statementUnit(fn.returnType) & ";")
  elif fn.body.typ.kind != wtkNever:
    emitter.line("return " & value & ";")
  dec emitter.indent
  emitter.line("}")
  emitter.line()
  emitter.currentLoc = previousLoc

  var wrapperParams: seq[string]
  for i, param in fn.params:
    let annotation = if emitter.typescript:
      ": " & (if param.named or param.optional: "(" & tsType(param.typ) & ") | undefined"
              else: tsType(param.typ))
      else: ""
    wrapperParams.add param.emittedName &
      (if emitter.typescript and param.optional and fn.params[i .. ^1].allIt(it.optional): "?" else: "") & annotation
  if fn.namedRest.namedRest:
    wrapperParams.add fn.namedRest.emittedName &
      (if emitter.typescript: ": Record<string, " & tsType(fn.namedRest.typ) & ">" else: "")
  let wrapperReturn = if fn.async and emitter.typescript:
                        ": Promise<" & tsType(fn.returnType) & ">"
                      else: returnAnnotation
  emitter.line((if fn.publicExport: "export " else: "") &
               (if fn.async: "async " else: "") & "function " &
               fn.emittedName & "(" & wrapperParams.join(", ") & ")" &
               wrapperReturn & " {")
  inc emitter.indent
  var checkedArgs, omitted: seq[string]
  emitter.beginWebErrorGuard(fn.checkedErrors)
  # Validate every supplied value before any default expression can run.
  # A supplied `nil` is an argument and is checked; only an omitted one takes
  # the default, as on the VM.
  for index, param in fn.params:
    let checked = validatorName(param.typ) & "(" & param.emittedName &
      ", " & jsString(fn.sourceName & " argument " & param.sourceName) & ")"
    if param.named or param.optional:
      let missing = emitter.temp()
      omitted.add missing
      emitter.line("const " & missing & " = arguments.length <= " & $index &
        " || $gene_is_missing(" & param.emittedName & ");")
      emitter.line("if (!" & missing & ") " & param.emittedName & " = " & checked & ";")
    else:
      omitted.add ""
      emitter.line(param.emittedName & " = " & checked & ";")
    checkedArgs.add param.emittedName &
      (if emitter.typescript and (param.named or param.optional): " as " & tsType(param.typ) else: "")
  if fn.namedRest.namedRest:
    let rest = fn.namedRest
    let restIndex = fn.params.len
    emitter.line("if (arguments.length <= " & $restIndex & " || $gene_is_missing(" &
      rest.emittedName & ")) " & rest.emittedName & " = {};")
    emitter.line("else if (" & rest.emittedName & " === null || typeof " &
      rest.emittedName & " !== \"object\" || Array.isArray(" & rest.emittedName &
      ")) $gene_type_error(" & jsString(fn.sourceName & " argument " &
      rest.sourceName) & ", \"PropMap\", " & rest.emittedName & ");")
    if rest.typ.kind notin {wtkAny, wtkPropMap}:
      emitter.line("for (const [" & rest.emittedName & "_key, " &
        rest.emittedName & "_value] of Object.entries(" & rest.emittedName & ")) " &
        rest.emittedName & "[" & rest.emittedName & "_key] = " &
        validatorName(rest.typ) & "(" & rest.emittedName & "_value, " &
        jsString(fn.sourceName & " named rest argument") & " + \" ^\" + " &
        rest.emittedName & "_key);")
    checkedArgs.add rest.emittedName
  for index, param in fn.params:
    if not param.named and not param.optional: continue
    emitter.line("if (" & omitted[index] & ") {")
    inc emitter.indent
    if param.hasDefault:
      let defaultValue = emitter.emitExpr(param.defaultExpr)
      emitter.line(param.emittedName & " = " & defaultValue & ";")
    elif param.optional:
      emitter.line(param.emittedName & " = null;")
    else:
      emitter.line("throw new $gene_runtime_fault({ _msg: " &
        jsString("function '" & fn.sourceName & "' missing named argument: " &
          param.argName) & " }, [], true);")
    emitter.line(param.emittedName & " = " & validatorName(param.typ) & "(" &
      param.emittedName & ", " & jsString(fn.sourceName & " argument " &
        param.sourceName) & ");")
    dec emitter.indent
    emitter.line("}")
  var call = "$gene_impl_" & fn.emittedName & "(" & checkedArgs.join(", ") & ")"
  if fn.generator: call = "new GeneStream(" & call & ")"
  if fn.async: call = "await " & call
  emitter.line("return " & validatorName(fn.returnType) & "(" & call &
               ", " & jsString(fn.sourceName & " return") & ");")
  emitter.endWebErrorGuard(fn.checkedErrors, fn.errorTypes, fn.sourceName)
  dec emitter.indent
  emitter.line("}")
  if fn.generator:
    emitter.line("Object.defineProperty(" & fn.emittedName & ", Symbol.for(\"gene.generator\"), {value: true});")
  var order, names: seq[string]
  var positional, required = 0
  for param in fn.params:
    if param.named:
      order.add jsString(param.argName)
      names.add jsString(param.argName)
    else:
      order.add $positional
      inc positional
      if not param.optional: inc required
  emitter.line("Object.defineProperty(" & fn.emittedName &
    ", Symbol.for(\"gene.callable_shape\"), { value: { positionals: " &
    $positional & ", required: " & $required & ", names: [" & names.join(", ") & "], order: [" &
    order.join(", ") & "], namedRest: " &
    (if fn.namedRest.namedRest: "true" else: "false") & " } });")
  emitter.line()

proc collectValidatorTypes(typ: WebType, types: var seq[WebType]) =
  if typ.kind in {wtkList, wtkTask, wtkStream}:
    collectValidatorTypes(typ.item, types)
    for errorType in typ.errorTypes: collectValidatorTypes(errorType, types)
  elif typ.kind == wtkMap:
    collectValidatorTypes(typ.params[0], types)
    collectValidatorTypes(typ.params[1], types)
  elif typ.kind == wtkUnion:
    for member in typ.members: collectValidatorTypes(member, types)
  elif typ.kind in {wtkCallback, wtkCallable}:
    for param in typ.params: collectValidatorTypes(param, types)
    collectValidatorTypes(typ.returnType, types)
    if typ.restType != nil: collectValidatorTypes(typ.restType, types)
    for item in typ.namedTypes: collectValidatorTypes(item, types)
    for item in typ.errorTypes: collectValidatorTypes(item, types)
  for existing in types:
    if sameType(existing, typ): return
  types.add typ

iterator expressionRoots(module: WebModule): WebExpr =
  ## Every analyzed expression tree the emitter will walk. Emission
  ## prerequisites — which runtime classes, helpers, and validators a module
  ## needs — are all "does any expression anywhere do X", so they share this one
  ## definition of "anywhere" rather than each restating it.
  for fn in module.functions & module.defaultBodies:
    for param in fn.params:
      if param.defaultExpr != nil: yield param.defaultExpr
    if fn.body != nil: yield fn.body
  for declaration in module.types:
    for methodDecl in declaration.methods:
      for param in methodDecl.params:
        if param.defaultExpr != nil: yield param.defaultExpr
      if methodDecl.body != nil: yield methodDecl.body
    if declaration.constructor != nil:
      for param in declaration.constructor.params:
        if param.defaultExpr != nil: yield param.defaultExpr
      if declaration.constructor.body != nil: yield declaration.constructor.body
  for implementation in module.impls:
    for implMethod in implementation.methods:
      for param in implMethod.params:
        if param.defaultExpr != nil: yield param.defaultExpr
      if implMethod.body != nil: yield implMethod.body

proc usesOptionalParameters(expr: WebExpr): bool =
  if expr == nil: return false
  if expr.params.anyIt(it.optional): return true
  for child in expr.children:
    if usesOptionalParameters(child): return true

proc moduleAny(module: WebModule, predicate: proc(expr: WebExpr): bool): bool =
  for root in module.expressionRoots:
    if predicate(root): return true

proc usesStructuralEquality(expr: WebExpr): bool =
  if expr.kind == wekBinary and expr.text in ["==", "!=", "same?"] and
      comparisonNeedsHelper(expr.text, expr.children[0].typ,
                            expr.children[1].typ):
    return true
  for child in expr.children:
    if usesStructuralEquality(child): return true

proc moduleUsesStructuralEquality(module: WebModule): bool =
  module.moduleAny(usesStructuralEquality)

proc usesExprKind(expr: WebExpr, kinds: set[WebExprKind]): bool =
  if expr.kind in kinds: return true
  for child in expr.children:
    if usesExprKind(child, kinds): return true

proc moduleUsesExprKind(module: WebModule,
                        kinds: set[WebExprKind]): bool =
  module.moduleAny(proc(expr: WebExpr): bool = usesExprKind(expr, kinds))

proc usesStrictSelector(expr: WebExpr): bool =
  if expr.kind == wekSelector and expr.boolValue: return true
  for child in expr.children:
    if usesStrictSelector(child): return true

proc moduleUsesStrictSelector(module: WebModule): bool =
  module.moduleAny(usesStrictSelector)

proc usesPatternMatching(expr: WebExpr): bool =
  if expr.kind == wekMatch or expr.patterns.len > 0: return true
  for child in expr.children:
    if usesPatternMatching(child): return true

proc moduleUsesPatternMatching(module: WebModule): bool =
  module.moduleAny(usesPatternMatching)

proc usesGeneCatch(expr: WebExpr): bool =
  if expr.kind == wekTry and expr.patterns.len > 0: return true
  for child in expr.children:
    if usesGeneCatch(child): return true

proc moduleUsesGeneCatch(module: WebModule): bool =
  module.moduleAny(usesGeneCatch)

const patternFormHeads = ["path", "unquote", "not", "|", "&", "..."]

proc patternHasSymbolHead(pattern: Value): bool =
  ## Mirrors `emitPattern`'s dispatch: a node pattern with a plain-symbol head is
  ## the two-representation form, so the module needs the node brand and the
  ## field accessors whether or not that head names a declared type.
  case pattern.kind
  of vkList:
    for item in pattern.listItems:
      if patternHasSymbolHead(item): return true
  of vkMap:
    for _, item in pattern.mapEntries:
      if patternHasSymbolHead(item): return true
  of vkNode:
    if pattern.head.kind == vkSymbol and
        pattern.head.symVal notin patternFormHeads:
      return true
    for _, item in pattern.props:
      if patternHasSymbolHead(item): return true
    for item in pattern.body:
      if patternHasSymbolHead(item): return true
  else: discard

proc usesSymbolHeadPattern(expr: WebExpr): bool =
  for pattern in expr.patterns:
    if patternHasSymbolHead(pattern): return true
  for child in expr.children:
    if usesSymbolHeadPattern(child): return true

proc nominalTypeNames(module: WebModule): HashSet[string] =
  for declaration in module.types: result.incl declaration.sourceName
  for declaration in module.visibleTypes: result.incl declaration.sourceName

proc errorTypeNames(module: WebModule): HashSet[string] =
  for declaration in module.types:
    if declaration.implementsError:
      result.incl declaration.sourceName
  for declaration in module.visibleTypes:
    if declaration.implementsError:
      result.incl declaration.sourceName

proc moduleUsesSymbolHeadPattern(module: WebModule): bool =
  module.moduleAny(usesSymbolHeadPattern)

proc usesDivision(expr: WebExpr, kind: WebTypeKind): bool =
  if expr.kind == wekBinary and expr.text in ["/", "//"] and
      expr.typ.kind == kind: return true
  for child in expr.children:
    if usesDivision(child, kind): return true

proc moduleUsesDivision(module: WebModule, kind: WebTypeKind): bool =
  module.moduleAny(proc(expr: WebExpr): bool = usesDivision(expr, kind))

proc usesBuiltin(expr: WebExpr, names: openArray[string]): bool =
  if expr.kind == wekBuiltin and expr.text in names: return true
  if expr.kind == wekSend and expr.keys.len == 0 and expr.children.len > 0:
    if expr.children[0].typ.kind == wtkStr and "str/" & expr.text in names: return true
    if expr.children[0].typ.kind == wtkList:
      if expr.text == "join" and "str/join" in names: return true
      if expr.text == "get" and "List/get" in names: return true
  for child in expr.children:
    if usesBuiltin(child, names): return true

proc moduleUsesBuiltin(module: WebModule, names: openArray[string]): bool =
  let admitted = @names
  module.moduleAny(proc(expr: WebExpr): bool = usesBuiltin(expr, admitted))

proc containsTypeKind(typ: WebType, kind: WebTypeKind): bool =
  if typ == nil: return false
  if typ.kind == kind: return true
  case typ.kind
  of wtkList, wtkTask, wtkStream:
    if containsTypeKind(typ.item, kind): return true
    for errorType in typ.errorTypes:
      if containsTypeKind(errorType, kind): return true
    false
  of wtkMap:
    containsTypeKind(typ.params[0], kind) or
      containsTypeKind(typ.params[1], kind)
  of wtkCallback, wtkCallable:
    for param in typ.params:
      if containsTypeKind(param, kind): return true
    if typ.restType != nil and containsTypeKind(typ.restType, kind): return true
    for item in typ.namedTypes:
      if containsTypeKind(item, kind): return true
    for item in typ.errorTypes:
      if containsTypeKind(item, kind): return true
    containsTypeKind(typ.returnType, kind)
  of wtkUnion:
    for member in typ.members:
      if containsTypeKind(member, kind): return true
    false
  else: false

proc exprUsesTypeKind(expr: WebExpr, kind: WebTypeKind): bool =
  ## A validator can be needed by a coercion the analyzer inserted rather than
  ## by any declared signature: passing a `(List Any)` element where a
  ## `DomTarget` is expected emits `$gene_check_event_target` at that boundary.
  ## Scanning declarations alone missed those, so an emitted module could call
  ## a helper it never defined — a runtime ReferenceError in a program that
  ## compiled and type-checked cleanly.
  if expr == nil: return false
  if containsTypeKind(expr.typ, kind): return true
  for child in expr.children:
    if exprUsesTypeKind(child, kind): return true

proc moduleUsesTypeKind(module: WebModule, kind: WebTypeKind): bool =
  for fn in module.functions & module.defaultBodies:
    if containsTypeKind(fn.returnType, kind): return true
    for param in fn.params:
      if containsTypeKind(param.typ, kind): return true
  for extern in module.externs:
    if containsTypeKind(extern.returnType, kind): return true
    for param in extern.params:
      if containsTypeKind(param.typ, kind): return true
  for declaration in module.types:
    for field in declaration.fields:
      if containsTypeKind(field.typ, kind): return true
    for bodyType in declaration.bodyFields:
      if containsTypeKind(bodyType, kind): return true
    if containsTypeKind(declaration.bodyRest, kind): return true
    for methodDecl in declaration.methods:
      if containsTypeKind(methodDecl.returnType, kind): return true
      for param in methodDecl.params:
        if containsTypeKind(param.typ, kind): return true
    if declaration.constructor != nil:
      for param in declaration.constructor.params:
        if containsTypeKind(param.typ, kind): return true
  for declaration in module.enums:
    for variant in declaration.variants:
      for payloadType in variant.payload:
        if containsTypeKind(payloadType, kind): return true
  for declaration in module.protocols:
    for messageDecl in declaration.messages:
      if containsTypeKind(messageDecl.returnType, kind): return true
      for param in messageDecl.params:
        if containsTypeKind(param.typ, kind): return true
  for implementation in module.impls:
    for methodDecl in implementation.methods:
      if containsTypeKind(methodDecl.returnType, kind): return true
      for param in methodDecl.params:
        if containsTypeKind(param.typ, kind): return true
  module.moduleAny(proc(expr: WebExpr): bool =
    exprUsesTypeKind(expr, kind))

proc moduleExprUsesTypeKind(module: WebModule, kind: WebTypeKind): bool =
  module.moduleAny(proc(expr: WebExpr): bool = exprUsesTypeKind(expr, kind))

proc emitStructuralEquality(emitter: var WebEmitter,
                            includeMaps, includeObjects: bool) =
  let params =
    if emitter.typescript: "a: any, b: any"
    else: "a, b"
  emitter.line("function $gene_equal(" & params & ")" &
    (if emitter.typescript: ": boolean" else: "") & " {")
  inc emitter.indent
  emitter.line("if (a === b) return true;")
  # A host `undefined` is nil: nil equals only nil, whichever form it takes.
  emitter.line("if (a == null || b == null) return a == b;")
  emitter.line("if (a?.[Symbol.for(\"gene.callable_view\")] === true || b?.[Symbol.for(\"gene.callable_view\")] === true) return false;")
  emitter.line("if ((a != null && typeof a === \"object\" && a[Symbol.for(\"gene.namespace\")] === true) || (b != null && typeof b === \"object\" && b[Symbol.for(\"gene.namespace\")] === true)) return a === b;")
  emitter.line("if (typeof a === \"symbol\" && typeof b === \"symbol\") return Symbol.keyFor(a) === Symbol.keyFor(b);")
  emitter.line("if (Array.isArray(a) || Array.isArray(b)) {")
  inc emitter.indent
  emitter.line("if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;")
  emitter.line("for (let i = 0; i < a.length; i++) if (!$gene_equal(a[i], b[i])) return false;")
  emitter.line("return true;")
  dec emitter.indent
  emitter.line("}")
  if includeMaps:
    emitter.line("const aMap = a?.$gene_map === true; const bMap = b?.$gene_map === true;")
    emitter.line("if (aMap || bMap) {")
    inc emitter.indent
    emitter.line("if (!aMap || !bMap || a.size !== b.size) return false;")
    emitter.line("const unmatched = [...b];")
    emitter.line("outer: for (const [key, value] of a) { for (let i = 0; i < unmatched.length; i++) { if ($gene_equal(key, unmatched[i][0]) && $gene_equal(value, unmatched[i][1])) { unmatched.splice(i, 1); continue outer; } } return false; }")
    emitter.line("return true;")
    dec emitter.indent
    emitter.line("}")
  if includeObjects:
    emitter.line("if (a && b && typeof a === \"object\" && typeof b === \"object\") {")
    inc emitter.indent
    # Only Gene data compares by contents: plain objects and prop maps, nodes,
    # ranges and record instances (marked at construction). Every other object
    # (buffers, promises, tasks, streams, iterators, event targets, host class
    # instances) is equal only to itself, as in the VM.
    emitter.line("const $plain = (v" & (if emitter.typescript: ": any" else: "") & ") => { const p = Object.getPrototypeOf(v); return p === Object.prototype || p === null || v[Symbol.for(\"gene.record\")] === true || v.constructor?.name === \"GeneNode\" || v.constructor?.name === \"GeneRange\"; };")
    emitter.line("if (!$plain(a) || !$plain(b)) return false;")
    # A record equals only a record of the same type, as nodes with different
    # heads differ on the VM. The generated RuntimeFault classes are one type.
    emitter.line("const $nominal = (v" & (if emitter.typescript: ": any" else: "") &
      ") => v[Symbol.for(\"gene.record\")] !== true ? null : Object.prototype.hasOwnProperty.call(v.constructor ?? {}, \"$gene_runtime\") ? \"RuntimeFault\" : Object.getPrototypeOf(v);")
    emitter.line("if ($nominal(a) !== $nominal(b)) return false;")
    emitter.line("const aKeys = Object.keys(a).filter(key => key !== \"meta\");")
    emitter.line("const bKeys = Object.keys(b).filter(key => key !== \"meta\");")
    emitter.line("if (aKeys.length !== bKeys.length) return false;")
    emitter.line("for (const key of aKeys) if (!Object.prototype.hasOwnProperty.call(b, key) || !$gene_equal(a[key], b[key])) return false;")
    emitter.line("return true;")
    dec emitter.indent
    emitter.line("}")
  emitter.line("return false;")
  dec emitter.indent
  emitter.line("}")
  emitter.line()
  # `same?` is identity, except that nil is one value: null and a host
  # `undefined` are the same nil. The helper evaluates each operand once.
  let sameParams =
    if emitter.typescript: "a: any, b: any" else: "a, b"
  emitter.line("function $gene_same(" & sameParams & ")" &
    (if emitter.typescript: ": boolean" else: "") &
    " { return a === b || (a == null && b == null) || (a != null && b != null && a.constructor?.name === \"GeneRange\" && b.constructor?.name === \"GeneRange\" && a.start === b.start && a.stop === b.stop && a.step === b.step && a.inclusive === b.inclusive); }")
  emitter.line()

proc allFields(module: WebModule, declaration: WebTypeDecl): seq[WebField]

proc emitValidators(emitter: var WebEmitter, module: WebModule, boundOnly = false) =
  var types: seq[WebType]
  for fn in module.functions & module.defaultBodies:
    for param in fn.params: collectValidatorTypes(param.typ, types)
    if fn.namedRest.namedRest: collectValidatorTypes(fn.namedRest.typ, types)
    for error in fn.errorTypes: collectValidatorTypes(error, types)
    collectValidatorTypes(fn.returnType, types)
  for extern in module.externs:
    for param in extern.params: collectValidatorTypes(param.typ, types)
    collectValidatorTypes(extern.returnType, types)
  for declaration in module.types:
    # Inherited fields too: `$gene_validate` checks a built-in parent's fields
    # (TypeFault's `where`, Error's `_cause`) that nothing else may name.
    for field in allFields(module, declaration): collectValidatorTypes(field.typ, types)
    for bodyType in declaration.bodyFields:
      collectValidatorTypes(bodyType, types)
    if declaration.bodyRest != nil:
      collectValidatorTypes(declaration.bodyRest, types)
    for methodDecl in declaration.methods:
      for param in methodDecl.params: collectValidatorTypes(param.typ, types)
      for error in methodDecl.errorTypes: collectValidatorTypes(error, types)
      collectValidatorTypes(methodDecl.returnType, types)
    if declaration.constructor != nil:
      for error in declaration.constructor.errorTypes: collectValidatorTypes(error, types)
      for param in declaration.constructor.params:
        collectValidatorTypes(param.typ, types)
  for declaration in module.enums:
    for variant in declaration.variants:
      for typ in variant.payload: collectValidatorTypes(typ, types)
  for implementation in module.impls:
    for implMethod in implementation.methods:
      for error in implMethod.errorTypes: collectValidatorTypes(error, types)
      for param in implMethod.params: collectValidatorTypes(param.typ, types)
      collectValidatorTypes(implMethod.returnType, types)
      if implMethod.defaultBody and implMethod.annotationSelf != nil:
        collectValidatorTypes(implMethod.annotationSelf, types)
  # Declarations are not the whole story: the analyzer inserts a `wekCheck`
  # wherever an `Any` reaches a typed boundary, and that check calls a
  # validator no signature mentions. Missing it emitted a call to a helper the
  # module never defined — a ReferenceError at runtime in a program that
  # compiled and type-checked cleanly.
  proc collectFromChecks(expr: WebExpr, types: var seq[WebType]) =
    if expr == nil: return
    if expr.kind in {wekCheck, wekLambda}: collectValidatorTypes(expr.typ, types)
    for param in expr.params:
      collectValidatorTypes(param.typ, types)
      collectFromChecks(param.defaultExpr, types)
    for child in expr.children: collectFromChecks(child, types)
  for root in module.expressionRoots: collectFromChecks(root, types)
  let errorParams =
    if emitter.typescript: "where: string, expected: string, value: unknown"
    else: "where, expected, value"
  emitter.line("function $gene_type_error(" & errorParams & ")" &
    (if emitter.typescript: ": never" else: "") & " {")
  inc emitter.indent
  emitter.line("return $gene_raise_type_error(where, expected, value);")
  dec emitter.indent
  emitter.line("}")
  emitter.line()
  for typ in types:
    if hasBoundSelf(typ) != boundOnly: continue
    # The leaf validator is the factory argument; composite validators close over it.
    if typ.kind == wtkAny and typ.name == "bound Self": continue
    let valueParams =
      if emitter.typescript: "value: unknown, where: string"
      else: "value, where"
    let validatorReturn =
      if emitter.typescript: ": " & tsType(typ) else: ""
    emitter.line("function " & validatorName(typ) & "(" & valueParams & ")" &
      validatorReturn & " {")
    inc emitter.indent
    case typ.kind
    of wtkNil:
      # A host `undefined` is nil: convert it here so Gene code only sees null.
      emitter.line("if (value === undefined) return null;")
      emitter.line("if (value !== null) $gene_type_error(where, \"Nil\", value);")
    of wtkBool:
      emitter.line("if (typeof value !== \"boolean\") $gene_type_error(where, \"Bool\", value);")
    of wtkStr:
      emitter.line("if (typeof value !== \"string\") $gene_type_error(where, \"Str\", value);")
    of wtkSym:
      emitter.line("if (typeof value !== \"symbol\") $gene_type_error(where, \"Sym\", value);")
    of wtkInt:
      emitter.line("if (typeof value !== \"bigint\") $gene_type_error(where, \"Int\", value);")
    of wtkF64:
      emitter.line("if (typeof value !== \"number\") $gene_type_error(where, \"F64\", value);")
    of wtkAny:
      discard
    of wtkPresent:
      emitter.line("if (value == null) $gene_type_error(where, \"Present\", value);")
    of wtkNever:
      emitter.line("$gene_type_error(where, \"Never\", value);")
    of wtkList:
      emitter.line("if (!Array.isArray(value)) $gene_type_error(where, \"" &
        typeName(typ) & "\", value);")
      emitter.line("const adapted = value.map(item => " & validatorName(typ.item) &
        "(item, `${where} item`));")
      emitter.line("if (adapted.some((item, index) => item !== " &
        (if emitter.typescript: "(value as any[])" else: "value") &
        "[index])) value = Object.isFrozen(value) ? Object.freeze(adapted) : adapted;")
    of wtkBuffer:
      # The constructor check is the whole validator. A typed array cannot hold
      # an element outside its own range — the runtime coerces on write — so
      # unlike `(List F64)` there is nothing to walk, and a per-element loop
      # would be pure cost on the largest arrays in the program.
      emitter.line("if (!(value instanceof " & jsTypedArrayName(typ.name) &
        ")) $gene_type_error(where, \"" & typeName(typ) & "\", value);")
    of wtkNamespace:
      emitter.line("if (!$gene_is_namespace(value)) " &
        "$gene_type_error(where, \"Namespace\", value);")
    of wtkGl, wtkGlObject:
      # WebGL resource classes are not constructible and, in a worker or a
      # headless test, may not exist as globals at all — `value instanceof
      # WebGLBuffer` would throw a ReferenceError rather than reject. A
      # non-null object check is what can actually be asserted here; passing
      # the wrong handle is caught by WebGL itself, which reports it through
      # `getError` on the context that owns it.
      emitter.line("if (value === null || typeof value !== \"object\") " &
        "$gene_type_error(where, \"" & typeName(typ) & "\", value);")
    of wtkCallback:
      let excluded = if typ.name == "Path":
        " || " & (if emitter.typescript: "(value as any)" else: "value") &
          "[Symbol.for(\"gene.path_value\")] !== true"
        elif typ.name == "callable context": ""
        else: " || " & (if emitter.typescript: "(value as any)" else: "value") &
          "[Symbol.for(\"gene.message_value\")] === true || " &
          (if emitter.typescript: "(value as any)" else: "value") &
          "[Symbol.for(\"gene.path_value\")] === true"
      emitter.line("if (typeof value !== \"function\"" & excluded &
        ") $gene_type_error(where, \"" &
        (if typ.name == "Path": "Path" else: "Fn") & "\", value);")
    of wtkCallable:
      if typ.name == "bare":
        emitter.line("if (!$gene_is_callable(value)) $gene_type_error(where, \"Callable\", value);")
      else:
        var positional, named, errors: seq[string]
        for item in typ.params: positional.add validatorName(item)
        for i, key in typ.namedKeys:
          let item = typ.namedTypes[i]
          let optional = explicitlyAdmitsNil(item)
          named.add "[" & jsString(key) & "]: [" & validatorName(item) & ", " &
            (if optional: "false" else: "true") & "]"
        for item in typ.errorTypes:
          if item.kind != wtkNominal or
              (item.name notin emitter.errorTypes and
               webBuiltinErrorJs(item.name).len == 0):
            raise newException(WebProfileError,
              "Callable ^errors entries must name supported Error types")
          errors.add validatorName(item)
        let rest = if typ.restType == nil: "null" else: validatorName(typ.restType)
        let allowed = if typ.checkedErrors: "[" & errors.join(", ") & "]" else: "null"
        emitter.line("return new GeneCallableView(value, [" & positional.join(", ") &
          "], " & rest & ", {" & named.join(", ") & "}, " &
          validatorName(typ.returnType) & ", " & allowed & ");")
    of wtkPropMap:
      emitter.line("if (value === null || typeof value !== \"object\" || Array.isArray(value)) $gene_type_error(where, \"PropMap\", value);")
    of wtkMap:
      emitter.line("if (!(value instanceof GeneMap)) $gene_type_error(where, \"Map\", value);")
      emitter.line("let changed = false; const adapted" &
        (if emitter.typescript: ": [any, any][]" else: "") & " = [];")
      emitter.line("for (const [key, item] of value) {")
      inc emitter.indent
      emitter.line(validatorName(typ.params[0]) & "(key, `${where} key`);")
      emitter.line("const checked = " & validatorName(typ.params[1]) & "(item, `${where} value`);")
      emitter.line("changed ||= checked !== item; adapted.push([key, checked]);")
      dec emitter.indent
      emitter.line("}")
      emitter.line("if (changed) value = new GeneMap(adapted);")
    of wtkNode:
      emitter.line("if (!$gene_is_node(value)) $gene_type_error(where, \"Node\", value);")
    of wtkDomTarget:
      # The honest check: exactly the operations the DOM ABI lets a target
      # receive. Structural rather than `instanceof EventTarget` so a node in
      # another realm (an iframe, a test document) still validates.
      emitter.line("if (value === null || (typeof value !== \"object\" && " &
        "typeof value !== \"function\") || typeof (value" &
        (if emitter.typescript: " as { addEventListener?: unknown }" else: "") &
        ").addEventListener !== \"function\") " &
        "$gene_type_error(where, \"EventTarget\", value);")
    of wtkDomCanvas:
      # Structural, like the EventTarget check above, so a context from another
      # realm still validates. `fillRect` is the operation every drawing path
      # here needs, which makes it the honest probe.
      emitter.line("if (value === null || typeof value !== \"object\" || " &
        "typeof (value" &
        (if emitter.typescript: " as { fillRect?: unknown }" else: "") &
        ").fillRect !== \"function\") " &
        "$gene_type_error(where, \"Canvas2D\", value);")
    of wtkDomGradient:
      emitter.line("if (value === null || typeof value !== \"object\" || " &
        "typeof (value" &
        (if emitter.typescript: " as { addColorStop?: unknown }" else: "") &
        ").addColorStop !== \"function\") " &
        "$gene_type_error(where, \"Gradient\", value);")
    of wtkRange:
      emitter.line("if (!(value instanceof GeneRange)) $gene_type_error(where, \"Range\", value);")
    of wtkTask:
      emitter.line("if (!(value instanceof GeneTask)) $gene_type_error(where, \"Task\", value);")
      if typ.checkedErrors:
        let errorCheck = validatorName(typ.errorTypes[0])
        emitter.line("const source = value;")
        emitter.line("const checked = new GeneTask(source.promise.then(item => " &
          validatorName(typ.item) & "(item, `${where} result`), error => { throw $gene_error_contract(error, [" &
          errorCheck & "], \"Task error\"); }));")
        emitter.line("Object.defineProperty(checked, \"cancelled\", { get: () => source.cancelled, set: (cancelled" &
          (if emitter.typescript: ": boolean" else: "") & ") => { source.cancelled = cancelled; } });")
        emitter.line("checked.cancel = () => source.cancel(); value = checked;")
    of wtkStream:
      let nextAccess = if emitter.typescript:
                         "(value as { next?: unknown }).next"
                       else: "value.next"
      emitter.line("if (value === null || typeof value !== \"object\" || typeof " &
        nextAccess & " !== \"function\") $gene_type_error(where, \"Stream\", value);")
      emitter.line("const source = value" &
        (if emitter.typescript: " as GeneStream<any>" else: "") & ";")
      let failureCheck = if typ.checkedErrors:
        "(error" & (if emitter.typescript: ": unknown" else: "") &
          ") => $gene_error_contract(error, [" & validatorName(typ.errorTypes[0]) &
          "], \"Stream error\")"
        else: "undefined"
      # A typed view delegates lookahead without consuming its source. A
      # generator-based adapter would advance aliases merely on peek/has_next.
      emitter.line("value = new GeneStream(undefined, source, " & failureCheck &
        ", (item" & (if emitter.typescript: ": unknown" else: "") & ") => " &
        validatorName(typ.item) & "(item, `${where} item`));")
    of wtkNominal:
      var enumDecl: WebEnumDecl
      var protocol: WebProtocolDecl
      for declaration in module.visibleEnums:
        if declaration.sourceName == typ.name: enumDecl = declaration
      for declaration in module.visibleProtocols:
        if declaration.sourceName == typ.name: protocol = declaration
      if typ.name == "Error":
        emitter.line("if (!$gene_is_error(value)) $gene_type_error(where, \"Error\", value);")
      elif typ.name == "Fault":
        emitter.line("if ($gene_branch_of(value) !== \"fault\") $gene_type_error(where, \"Fault\", value);")
      elif typ.name == "Throwable":
        emitter.line("if ($gene_branch_of(value) === null) $gene_type_error(where, \"Throwable\", value);")
      elif webBuiltinErrorJs(typ.name).len > 0:
        # A built-in Throwable type accepts what `catch` of it catches.
        emitter.line("if (!(" & emitter.emitCatchType(newSym(typ.name), "value") &
          ")) $gene_type_error(where, " & jsString(typ.name) & ", value);")
      elif typ.name == "Call":
        emitter.line("if (!$gene_is_node(value) || value.head !== Symbol.for(" &
          jsString(typ.name) & ")) $gene_type_error(where, " & jsString(typ.name) & ", value);")
      elif protocol != nil:
        emitter.line("if (value == null) $gene_type_error(where, " &
          jsString(typ.name) & ", value);")
        for messageDecl in protocol.messages:
          let access = if emitter.typescript:
            "(value as any)[" & messageDecl.symbolName & "]"
          else: "value[" & messageDecl.symbolName & "]"
          emitter.line("if (typeof " & access & " !== \"function\") $gene_type_error(where, " &
            jsString(typ.name) & ", value);")
      elif enumDecl != nil:
        let tagged = if emitter.typescript:
                       "(value as any).$gene_tag"
                     else: "value.$gene_tag"
        emitter.line("if (value === null || typeof value !== \"object\" || typeof " &
          tagged & " !== \"string\" || !" & tagged & ".startsWith(" &
          jsString(enumDecl.identityName & "/") & ")) $gene_type_error(where, " &
          jsString(typ.name) & ", value);")
      else:
        emitter.line("if (!(value instanceof " & mangleWebName(typ.name) & ")) $gene_type_error(where, " & jsString(typ.name) & ", value);")
    of wtkUnion:
      # Union validators use individual predicates below; the generated
      # runtime accepts a member if its validator returns without throwing.
      var names: seq[string]
      for member in typ.members: names.add validatorName(member)
      emitter.line("let $gene_ok = false;")
      emitter.line("for (const check of [" & names.join(", ") & "]) {")
      inc emitter.indent
      emitter.line("try { value = check(value, where); $gene_ok = true; break; } catch {}");
      dec emitter.indent
      emitter.line("}")
      emitter.line("if (!$gene_ok) $gene_type_error(where, " & jsString(typeName(typ)) & ", value);")
    # A Path already passed its brand check. A plain Fn wrapper would strip
    # its operations and make the value fail the next Path boundary.
    if typ.kind == wtkCallback and not typ.isWebPath:
      var callbackParams, checkedParams: seq[string]
      for i, param in typ.params:
        let name = "arg" & $i
        callbackParams.add name &
          (if emitter.typescript: ": unknown" else: "")
        checkedParams.add validatorName(param) & "(" & name &
          ", `${where} argument " & $(i + 1) & "`)"
      emitter.line("return (" & callbackParams.join(", ") & ") => {")
      inc emitter.indent
      emitter.beginWebErrorGuard(typ.checkedErrors)
      emitter.line("const result = value(" & checkedParams.join(", ") & ");")
      emitter.line("return " & validatorName(typ.returnType) &
        "(result, `${where} return`);")
      emitter.endWebErrorGuard(typ.checkedErrors, typ.errorTypes, "Fn contract")
      dec emitter.indent
      emitter.line("};")
    else:
      emitter.line("return value" &
        (if emitter.typescript: " as " & tsType(typ) else: "") & ";")
    dec emitter.indent
    emitter.line("}")
    emitter.line()

proc allFields(module: WebModule, declaration: WebTypeDecl): seq[WebField] =
  if declaration.parentName.len > 0:
    for parent in module.visibleTypes:
      if parent.sourceName == declaration.parentName:
        result.add allFields(module, parent)
        break
  result.add declaration.fields

proc allImplementedProtocols(module: WebModule,
                             declaration: WebTypeDecl): seq[string] =
  if declaration.parentName.len > 0:
    for parent in module.visibleTypes:
      if parent.sourceName == declaration.parentName:
        result.add allImplementedProtocols(module, parent)
        break
  for protocolName in declaration.implementedProtocols:
    if protocolName notin result: result.add protocolName

proc typeLineage(module: WebModule, declaration: WebTypeDecl): seq[WebTypeDecl] =
  var current = declaration
  while current != nil:
    result.add current
    let parentName = current.parentName
    current = nil
    for candidate in module.visibleTypes:
      if candidate.sourceName == parentName:
        current = candidate
        break

proc allTypeMethods(module: WebModule, declaration: WebTypeDecl): seq[WebMethod] =
  var seen = initHashSet[string]()
  for ancestor in typeLineage(module, declaration):
    for methodDecl in ancestor.methods:
      if methodDecl.sourceName notin seen:
        seen.incl methodDecl.sourceName
        result.add methodDecl

proc allProtocolMethods(module: WebModule, declaration: WebTypeDecl): seq[WebImplMethod] =
  var seen = initHashSet[string]()
  for ancestor in typeLineage(module, declaration):
    for methodDecl in ancestor.protocolMethods:
      if methodDecl.message.identity notin seen:
        seen.incl methodDecl.message.identity
        result.add methodDecl

proc allBodySchema(module: WebModule,
                   declaration: WebTypeDecl): tuple[
                     fixed: seq[WebType], rest: WebType] =
  if declaration.parentName.len > 0:
    for parent in module.visibleTypes:
      if parent.sourceName == declaration.parentName:
        result = allBodySchema(module, parent)
        break
  result.fixed.add declaration.bodyFields
  if declaration.bodyRest != nil: result.rest = declaration.bodyRest

proc inheritedConstructor(module: WebModule,
                          declaration: WebTypeDecl): WebConstructor =
  var current = declaration
  while current != nil:
    if current.constructor != nil: return current.constructor
    if current.parentName.len == 0: break
    let parentName = current.parentName
    current = nil
    for candidate in module.visibleTypes:
      if candidate.sourceName == parentName:
        current = candidate
        break

proc emitTypeDeclaration(emitter: var WebEmitter, module: WebModule,
                         declaration: WebTypeDecl) =
  emitter.currentLoc = declaration.loc
  # A type under `Error` or `Fault` extends the runtime root, so it is a JS
  # Error with a stack; a built-in parent is its runtime class.
  let builtinParent = webBuiltinErrorJs(declaration.parentName)
  let extendsClause =
    if declaration.parentName.len > 0:
      " extends " & (if builtinParent.len > 0: builtinParent
                     else: mangleWebName(declaration.parentName))
    elif declaration.errorRoot:
      " extends " & (if declaration.faultBranch: "$gene_fault_root" else: "$gene_error_root")
    else: ""
  emitter.line("export class " & declaration.emittedName & extendsClause & " {")
  inc emitter.indent
  if emitter.typescript:
    for field in allFields(module, declaration):
      emitter.line("declare " & field.emittedName &
        (if field.optional: "?" else: "") &
        ": " & tsType(field.typ) & ";")
    emitter.line("declare $gene_body: unknown[];")
    emitter.line("declare $gene_in_progress?: boolean;")
    for implementation in module.impls:
      if implementation.targetName != declaration.sourceName: continue
      for implMethod in implementation.methods:
        var params: seq[string]
        for param in implMethod.params:
          params.add fixedParamDeclaration(param, true)
        emitter.line("declare readonly [" & implMethod.message.symbolName &
          "]: (" & params.join(", ") & ") => " &
          tsType(implMethod.returnType) & ";")
  # Path reads tell an omitted declared field (nil) from an undeclared name
  # (an error), and let an Error value read any name as nil.
  var fieldNames: seq[string]
  for field in allFields(module, declaration): fieldNames.add jsString(field.sourceName)
  let ts = emitter.typescript
  emitter.line("static " & (if ts: "readonly $gene_name: string" else: "$gene_name") &
    " = " & jsString(declaration.sourceName) & ";")
  emitter.line("static " & (if ts: "readonly $gene_fields: ReadonlySet<string>" else: "$gene_fields") &
    " = new Set([" & fieldNames.join(", ") & "]);")
  emitter.line("static " & (if ts: "readonly $gene_error: boolean" else: "$gene_error") &
    " = " & (if declaration.implementsError: "true" else: "false") & ";")
  if declaration.implementsError:
    # The branch is the parent chain: `catch Error` and `catch Fault` read it.
    emitter.line("static " & (if ts: "readonly $gene_branch: string" else: "$gene_branch") &
      " = " & jsString(if declaration.faultBranch: "fault" else: "error") & ";")
  let fieldsType = if emitter.typescript:
    ": Record<string, unknown> = {}, body: unknown[] = [], $in_progress: boolean = false, immutable: boolean = false"
  else: " = {}, body = [], $in_progress = false, immutable = false"
  emitter.line("constructor(fields" & fieldsType & ") {")
  inc emitter.indent
  if declaration.parentName.len > 0 or declaration.errorRoot:
    emitter.line("super(fields, body, true);")
  emitter.line("Object.assign(this, fields);")
  if declaration.implementsError:
    for field in allFields(module, declaration):
      if field.sourceName == "stack":
        # JS gives every Error an own, non-enumerable `stack`; the field must
        # stay visible to the closed schema, equality and path reads.
        emitter.line("if (Object.prototype.hasOwnProperty.call(fields, \"stack\")) Object.defineProperty(this, \"stack\", { value: fields.stack, writable: true, enumerable: true, configurable: true });")
  emitter.line("this.$gene_body = body.map(value => value === undefined ? null : value);")
  # An instance under construction is marked, so `$gene_set` can tell a ctor's
  # field write from an ordinary one. Without it, a ctor that fills two fields
  # could not run at all: the first path `set` triggered a whole-schema check while
  # the second field was still missing, and a type with more than one prop was
  # unconstructable. The VM's rule is that the in-progress `self` accepts
  # writes and the schema is checked at ctor completion (design.md §7.1.1);
  # this is what makes the two backends agree on it.
  #
  # Non-enumerable so the closed-schema loop over `Object.keys` cannot see it
  # and reject the instance for carrying an undeclared field.
  emitter.line("Object.defineProperty(this, Symbol.for(\"gene.record\"), { value: true });")
  emitter.line("if ($in_progress) Object.defineProperty(this, \"$gene_in_progress\", { value: true, writable: true, configurable: true, enumerable: false });")
  emitter.line("if (!$in_progress) { this.$gene_validate(); if (immutable) { Object.freeze(this.$gene_body); Object.freeze(this); } }")
  dec emitter.indent
  emitter.line("}")
  emitter.line("$gene_validate()" &
    (if emitter.typescript: ": void" else: "") & " {")
  inc emitter.indent
  var allowedFields = @[jsString("$gene_body")]
  for field in allFields(module, declaration):
    allowedFields.add jsString(field.sourceName)
  var allowedChecks: seq[string]
  for fieldName in allowedFields: allowedChecks.add "key !== " & fieldName
  emitter.line("for (const key of Object.keys(this)) if (" &
    (if allowedChecks.len == 0: "true" else: allowedChecks.join(" && ")) &
    ") $gene_type_error(" &
    jsString(declaration.sourceName & " field") &
    ", \"closed schema\", key);")
  for field in allFields(module, declaration):
    if not field.optional:
      emitter.line("if (!Object.prototype.hasOwnProperty.call(this, " &
        jsString(field.sourceName) & ")) $gene_type_error(" &
        jsString(declaration.sourceName & " field " & field.sourceName) &
        ", " & jsString(typeName(field.typ)) & ", undefined);")
    emitter.line("if (this[" & jsString(field.sourceName) & "] !== undefined) " &
      validatorName(field.typ) & "(this[" & jsString(field.sourceName) & "], " &
      jsString(declaration.sourceName & " field " & field.sourceName) & ");")
  let bodySchema = allBodySchema(module, declaration)
  emitter.line("if (this.$gene_body.length < " & $bodySchema.fixed.len &
    (if bodySchema.rest == nil:
      " || this.$gene_body.length > " & $bodySchema.fixed.len
     else: "") & ") $gene_type_error(" &
    jsString(declaration.sourceName & " body") & ", " &
    jsString(if bodySchema.rest == nil: $bodySchema.fixed.len & " values"
             else: $bodySchema.fixed.len & " or more values") &
    ", this.$gene_body);")
  for i, bodyType in bodySchema.fixed:
    emitter.line(validatorName(bodyType) & "(this.$gene_body[" & $i & "], " &
      jsString(declaration.sourceName & " body " & $i) & ");")
  if bodySchema.rest != nil:
    emitter.line("for (let i = " & $bodySchema.fixed.len &
      "; i < this.$gene_body.length; i++) " & validatorName(bodySchema.rest) &
      "(this.$gene_body[i], " &
      jsString(declaration.sourceName & " repeated body") & ");")
  dec emitter.indent
  emitter.line("}")
  let constructor = inheritedConstructor(module, declaration)
  if constructor != nil:
    var params: seq[string]
    for param in constructor.params:
      params.add fixedParamDeclaration(param, emitter.typescript)
    emitter.line("static $gene_new(" & params.join(", ") & ")" &
      (if emitter.typescript: ": " & declaration.emittedName else: "") & " {")
    inc emitter.indent
    emitter.line("const self = new " & declaration.emittedName & "({}, [], true);")
    emitter.beginWebErrorGuard(constructor.checkedErrors)
    emitter.emitFixedParameterBindings(constructor.params, declaration.sourceName & "/ctor")
    let body = emitter.emitExpr(constructor.body)
    emitter.line("void " & body & ";")
    # Construction is over: drop the marker, then check the schema once. This
    # is the point the VM checks at too — every declared field must be present
    # and well-typed before the instance escapes the ctor.
    emitter.line("delete self.$gene_in_progress;")
    emitter.line("self.$gene_validate();")
    emitter.line("return self;")
    emitter.endWebErrorGuard(constructor.checkedErrors, constructor.errorTypes,
                              declaration.sourceName & "/ctor")
    dec emitter.indent
    emitter.line("}")
  for methodDecl in declaration.methods:
    # A first-class Path carries Gene spelling, not the JS identifier. Use a
    # cross-module symbol so sends cannot accidentally invoke host properties.
    emitter.line("[Symbol.for(" & jsString("gene.path.method." & methodDecl.sourceName) &
      ")]() { return this." & methodDecl.emittedName & "; }")
    var params: seq[string]
    for param in methodDecl.params:
      params.add fixedParamDeclaration(param, emitter.typescript)
    emitter.line(methodDecl.emittedName & "(" & params.join(", ") & ")" &
      (if emitter.typescript: ": " & tsType(methodDecl.returnType) else: "") & " {")
    inc emitter.indent
    emitter.line("const self = this;")
    emitter.beginWebErrorGuard(methodDecl.checkedErrors)
    emitter.emitFixedParameterBindings(methodDecl.params,
      declaration.sourceName & "." & methodDecl.sourceName)
    emitter.emitMessageResult(methodDecl.body, methodDecl.returnType, methodDecl.generator,
      declaration.sourceName & "." & methodDecl.sourceName & " return")
    emitter.endWebErrorGuard(methodDecl.checkedErrors, methodDecl.errorTypes,
                              declaration.sourceName & "." & methodDecl.sourceName)
    dec emitter.indent
    emitter.line("}")
  dec emitter.indent
  emitter.line("}")
  emitter.line()

proc emitEnumDeclaration(emitter: var WebEmitter,
                         declaration: WebEnumDecl) =
  emitter.currentLoc = declaration.loc
  if emitter.typescript:
    var variants: seq[string]
    for variant in declaration.variants:
      variants.add "Readonly<{ $gene_tag: " &
        jsString(declaration.sourceName & "/" & variant.sourceName) &
        "; $gene_values: ReadonlyArray<unknown> }>"
    emitter.line("export type " & declaration.emittedName & " = " &
      variants.join(" | ") & ";")
  emitter.line("export const " & declaration.emittedName & " = Object.freeze({")
  inc emitter.indent
  for variant in declaration.variants:
    let tag = declaration.sourceName & "/" & variant.sourceName
    if variant.payload.len == 0:
      emitter.line(variant.emittedName & ": Object.freeze({ $gene_tag: " &
        jsString(tag) & ", $gene_values: Object.freeze([]) }),")
    else:
      var params: seq[string]
      var values: seq[string]
      for i, typ in variant.payload:
        params.add "value" & $i &
          (if emitter.typescript: ": " & tsType(typ) else: "")
        values.add "value" & $i
      emitter.line(variant.emittedName & ": (" & params.join(", ") & ")" &
        (if emitter.typescript: ": " & declaration.emittedName else: "") &
        " => Object.freeze({ $gene_tag: " & jsString(tag) &
        ", $gene_values: Object.freeze([" & values.join(", ") & "]) }),")
  dec emitter.indent
  emitter.line("});")
  emitter.line()

proc emitDefaultFactory(emitter: var WebEmitter, module: WebModule, fn: WebFunction) =
  emitter.currentLoc = fn.loc
  emitter.line("function " & fn.emittedName & "($gene_check_bound_self" &
    (if emitter.typescript: ": (value: unknown, where: string) => unknown" else: "") &
    " = value => value) {")
  inc emitter.indent
  emitter.emitValidators(WebModule(defaultBodies: @[fn], visibleTypes: module.visibleTypes,
    visibleEnums: module.visibleEnums, visibleProtocols: module.visibleProtocols), boundOnly = true)
  var params: seq[string]
  if emitter.typescript: params.add "this: unknown"
  for param in fn.params:
    params.add fixedParamDeclaration(param, emitter.typescript)
  emitter.line("return function(" & params.join(", ") & ")" &
    (if emitter.typescript: ": " & tsType(fn.returnType) else: "") & " {")
  inc emitter.indent
  emitter.line("const self = this;")
  emitter.beginWebErrorGuard(fn.checkedErrors)
  emitter.emitFixedParameterBindings(fn.params, fn.sourceName)
  emitter.emitMessageResult(fn.body, fn.returnType, fn.generator, fn.sourceName & " return")
  emitter.endWebErrorGuard(fn.checkedErrors, fn.errorTypes, fn.sourceName)
  dec emitter.indent
  emitter.line("};")
  dec emitter.indent
  emitter.line("}")
  emitter.line()

proc emitProtocolDeclaration(emitter: var WebEmitter,
                             declaration: WebProtocolDecl) =
  emitter.currentLoc = declaration.loc
  for messageDecl in declaration.ownMessages:
    if declaration.sourceName != "Callable":
      emitter.line("export const " & messageDecl.symbolName & " = Symbol(" &
        jsString(declaration.sourceName & ":" & messageDecl.sourceName) & ");")
  if emitter.typescript:
    emitter.line("export interface " & declaration.emittedName & " {")
    inc emitter.indent
    for messageDecl in declaration.messages:
      var params: seq[string]
      for param in messageDecl.params:
        params.add param.emittedName & (if param.optional: "?" else: "") & ": " & tsType(bindWebSelf(param.typ, webType(wtkAny)))
      emitter.line("[" & messageDecl.symbolName & "](" &
        params.join(", ") & "): " &
        tsType(bindWebSelf(messageDecl.returnType, webType(wtkAny))) & ";")
    dec emitter.indent
    emitter.line("}")
  if declaration.messages.len > 0:
    var members: seq[string]
    for messageDecl in declaration.messages:
      members.add(mangleWebName(messageDecl.sourceName) & ": " &
        messageDecl.symbolName)
    var defaults: seq[string]
    for message in declaration.messages:
      if message.defaultFactory.len > 0:
        defaults.add jsString(message.identity) & ": " & message.defaultFactory
    members.add "$defaults: Object.freeze({" & defaults.join(", ") & "})"
    emitter.line("export const " & declaration.emittedName &
      " = Object.freeze({" & members.join(", ") & "});")
  if declaration.messages.len > 0: emitter.line()

proc emitImplDeclaration(emitter: var WebEmitter,
                         implementation: WebImplDecl) =
  emitter.currentLoc = implementation.loc
  let builtinTarget = implementation.targetName in ["Nil", "Str", "List"]
  for implMethod in implementation.methods:
    if implMethod.defaultBody:
      let bound = if implMethod.annotationSelf == nil: "" else: validatorName(implMethod.annotationSelf)
      let factoryCall = implMethod.message.defaultFactory & "(" & bound & ")"
      if builtinTarget:
        let fnName = implFunctionName(implementation.protocolName, implementation.targetName,
          implMethod.message.sourceName)
        emitter.line("const " & fnName & "$body = " & factoryCall & ";")
        emitter.line("function " & fnName & "(self" & (if emitter.typescript: ": any" else: "") &
          ", ...args" & (if emitter.typescript: ": any[]" else: "") & ") { return " &
          fnName & "$body.apply(self, args" & (if emitter.typescript: " as any" else: "") & "); }")
      else:
        emitter.line("Object.defineProperty(" & mangleWebName(implementation.targetName) &
          ".prototype, " & implMethod.message.symbolName &
          ", { configurable: false, value: " & factoryCall & " });")
      continue
    if implMethod.inheritedTargetName.len > 0:
      emitter.line("Object.defineProperty(" & mangleWebName(implementation.targetName) &
        ".prototype, " & implMethod.message.symbolName & ", { configurable: false, value: " &
        mangleWebName(implMethod.inheritedTargetName) & ".prototype[" &
        implMethod.message.symbolName & "] });")
      continue
    var params: seq[string]
    if builtinTarget:
      let selfType = case implementation.targetName
        of "Nil": "null"
        of "Str": "string"
        else: "ReadonlyArray<unknown>"
      params.add "self" & (if emitter.typescript: ": " & selfType else: "")
    elif emitter.typescript:
      params.add "this: " & mangleWebName(implementation.targetName)
    for param in implMethod.params:
      params.add fixedParamDeclaration(param, emitter.typescript)
    if builtinTarget:
      emitter.line("function " & implFunctionName(implementation.protocolName,
        implementation.targetName, implMethod.message.sourceName) & "(" &
        params.join(", ") & ")" &
        (if emitter.typescript: ": " & tsType(implMethod.returnType) else: "") &
        " {")
    else:
      emitter.line("Object.defineProperty(" & mangleWebName(implementation.targetName) &
        ".prototype, " & implMethod.message.symbolName & ", { configurable: false, value: function(" &
        params.join(", ") & ")" &
        (if emitter.typescript: ": " & tsType(implMethod.returnType) else: "") & " {")
    inc emitter.indent
    if not builtinTarget: emitter.line("const self = this;")
    emitter.beginWebErrorGuard(implMethod.checkedErrors)
    emitter.emitFixedParameterBindings(implMethod.params,
      implementation.protocolName & ":" & implMethod.message.sourceName,
      offset = (if builtinTarget: 1 else: 0))
    emitter.emitMessageResult(implMethod.body, implMethod.returnType, implMethod.generator,
      implementation.protocolName & ":" & implMethod.message.sourceName & " return")
    emitter.endWebErrorGuard(implMethod.checkedErrors, implMethod.errorTypes,
                              implementation.protocolName & ":" & implMethod.message.sourceName)
    dec emitter.indent
    emitter.line(if builtinTarget: "}" else: "} });")
  if implementation.methods.len > 0: emitter.line()

proc emitCallableRuntime(emitter: var WebEmitter) =
  let a = if emitter.typescript: ": any" else: ""
  let arr = if emitter.typescript: ": any[]" else: ""
  emitter.line("export const $gene_callable_apply = Symbol.for(\"gene.Callable.apply\");")
  emitter.line("const $gene_callable_shape = Symbol.for(\"gene.callable_shape\");")
  emitter.line("function $gene_is_callable(value" & a & ") { return typeof value === \"function\" || (value != null && (value[Symbol.for(\"gene.callable_view\")] === true || typeof value[$gene_callable_apply] === \"function\")); }")
  emitter.line("function $gene_message_value(value" & a & ", required = value.length) { Object.defineProperty(value, Symbol.for(\"gene.message_value\"), { value: true }); if (required < value.length) Object.defineProperty(value, $gene_callable_shape, { value: { positionals: value.length, required, names: [], order: Array.from({length: value.length}, (_, i) => i) } }); return value; }")
  emitter.line("function $gene_path_value(value" & a & ") { Object.defineProperty(value, Symbol.for(\"gene.path_value\"), { value: true }); return value; }")
  emitter.line("function $gene_invoke_callable(target" & a & ", parts" & arr & ", supplied" & a & " = {}, site" & a & " = null, splices" & arr & " = [])" & a & " {")
  inc emitter.indent
  emitter.line("const args" & arr & " = []; const named = Object.assign(Object.create(null), supplied);")
  emitter.line("const merge = (props" & a & ") => { for (const key of Object.keys(props)) { if (props[key] === undefined) delete named[key]; else named[key] = props[key]; } };")
  emitter.line("for (let i = 0; i < parts.length; i++) { const part = parts[i]; if (!splices[i]) { args.push(part); } else if (Array.isArray(part)) { args.push(...part); } else if ($gene_is_node(part)) { merge(part.props); args.push(...part.body); } else if (part != null && Array.isArray(part.$gene_body)) { for (const key of Object.keys(part)) if (key !== \"$gene_body\") { if (part[key] === undefined) delete named[key]; else named[key] = part[key]; } args.push(...part.$gene_body); } else if (part != null && part.$gene_map === true) { for (const [key, value] of part) { const text = typeof key === \"symbol\" ? Symbol.keyFor(key) : key; if (typeof text !== \"string\") $gene_type_error(\"Callable spread key\", \"Sym or Str\", key); if (value === undefined) delete named[text]; else named[text] = value; } } else if (part != null && (Object.getPrototypeOf(part) === Object.prototype || Object.getPrototypeOf(part) === null)) { merge(part); } else { $gene_type_error(\"Callable spread\", \"List, Map, or Node\", part); } }")
  emitter.line("if (target != null && target[Symbol.for(\"gene.callable_view\")] === true) return target.invoke(args, named, site);")
  emitter.line("if (typeof target === \"function\") {")
  inc emitter.indent
  emitter.line("if (target.prototype && typeof target.prototype.$gene_validate === \"function\") return new target(named, args);")
  emitter.line("const shape = target[$gene_callable_shape];")
  emitter.line("if (shape) {")
  inc emitter.indent
  emitter.line("if (args.length < (shape.required ?? shape.positionals) || args.length > shape.positionals) throw new $gene_runtime_fault({ _msg: \"function expects \" + shape.positionals + \" positional arguments\" }, [], true);")
  emitter.line("const ordered" & arr & " = shape.order.map((entry" & a & ") => typeof entry === \"number\" ? (entry < args.length ? args[entry] : $gene_missing) : Object.prototype.hasOwnProperty.call(named, entry) ? named[entry] : $gene_missing);")
  emitter.line("if (shape.namedRest) {")
  inc emitter.indent
  emitter.line("const extra" & a & " = Object.create(null);")
  emitter.line("for (const key of Object.keys(named)) if (!shape.names.includes(key)) extra[key] = named[key];")
  emitter.line("ordered.push(extra);")
  dec emitter.indent
  emitter.line("} else {")
  inc emitter.indent
  emitter.line("for (const key of Object.keys(named)) if (!shape.names.includes(key)) throw new $gene_runtime_fault({ _msg: \"unexpected named argument: \" + key }, [], true);")
  dec emitter.indent
  emitter.line("}")
  emitter.line("return target(...ordered);")
  dec emitter.indent
  emitter.line("}")
  emitter.line("if (Object.keys(named).length !== 0) throw new $gene_runtime_fault({ _msg: \"unexpected named argument\" });")
  emitter.line("if (args.length !== target.length) throw new $gene_runtime_fault({ _msg: \"function expects \" + target.length + \" positional arguments\" });")
  emitter.line("return target(...args);")
  dec emitter.indent
  emitter.line("}")
  emitter.line("if (target != null && typeof target[$gene_callable_apply] === \"function\") return target[$gene_callable_apply](new GeneNode(Symbol.for(\"Call\"), { named, site }, args));")
  emitter.line("return $gene_type_error(\"Callable target\", \"Callable\", target);")
  dec emitter.indent
  emitter.line("}")
  emitter.line("export class GeneCallableView {")
  inc emitter.indent
  emitter.line(if emitter.typescript:
    "#target: any; #positional: any[]; #rest: any; #named: Record<string, any>; #result: any; #errors: any[] | null;"
    else: "#target; #positional; #rest; #named; #result; #errors;")
  emitter.line("constructor(target" & a & ", positional" & arr & ", rest" & a & ", named" & a & ", result" & a & ", errors" & a & ") {")
  inc emitter.indent
  emitter.line("if (!$gene_is_callable(target)) $gene_type_error(\"Callable target\", \"Callable\", target);")
  emitter.line("this.#target = target; this.#positional = positional; this.#rest = rest; this.#named = named; this.#result = result; this.#errors = errors;")
  emitter.line("Object.defineProperty(this, Symbol.for(\"gene.callable_view\"), { value: true });")
  dec emitter.indent
  emitter.line("}")
  emitter.line("invoke(args" & arr & ", named" & a & " = {}, site" & a & " = null)" & a & " {")
  inc emitter.indent
  emitter.line("if (args.length < this.#positional.length || (this.#rest === null && args.length !== this.#positional.length)) $gene_type_error(\"Callable arguments\", \"the declared positional call shape\", args);")
  emitter.line("const checked = args.map((value, i) => (i < this.#positional.length ? this.#positional[i] : this.#rest)(value, \"Callable argument \" + i));")
  emitter.line("const checkedNamed" & a & " = {};")
  emitter.line("for (const key of Object.keys(named)) { if (!Object.prototype.hasOwnProperty.call(this.#named, key)) $gene_type_error(\"Callable named argument '\" + key + \"'\", \"a declared name\", named[key]); Object.defineProperty(checkedNamed, key, { value: this.#named[key][0](named[key], \"Callable named argument '\" + key + \"'\"), enumerable: true }); }")
  emitter.line("for (const key of Object.keys(this.#named)) if (this.#named[key][1] && !Object.prototype.hasOwnProperty.call(named, key)) $gene_type_error(\"Callable named argument '\" + key + \"'\", \"a supplied value\", undefined);")
  emitter.line("try { return this.#result($gene_invoke_callable(this.#target, checked, checkedNamed, site), \"Callable result\"); } catch (error) {")
  inc emitter.indent
  emitter.line("throw $gene_error_contract(error, this.#errors, \"Callable contract\");")
  dec emitter.indent
  emitter.line("}")
  dec emitter.indent
  emitter.line("}")
  emitter.line("toJSON() { throw new $gene_runtime_type_error(\"Callable views are not serializable\"); }")
  dec emitter.indent
  emitter.line("}")

include ./web_errors

proc portableSourceName(module: WebModule): string =
  ## What a generated artifact calls its source. An absolute path would make
  ## the same module emit different bytes in different checkouts, and with them
  ## a different content-addressed asset. A file is named by its file name; the
  ## source map embeds the source text, so nothing needs the path to find it. An
  ## embedded block already carries a stable identity instead of a path.
  if module.embedded or module.hostModule: module.sourcePath
  else: extractFilename(module.sourcePath)

proc emitModule(module: WebModule, typescript: bool,
                lineLocs: var seq[SourceLoc]): string =
  let nominalTypes = nominalTypeNames(module)
  let errorTypes = errorTypeNames(module)
  var emitter = WebEmitter(typescript: typescript, nominalTypes: nominalTypes,
                           errorTypes: errorTypes)
  emitter.line("// Generated from " & module.portableSourceName & "; target es2022.")
  emitter.emitErrorRuntime()
  for imported in module.imports:
    emitter.currentLoc = imported.loc
    var selections: seq[string]
    for selection in imported.selections:
      let sourceName = mangleWebName(selection.sourceName)
      let localName = mangleWebName(selection.localName)
      if sourceName == localName: selections.add sourceName
      else: selections.add sourceName & " as " & localName
    let target = "./" & splitFile(imported.resolvedPath).name &
      (if typescript: ".js" else: ".mjs")
    if selections.len == 0:
      emitter.line("import " & jsString(target) & ";")
    else:
      emitter.line("import { " & selections.join(", ") & " } from " &
                   jsString(target) & ";")
      if imported.reexport:
        var names: seq[string]
        for selection in imported.selections:
          names.add mangleWebName(selection.localName)
        emitter.line("export { " & names.join(", ") & " };")
  if typescript:
    for name, target in module.emittedAliases:
      emitter.line("export type " & mangleWebName(name) & " = " &
        tsType(bindWebSelf(target, webType(wtkAny))) & ";")
  for extern in module.externs:
    emitter.currentLoc = extern.loc
    emitter.line("import { " & extern.importName & " as " &
                 extern.emittedName & " } from " &
                 jsString(extern.modulePath) & ";")
  emitter.currentLoc = SourceLoc()
  if module.imports.len > 0 or module.externs.len > 0: emitter.line()
  var needsNode = false
  var needsRange = false
  var needsPath = false
  var needsStream = false
  var needsAsync = false
  var needsDom = false
  var needsMap = false
  let needsPathRuntime = moduleUsesExprKind(module, {wekSelector, wekPathOp, wekSetPath})
  let needsCallable = needsPathRuntime or moduleUsesTypeKind(module, wtkCallable) or
    moduleExprUsesTypeKind(module, wtkCallable) or
    moduleUsesExprKind(module, {wekCallableCall, wekMessage, wekSelector}) or
    moduleUsesTypeKind(module, wtkStream) or
    module.functions.anyIt(it.generator) or
    moduleUsesBuiltin(module, ["to_stream", "map", "filter_map", "filter",
      "map_map", "map_filter_map", "map_filter", "map_each",
      "take", "into", "each"]) or
    module.impls.anyIt(it.protocolName == "Callable")
  var needsOptional = (module.functions & module.defaultBodies).anyIt(it.params.anyIt(it.optional))
  for typ in module.types:
    for msg in typ.methods: needsOptional = needsOptional or msg.params.anyIt(it.optional)
    if typ.constructor != nil: needsOptional = needsOptional or typ.constructor.params.anyIt(it.optional)
  for impl in module.impls:
    for msg in impl.methods: needsOptional = needsOptional or msg.params.anyIt(it.optional)
  needsOptional = needsOptional or module.moduleAny(usesOptionalParameters)
  let needsMissing = needsCallable or needsOptional or moduleUsesExprKind(module, {wekMissing}) or
    module.functions.anyIt(it.namedRest.namedRest or it.params.anyIt(it.named))
  if needsMissing:
    let a = if typescript: ": any" else: ""
    emitter.line("const $gene_missing" & a & " = Object.freeze({ [Symbol.for(\"gene.call.missing\")]: true });")
    emitter.line("function $gene_is_missing(value" & a & ") { return value != null && value[Symbol.for(\"gene.call.missing\")] === true; }")
  if moduleUsesBuiltin(module, ["leaf?"]):
    # The VM's `leaf?`: absence and scalar values are leaves; callables and
    # structured values are not. Browsers spell Int as bigint and F64 as
    # number, and neither is an object.
    let params = if typescript: "value: any" else: "value"
    let returns = if typescript: ": boolean" else: ""
    emitter.line("function $gene_leaf(" & params & ")" & returns &
      " { return value == null || (typeof value !== \"object\" && typeof value !== \"function\"); }")
    emitter.line()
  let needsIntDivisor = moduleUsesDivision(module, wtkInt)
  let needsF64Divisor = moduleUsesDivision(module, wtkF64)
  # A negative index counts from the end (design §1/§2, `users/-1/name`), and
  # the VM applies that to every indexed container through `readIndex` and
  # `updateIndex`. JS has no such rule and fails *silently* in both directions:
  # `a[-1]` reads `undefined`, and `a[-1] = v` writes an expando property the
  # array never sees. Emitting a bare `a[i]` therefore made the same source mean
  # two different things per backend, with no error on either side.
  let needsIndex =
    needsPathRuntime or moduleUsesExprKind(module, {wekPath}) or
    moduleUsesBuiltin(module, ["List/get"]) or
    moduleUsesTypeKind(module, wtkBuffer) or
    moduleExprUsesTypeKind(module, wtkBuffer)
  needsNode = needsCallable or needsMissing or moduleUsesTypeKind(module, wtkNode) or
    moduleUsesExprKind(module, {wekNode, wekSend}) or
    needsIntDivisor or needsF64Divisor or # the divisor guards raise a Gene node
    needsIndex or                         # and so do the index/text guards
    moduleUsesBuiltin(module, ["str/slice_bytes"])
  for fn in module.functions:
    for param in fn.params:
      if param.named and not param.optional: needsNode = true
  needsRange = needsPathRuntime or moduleUsesTypeKind(module, wtkRange) or
    moduleUsesExprKind(module, {wekRange})
  needsPath = needsPathRuntime or moduleUsesExprKind(module, {wekPath}) or
    moduleUsesBuiltin(module, ["delete"])
  needsDom = moduleUsesExprKind(module, {wekDomRender})
  let needsDomEvents = moduleUsesExprKind(module, {wekDomListener}) or
    moduleUsesTypeKind(module, wtkDomTarget)
  # `Present` can hold any non-nil structured value. A module that compares
  # Present operands may therefore reach the Map/object/Range branches of
  # `$gene_equal` even when it never spells `Any` or constructs a container.
  let needsPresentEquality =
    moduleUsesTypeKind(module, wtkPresent) or
    moduleExprUsesTypeKind(module, wtkPresent)
  needsMap = moduleUsesTypeKind(module, wtkMap) or
    moduleUsesExprKind(module, {wekMap}) or
    moduleUsesBuiltin(module, ["map_size", "map_empty?", "map_map",
      "map_filter", "map_filter_map", "map_each"])
  let needsMapEquality =
    needsMap or moduleExprUsesTypeKind(module, wtkMap) or
    needsPresentEquality
  let needsPropMap = moduleUsesTypeKind(module, wtkPropMap) or
    moduleExprUsesTypeKind(module, wtkPropMap) or needsPath or
    moduleUsesBuiltin(module, ["json/parse", "map_size", "map_empty?",
      "map_map", "map_filter", "map_filter_map", "map_each"])
  needsStream = needsPathRuntime or moduleUsesTypeKind(module, wtkStream)
  # Keyed on what the emitted code actually references, not on `fn.async`: a
  # function is async as soon as it calls one, and such a caller may never touch
  # `scope`, `spawn`, `await`, or a `Task` value of its own.
  needsAsync = moduleUsesTypeKind(module, wtkTask) or
    moduleExprUsesTypeKind(module, wtkTask) or
    moduleUsesExprKind(module, {wekScope, wekSpawn, wekAwait})
  let needsGeneCatch = moduleUsesGeneCatch(module)
  let needsPatternFields = moduleUsesSymbolHeadPattern(module)
  let needsNodeBrand = needsNode or needsPath or needsDom or needsPatternFields
  for fn in module.functions:
    if fn.generator: needsStream = true
  if moduleUsesBuiltin(module, ["to_stream", "map", "filter_map", "filter",
      "map_map", "map_filter_map", "map_filter", "map_each",
      "take", "into", "each"]):
    needsStream = true
  if needsAsync or needsGeneCatch:
    # Cancellation is branded with a registry symbol, not a `kind` string: a
    # nominal Gene type may declare its own `^kind Str` field, and a structural
    # test would make `(fail (T ^kind "gene_cancellation"))` uncatchable. A
    # symbol key cannot collide with a Gene field name, and `Symbol.for` is the
    # one identity that survives the module boundary the class does not.
    emitter.line("const $gene_cancellation = Symbol.for(\"gene.cancellation\");")
    emitter.line()
  if needsNodeBrand:
    # Same reasoning for node identity. `instanceof GeneNode` is false for a node
    # built in another module, which silently turned an imported node's prop read
    # into `undefined` and would keep catch type tests from ever matching.
    emitter.line("const $gene_node = Symbol.for(\"gene.node\");")
    # A type predicate, not a `boolean`: a Gene catch variable is `unknown` under
    # strict TypeScript, and the pattern tests that follow read `.head`/`.props`.
    emitter.line("function $gene_is_node(value" &
      (if typescript: ": unknown" else: "") & ")" &
      (if typescript:
         ": value is { head: any; props: Record<string, unknown>; body: unknown[] }"
       else: "") &
      " { return typeof value === \"object\" && value !== null && " &
      "$gene_node in value; }")
    emitter.line()
  if needsPatternFields:
    # A symbol-head pattern matches a type instance *or* Gene node data with
    # that head, exactly as the VM does, so its accessors have to read both
    # shapes. Presence is separate from value: naming an absent optional field
    # is a non-match in the VM, not a binding of `nil`.
    let valueParam = if typescript: "value: unknown" else: "value"
    let keyParam = if typescript: "key: string" else: "key"
    emitter.line("function $gene_has_field(" & valueParam & ", " & keyParam &
      ")" & (if typescript: ": boolean" else: "") &
      " { return $gene_is_node(value) ? " &
      "Object.prototype.hasOwnProperty.call(value.props, key) : " &
      "Object.prototype.hasOwnProperty.call(value" &
      (if typescript: " as object" else: "") & ", key); }")
    emitter.line("function $gene_field(" & valueParam & ", " & keyParam & ")" &
      (if typescript: ": any" else: "") &
      " { return $gene_is_node(value) ? value.props[key] : (value" &
      (if typescript: " as Record<string, unknown>" else: "") & ")[key]; }")
    emitter.line("function $gene_body_of(" & valueParam & ")" &
      (if typescript: ": unknown[]" else: "") &
      " { return $gene_is_node(value) ? value.body : (value" &
      (if typescript: " as { $gene_body: unknown[] }" else: "") &
      ").$gene_body; }")
    emitter.line()
  if needsPropMap:
    let dynamic = if typescript: ": any" else: ""
    emitter.line("const $gene_prop_order = Symbol.for(\"gene.prop-order\");")
    emitter.line("function $gene_prop_map(entries" & dynamic & ")" & dynamic & " {")
    inc emitter.indent
    emitter.line("const value = Object.fromEntries(entries.map((entry" & dynamic & ") => [entry[0], entry[1] === undefined ? null : entry[1]]));")
    emitter.line("Object.defineProperty(value, $gene_prop_order, { value: entries.map((entry" & dynamic & ") => entry[0]) });")
    emitter.line("return value;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_prop_pairs(value" & dynamic & ")" & dynamic & " {")
    inc emitter.indent
    emitter.line("const keys = value[$gene_prop_order] ?? Object.keys(value);")
    emitter.line("return keys.filter((key" & dynamic & ") => Object.prototype.hasOwnProperty.call(value, key) && value[key] !== undefined).map((key" & dynamic & ") => [key, value[key]]);")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if moduleUsesTypeKind(module, wtkList) or moduleExprUsesTypeKind(module, wtkList):
    let dynamic = if typescript: ": any" else: ""
    emitter.line("function $gene_list_push(target" & dynamic & ", value" & dynamic & ")" & dynamic & " { const stored = value === undefined ? null : value; target.push(stored); return stored; }")
    emitter.line()
  let needsNamespaceRuntime = module.namespaces.len > 0 or
    moduleUsesTypeKind(module, wtkNamespace) or
    moduleExprUsesTypeKind(module, wtkNamespace)
  if needsNamespaceRuntime:
    let dynamic = if typescript: ": any" else: ""
    emitter.line("function $gene_is_namespace(value" & dynamic & ")" &
      (if typescript: ": boolean" else: "") & " {")
    inc emitter.indent
    emitter.line("return value != null && typeof value === \"object\" && " &
      "!Array.isArray(value) && value[Symbol.for(\"gene.namespace\")] === true;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_namespace(members" & dynamic & ")" & dynamic & " {")
    inc emitter.indent
    emitter.line("Object.defineProperty(members, Symbol.for(\"gene.namespace\"), { value: true });")
    emitter.line("return Object.freeze(members);")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if moduleUsesBuiltin(module, ["namespace_lookup"]):
    let dynamic = if typescript: ": any" else: ""
    emitter.line("function $gene_namespace_lookup(namespace" & dynamic &
      ", key" & (if typescript: ": string" else: "") & ")" & dynamic & " {")
    inc emitter.indent
    emitter.line("return Object.prototype.hasOwnProperty.call(namespace, key) ? namespace[key] : null;")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if needsMap:
    emitter.line("export class GeneMap" &
      (if typescript: "<K, V>" else: "") & " {")
    inc emitter.indent
    if typescript: emitter.line("private items: Array<[K, V]> = [];")
    emitter.line((if typescript: "readonly " else: "") & "$gene_map = true;")
    emitter.line("constructor(entries" &
      (if typescript: ": Iterable<[K, V]> = []" else: " = []") &
      ") { this.items = []; for (const [key, value] of entries) this.#insert(key, value); }")
    emitter.line("get size()" & (if typescript: ": number" else: "") &
      " { return this.items.length; }")
    emitter.line((if typescript: "private " else: "") & "indexOf(key" &
      (if typescript: ": K" else: "") & ")" &
      (if typescript: ": number" else: "") &
      " { return this.items.findIndex(entry => $gene_equal(entry[0], key)); }")
    emitter.line("get(key" & (if typescript: ": K" else: "") & ")" &
      (if typescript: ": V | null" else: "") &
      " { const index = this.indexOf(key); return index < 0 ? null : this.items[index][1]; }")
    emitter.line("has(key" & (if typescript: ": K" else: "") & ")" &
      (if typescript: ": boolean" else: "") &
      " { return this.indexOf(key) >= 0; }")
    emitter.line("delete(key" & (if typescript: ": K" else: "") & ")" &
      (if typescript: ": void" else: "") &
      " { const index = this.indexOf(key); if (index >= 0) this.items.splice(index, 1); }")
    let nilValue = if typescript: "null as unknown as V" else: "null"
    emitter.line("#insert(key" & (if typescript: ": K, value: V" else: ", value") &
      ")" & (if typescript: ": this" else: "") &
      " { if (value === undefined) value = " & nilValue &
      "; const index = this.indexOf(key); if (index < 0) this.items.push([key, value]); else this.items[index][1] = value; return this; }")
    emitter.line("[Symbol.iterator]()" &
      (if typescript: ": Iterator<[K, V]>" else: "") &
      " { return this.items[Symbol.iterator](); }")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if needsNode or needsPath or needsDom:
    emitter.line("export class GeneNode {")
    inc emitter.indent
    let publicField = if typescript: "public " else: ""
    emitter.line((if typescript: "readonly " else: "") &
      "[$gene_node] = true;")
    emitter.line("constructor(" & publicField & "head" &
      (if typescript: ": any" else: "") & ", " & publicField & "props" &
      (if typescript: ": Record<string, unknown> = {}" else: " = {}") &
      ", " & publicField & "body" &
      (if typescript: ": unknown[] = []" else: " = []") & ", immutable" &
      (if typescript: ": boolean = false" else: " = false") & ") {}")
    # Parameter properties initialize TS output; the runnable ESM is emitted
    # directly, so give both artifacts the same explicit assignments.
    emitter.lines[^1] = emitter.lines[^1][0 .. ^4] & " { this.head = head; this.props = props; this.body = body; if (immutable) { Object.freeze(this.props); Object.freeze(this.body); Object.freeze(this); } }"
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if needsIntDivisor or needsF64Divisor:
    # A zero divisor is a catchable Gene error in the VM for both numeric types
    # (`vm.nim` `biDiv`/`biRem`), so raise the VM's own value rather than
    # letting JS return Infinity or throw a RangeError.
    let divisionByZero = "throw new $gene_runtime_fault(" &
      "{ _msg: \"division by zero\" }, [], true);"
    if needsIntDivisor:
      let intType = if typescript: ": bigint" else: ""
      emitter.line("function $gene_int_divisor(divisor" & intType & ")" &
        intType & " { if (divisor === 0n) " & divisionByZero &
        " return divisor; }")
    if needsF64Divisor:
      let f64Type = if typescript: ": number" else: ""
      emitter.line("function $gene_f64_divisor(divisor" & f64Type & ")" &
        f64Type & " { if (divisor === 0) " & divisionByZero &
        " return divisor; }")
    emitter.line()
  if needsIndex:
    # The two halves of the VM's index rule, kept separate because they differ
    # exactly as `readIndex` and `updateIndex` do: a read past either end is
    # `VOID`, a write past either end raises.
    #
    # `.at()` is the native-looking answer for the read and is not usable: it
    # measured ~40x slower than `[]` on a `Float64Array` (0.55 -> 22 ns per
    # element), and typed-array loops are the one place this profile cannot
    # afford that. An inlined compare costs nothing measurable.
    let anyType = if typescript: ": any" else: ""
    let numType = if typescript: ": number" else: ""
    let strType = if typescript: ": string" else: ""
    emitter.line("function $gene_index_value(index" & anyType & ")" & numType & " {")
    inc emitter.indent
    emitter.line("if (typeof index === \"bigint\") { if (index < -9223372036854775808n || index > 9223372036854775807n) throw new $gene_runtime_fault({ _msg: \"index is out of range\" }, [], true); return Number(index); }")
    emitter.line("if (!Number.isInteger(index)) throw new $gene_runtime_fault({ _msg: \"index must be a whole number\" }, [], true);")
    emitter.line("if (index >= 9223372036854775808 || index < -9223372036854775808) throw new $gene_runtime_fault({ _msg: \"index is out of range\" }, [], true);")
    emitter.line("return index;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_buffer_length(length" & anyType & ")" & numType & " { const n = $gene_index_value(length); if (n < 0) throw new $gene_runtime_fault({ _msg: \"buffer length must be non-negative\" }, [], true); return n; }")
    emitter.line("function $gene_at(seq" & anyType & ", index" & anyType &
      ")" & anyType &
      " { index = $gene_index_value(index); const found = index < 0 ? seq[seq.length + index] : seq[index]; return found === undefined ? null : found; }")
    emitter.line("function $gene_buffer_int_at(seq" & anyType & ", index" & anyType & ")" & anyType &
      " { const value = $gene_at(seq, index); return value == null ? null : BigInt(value); }")
    emitter.line("function $gene_index(name" & strType & ", length" & numType &
      ", index" & anyType & ")" & numType &
      " { index = $gene_index_value(index); const at = index < 0 ? length + index : index;" &
      " if (at < 0 || at >= length) throw new $gene_runtime_fault(" &
      "{ _msg: name + \" index out of range: \" + index }, [], true);" &
      " return at; }")
    # The receiver-is-not-a-simple-name fallback: `$gene_index` needs the length,
    # and re-emitting a non-trivial receiver to read `.length` would evaluate it
    # twice. Callers with a plain identifier inline the assignment instead,
    # which keeps the `a[i] = v` shape the typed-array path depends on.
    emitter.line("function $gene_put(seq" & anyType & ", index" & numType &
      ", value" & anyType & ", name" & strType & ")" & anyType &
      " { seq[$gene_index(name, seq.length, index)] = value; }")
    emitter.line("const $gene_buffer_limits" & (if typescript: ": Record<string, [bigint, bigint]>" else: "") & " = { I8: [-128n, 127n], U8: [0n, 255n], I16: [-32768n, 32767n], U16: [0n, 65535n], I32: [-2147483648n, 2147483647n], U32: [0n, 4294967295n] };")
    emitter.line("function $gene_buffer_value(value" & anyType & ", kind" & strType & ", where" & strType & ")" & numType & " {")
    inc emitter.indent
    emitter.line("if (kind === \"F32\" || kind === \"F64\") { if (typeof value !== \"number\" || (kind === \"F32\" && Number.isFinite(value) && Math.abs(value) > 3.4028234663852886e38)) $gene_type_error(where, kind, value); return value; }")
    emitter.line("const bounds = $gene_buffer_limits[kind]; if (typeof value !== \"bigint\" || value < bounds[0] || value > bounds[1]) $gene_type_error(where, kind, value); return Number(value);")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_buffer_bound(value" & anyType & ", length" & numType & ", where" & strType & ")" & numType & " { const n = $gene_index_value(value); if (n < 0 || n > length) throw new $gene_runtime_fault({ _msg: where + \" range endpoint is out of range\" }, [], true); return n; }")
    emitter.line("function $gene_buffer_set(target" & anyType & ", index" & anyType & ", value" & anyType & ", kind" & strType & ")" & anyType & " { const at = $gene_index(\"Buffer/set\", target.length, index); const stored = $gene_buffer_value(value, kind, \"Buffer/set item\"); target[at] = stored; return value; }")
    emitter.line("function $gene_buffer_fill(target" & anyType & ", value" & anyType & ", kind" & strType & ", first" & anyType & " = 0, last" & anyType & " = target.length)" & anyType & " {")
    inc emitter.indent
    emitter.line("const stored = $gene_buffer_value(value, kind, \"Buffer/fill item\"); first = $gene_buffer_bound(first, target.length, \"Buffer/fill\"); last = $gene_buffer_bound(last, target.length, \"Buffer/fill\");")
    emitter.line("if (last < first) throw new $gene_runtime_fault({ _msg: \"Buffer/fill: end is before start\" }, [], true); target.fill(stored, first, last); return null;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_buffer_copy(target" & anyType & ", source" & anyType & ", first" & anyType & " = undefined, last" & anyType & " = undefined, offset" & anyType & " = 0)" & anyType & " {")
    inc emitter.indent
    emitter.line("if (first === undefined) { if (target.length !== source.length) throw new $gene_runtime_fault({ _msg: \"Buffer/copy_from: whole-buffer copy needs equal lengths\" }, [], true); first = 0; last = source.length; }")
    emitter.line("first = $gene_buffer_bound(first, source.length, \"Buffer/copy_from\"); last = $gene_buffer_bound(last, source.length, \"Buffer/copy_from\"); offset = $gene_buffer_bound(offset, target.length, \"Buffer/copy_from\");")
    emitter.line("if (last < first || last - first > target.length - offset) throw new $gene_runtime_fault({ _msg: \"Buffer/copy_from: invalid range or destination capacity\" }, [], true); target.set(source.subarray(first, last), offset); return null;")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if needsRange:
    emitter.line("export class GeneRange {")
    inc emitter.indent
    let fieldTypes = if typescript: ": bigint" else: ""
    let rangePublic = if typescript: "public " else: ""
    emitter.line("constructor(" & rangePublic & "start" & fieldTypes & ", " &
      rangePublic & "stop" & fieldTypes & ", " & rangePublic & "step" &
      fieldTypes & " = 1n, " & rangePublic & "inclusive" &
      (if typescript: ": boolean" else: "") & " = false, " & rangePublic &
      "startExcluded" & (if typescript: ": boolean" else: "") & " = false) {")
    inc emitter.indent
    emitter.line("this.start = start; this.stop = stop; this.step = step; this.inclusive = inclusive; this.startExcluded = startExcluded;")
    emitter.line("if (step === 0n) throw new $gene_runtime_range_error(\"range step must not be zero\");")
    dec emitter.indent
    emitter.line("}")
    emitter.line("*[Symbol.iterator]()" &
      (if typescript: ": Generator<bigint>" else: "") & " {")
    inc emitter.indent
    emitter.line("const forward = this.step > 0n;")
    emitter.line("for (let value = this.startExcluded ? this.start + this.step : this.start; forward ? (this.inclusive ? value <= this.stop : value < this.stop) : (this.inclusive ? value >= this.stop : value > this.stop); value += this.step) yield value;")
    dec emitter.indent
    emitter.line("}")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if moduleUsesBuiltin(module, ["size"]):
    emitter.line("function $gene_size(value" &
      (if typescript: ": any" else: "") & ")" &
      (if typescript: ": bigint" else: "") &
      " { if (Array.isArray(value) || typeof value === \"string\") return BigInt(value.length); if (value != null && typeof value === \"object\" && !Array.isArray(value) && (value.$gene_map === true || Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null)) return $gene_raise_type_error(\"size\", \"a list-like value; use $map_size for a Map's entries\", value); return BigInt(value.size); }")
  if moduleUsesBuiltin(module, ["map_size", "map_empty?"]):
    emitter.line("function $gene_map_size(value" &
      (if typescript: ": any" else: "") & ")" &
      (if typescript: ": bigint" else: "") &
      " { return BigInt(value != null && value.$gene_map === true ? value.size : Object.keys(value ?? {}).length); }")
  if needsStream:
    emitter.line("export const GeneEndOfStream" & (if typescript: ": any" else: "") & " = $gene_end_of_stream;")
    emitter.line("export class GeneStream" &
      (if typescript: "<T>" else: "") & " {")
    inc emitter.indent
    if typescript:
      emitter.line("private buffered: IteratorResult<T> | undefined;")
      emitter.line("private closed = false;")
      emitter.line("private pulling = false;")
      emitter.line("private source: Iterator<T> | undefined;")
      emitter.line("private upstream: GeneStream<any> | undefined;")
      emitter.line("private checkFailure: ((error: unknown) => unknown) | undefined;")
      emitter.line("private checkItem: ((item: unknown) => T) | undefined;")
    let privateField = if typescript: "private " else: ""
    emitter.line("constructor(source" &
      (if typescript: ": Iterator<T> | undefined" else: "") &
      ", upstream" & (if typescript: "?: GeneStream<any>" else: "") &
      ", checkFailure" & (if typescript: "?: (error: unknown) => unknown" else: "") &
      ", checkItem" & (if typescript: "?: (item: unknown) => T" else: "") &
      ") { this.source = source; this.upstream = upstream; this.checkFailure = checkFailure; this.checkItem = checkItem; this.buffered = undefined; this.closed = false; this.pulling = false; }")
    emitter.line(privateField & "checked" & (if typescript: "<R>" else: "") &
      "(operation" & (if typescript: ": () => R" else: "") & ")" &
      (if typescript: ": R" else: "") &
      " { try { return operation(); } catch (primary) { try { this.close(); } catch (_) {} throw this.checkFailure ? this.checkFailure(primary) : primary; } }")
    emitter.line(privateField & "pull()" &
      (if typescript: ": IteratorResult<T>" else: "") & " {")
    inc emitter.indent
    emitter.line("if (this.buffered !== undefined) return this.buffered;")
    emitter.line("if (this.closed) return { done: true, value: undefined };")
    emitter.line("if (this.pulling) throw new $gene_runtime_error(\"a Stream cannot be pulled reentrantly\");")
    emitter.line("this.pulling = true;")
    emitter.line("try { while (!this.closed && this.source) { const item = this.source.next(); if (this.closed) break; if (item.done) { this.close(); break; } if (item.value !== undefined) { this.buffered = item; return item; } } return { done: true, value: undefined }; } catch (primary) { try { this.close(); } catch (_) {} throw primary; } finally { this.pulling = false; }")
    dec emitter.indent
    emitter.line("}")
    emitter.line("has_next()" & (if typescript: ": boolean" else: "") &
      " { if (this.checkItem) { if (this.closed || !this.upstream) return false; return this.checked(() => { if (!this.upstream" &
      (if typescript: "!" else: "") & ".has_next()) { this.close(); return false; } return !this.closed; }); } return !this.pull().done; }")
    emitter.line("peek()" & (if typescript: ": T" else: "") & " {")
    inc emitter.indent
    emitter.line("if (this.checkItem) { if (!this.has_next()) throw $gene_end_of_stream_failure(); const source = this.upstream" &
      (if typescript: "!" else: "") & ", check = this.checkItem; return this.checked(() => check(source.peek())); }")
    emitter.line("const item = this.pull(); if (item.done) throw $gene_end_of_stream_failure(); return item.value;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("next()" & (if typescript: ": T" else: "") & " {")
    inc emitter.indent
    emitter.line("if (this.checkItem) { const item = this.peek(); this.checked(() => this.upstream" &
      (if typescript: "!" else: "") & ".next()); return item; }")
    emitter.line("const item = this.pull(); if (item.done) throw $gene_end_of_stream_failure(); this.buffered = undefined; return item.value;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("close()" & (if typescript: ": null" else: "") & " {")
    inc emitter.indent
    emitter.line("if (this.closed) return null; this.closed = true; this.buffered = undefined;")
    emitter.line("const source = this.source, upstream = this.upstream; this.source = undefined; this.upstream = undefined;")
    emitter.line("let failed = false, first" & (if typescript: ": unknown" else: "") & ";")
    emitter.line("try { if (source && typeof source.return === \"function\") { let ending = source.return(); while (!ending.done) ending = source.next(); } } catch (error) { failed = true; first = error; }")
    emitter.line("try { if (upstream) upstream.close(); } catch (error) { if (!failed) { failed = true; first = error; } } if (failed) throw this.checkFailure ? this.checkFailure(first) : first; return null;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("detach()" & (if typescript: ": void" else: "") &
      " { this.upstream = undefined; }")
    emitter.line("*[Symbol.iterator]()" &
      (if typescript: ": Generator<T, void, unknown>" else: "") & " {")
    inc emitter.indent
    emitter.line("try { while (this.has_next()) yield this.next(); } finally { this.close(); }")
    dec emitter.indent
    emitter.line("}")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
    if moduleUsesBuiltin(module, ["map", "filter_map", "filter",
        "map_map", "map_filter_map", "map_filter", "map_each",
        "take", "into", "each"]):
      let anyType = if typescript: ": any" else: ""
      emitter.line("function $gene_stream_map(source" & anyType & ", mapper" &
        anyType & ", dropNil = false, filtering = false)" & anyType & " {")
      inc emitter.indent
      emitter.line("const mapValue = (item" & anyType & ") => { const value = $gene_invoke_callable(mapper, [item]); return value === undefined && !filtering ? null : value; };")
      emitter.line("if (Array.isArray(source)) { const result" & anyType & " = []; for (const item of source) { const mapped = mapValue(item); if (mapped !== undefined && !(dropNil && mapped === null)) result.push(mapped); } return Object.isFrozen(source) ? Object.freeze(result) : result; }")
      if moduleUsesTypeKind(module, wtkMap) or moduleExprUsesTypeKind(module, wtkMap):
        emitter.line("if (source?.$gene_map === true) { const entries" &
          (if typescript: ": Array<[any, any]>" else: "") &
          " = []; for (const [key, item] of source) { const mapped = mapValue(item); if (mapped !== undefined && !(dropNil && mapped === null)) entries.push([key, mapped]); } return new GeneMap(entries); }")
      if moduleUsesTypeKind(module, wtkPropMap) or moduleExprUsesTypeKind(module, wtkPropMap):
        emitter.line("if (!source?.has_next) { const entries" & anyType & " = []; for (const [key, item] of $gene_prop_pairs(source)) { const mapped = mapValue(item); if (mapped !== undefined && !(dropNil && mapped === null)) entries.push([key, mapped]); } const result = $gene_prop_map(entries); return Object.isFrozen(source) ? Object.freeze(result) : result; }")
      emitter.line("function* mapped() { while (source.has_next()) { const mapped = mapValue(source.next()); if (mapped === undefined || (dropNil && mapped === null)) continue; yield mapped; } } return new GeneStream(mapped(), source);")
      dec emitter.indent
      emitter.line("}")
      emitter.line("function $gene_stream_filter(source" & anyType &
        ", predicate" & anyType & ")" & anyType & " {")
      inc emitter.indent
      emitter.line("return $gene_stream_map(source, (item" & anyType & ") => { const keep = $gene_invoke_callable(predicate, [item]); return keep !== false && keep != null ? item : undefined; }, false, true);")
      dec emitter.indent
      emitter.line("}")
      emitter.line("function $gene_stream_take(source" & anyType & ", count" &
        anyType & ")" & anyType & " {")
      inc emitter.indent
      emitter.line("if (typeof count !== \"bigint\" || count < 0n) throw new $gene_runtime_range_error(\"take count must be a non-negative Int\");")
      emitter.line("if (Array.isArray(source)) return source.slice(0, Number(count));")
      emitter.line("let remaining = count, bounded" & anyType & ";")
      emitter.line("function* taken() { while (remaining > 0n && source.has_next()) { const item = source.next(); remaining -= 1n; if (remaining === 0n) bounded.detach(); yield item; } }")
      emitter.line("bounded = new GeneStream(taken(), count === 0n ? undefined : source); return bounded;")
      dec emitter.indent
      emitter.line("}")
      emitter.line("function $gene_stream_into(source" & anyType &
        ", destination" & anyType & ")" & anyType & " {")
      inc emitter.indent
      emitter.line("try { while (source.has_next()) { const item = source.next(); if (Array.isArray(destination)) destination.push(item); else destination[item[0]] = item[1]; } } catch (primary) { try { source.close(); } catch (_) {} throw primary; } source.close(); return destination;")
      dec emitter.indent
      emitter.line("}")
      # Explicit `each` over a List does not enter the stream tier.
      emitter.line("function $gene_stream_each(source" & anyType &
        ", visit" & anyType & ")" & anyType & " {")
      inc emitter.indent
      emitter.line("if (Array.isArray(source)) { for (const item of source) $gene_invoke_callable(visit, [item]); return null; }")
      emitter.line("try { while (source.has_next()) $gene_invoke_callable(visit, [source.next()]); } catch (primary) { try { source.close(); } catch (_) {} throw primary; } source.close(); return null;")
      dec emitter.indent
      emitter.line("}")
      emitter.line()
  if needsAsync:
    emitter.line("export class GeneCancellation {")
    inc emitter.indent
    if typescript: emitter.line("readonly kind: \"gene_cancellation\";")
    emitter.line((if typescript: "readonly " else: "") &
      "[$gene_cancellation] = true;")
    emitter.line("constructor() { this.kind = \"gene_cancellation\"; }")
    dec emitter.indent
    emitter.line("}")
    emitter.line("export class GeneTask" &
      (if typescript: "<T>" else: "") & " {")
    inc emitter.indent
    if typescript:
      emitter.line("promise: Promise<T>;")
      emitter.line("cancelled = false;")
    emitter.line("constructor(promise" &
      (if typescript: ": Promise<T>" else: "") &
      ") { this.promise = promise; this.cancelled = false; }")
    emitter.line("cancel()" & (if typescript: ": undefined" else: "") &
      " { this.cancelled = true; return undefined; }")
    if typescript:
      emitter.line("then<TResult1 = T, TResult2 = never>(onfulfilled?: ((value: T) => TResult1 | PromiseLike<TResult1>) | null, onrejected?: ((reason: unknown) => TResult2 | PromiseLike<TResult2>) | null): Promise<TResult1 | TResult2> { return this.promise.then(onfulfilled, onrejected); }")
    else:
      emitter.line("then(onfulfilled, onrejected) { return this.promise.then(onfulfilled, onrejected); }")
    dec emitter.indent
    emitter.line("}")
    let anyType = if typescript: ": any" else: ""
    emitter.line("function $gene_spawn(scope" & anyType & ", thunk" & anyType &
      ")" & anyType & " {")
    inc emitter.indent
    emitter.line("let task" & (if typescript: ": GeneTask<any>" else: "") & ";")
    emitter.line("const promise = Promise.resolve().then(async () => { if (task.cancelled) throw new GeneCancellation(); const value = await thunk(); if (task.cancelled) throw new GeneCancellation(); return value; });")
    emitter.line("task = new GeneTask(promise); scope.tasks.add(task); return task;")
    dec emitter.indent
    emitter.line("}")
    let asyncReturn = if typescript: ": Promise<any>" else: ""
    emitter.line("async function $gene_await(task" & anyType & ")" & asyncReturn &
      " { if (task.cancelled) throw new GeneCancellation(); const value = await task; if (task.cancelled) throw new GeneCancellation(); return value; }")
    emitter.line("async function $gene_scope(body" & anyType & ")" & asyncReturn & " {")
    inc emitter.indent
    emitter.line("const scope = { tasks: new Set" &
      (if typescript: "<GeneTask<any>>" else: "") & "() };")
    emitter.line("try { const value = await body(scope); await Promise.allSettled([...scope.tasks].map(task => task.promise)); return value; }")
    emitter.line("catch (error) { for (const task of scope.tasks) task.cancel(); await Promise.allSettled([...scope.tasks].map(task => task.promise)); throw error; }")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if needsGeneCatch:
    # Emitted for every module with a Gene catch, whether or not that module
    # uses async: cancellation can arrive from an imported async function, and
    # it must never be offered to a Gene catch type.
    emitter.line("function $gene_cancelled(error" &
      (if typescript: ": unknown" else: "") & ")" &
      (if typescript: ": boolean" else: "") &
      " { return typeof error === \"object\" && error !== null && " &
      "$gene_cancellation in error; }")
    emitter.line()
  if needsDom:
    let anyType = if typescript: ": any" else: ""
    emitter.line("function $gene_dom_render(value" & anyType & ", doc" & anyType &
      " = globalThis.document)" & anyType & " {")
    inc emitter.indent
    emitter.line("if (value == null || value === false) return doc.createTextNode(\"\");")
    emitter.line("if (Array.isArray(value)) { const fragment = doc.createDocumentFragment(); for (const child of value) fragment.append($gene_dom_render(child, doc)); return fragment; }")
    emitter.line("if (!$gene_is_node(value)) return doc.createTextNode(String(typeof value === \"symbol\" ? (Symbol.keyFor(value) ?? value.description) : value));")
    emitter.line("const tag = Symbol.keyFor(value.head) ?? value.head.description;")
    emitter.line("const element = doc.createElement(tag);")
    emitter.line("for (const [rawName, prop] of Object.entries(value.props)) {")
    inc emitter.indent
    emitter.line("if (rawName.startsWith(\"on_\") && typeof prop === \"function\") { element.addEventListener(rawName.slice(3).replaceAll(\"_\", \"\"), prop); continue; }")
    emitter.line("const name = rawName === \"class_name\" ? \"class\" : rawName.replaceAll(\"_\", \"-\");")
    emitter.line("if (prop === false || prop == null) continue;")
    emitter.line("if (prop === true) element.setAttribute(name, \"\"); else element.setAttribute(name, String(prop));")
    dec emitter.indent
    emitter.line("}")
    emitter.line("for (const child of value.body) element.append($gene_dom_render(child, doc));")
    emitter.line("return element;")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if moduleUsesBuiltin(module, ["dom/insert_at"]):
    emitter.line("function $gene_dom_insert_at(parent" & (if typescript: ": EventTarget" else: "") &
      ", child" & (if typescript: ": EventTarget" else: "") & ", index" & (if typescript: ": bigint" else: "") &
      ")" & (if typescript: ": void" else: "") & " {")
    inc emitter.indent
    emitter.line("const p = " & (if typescript: "parent as Node" else: "parent") & ", c = " &
      (if typescript: "child as Node" else: "child") & ";")
    emitter.line("if (index < 0n || index > BigInt(p.childNodes.length)) throw new $gene_runtime_range_error('dom/insert_at index out of range');")
    emitter.line("const before = p.childNodes[Number(index)] ?? null; if (before === c) return;")
    emitter.line("const active = p.ownerDocument?.activeElement" & (if typescript: " as HTMLInputElement | null" else: "") & ";")
    emitter.line("const retained = active != null && c.contains(active), start = retained ? active.selectionStart : null, end = retained ? active.selectionEnd : null;")
    emitter.line("p.insertBefore(c, before);")
    emitter.line("if (retained && p.ownerDocument?.activeElement !== active) { active.focus({ preventScroll: true }); if (start != null && end != null) active.setSelectionRange(start, end); }")
    dec emitter.indent
    emitter.line("}")
  if needsDomEvents:
    # The listener is passed through unwrapped so `remove_event_listener` can
    # find it again by identity. There is nothing to adapt: the analyzer has
    # already required a `Callback [Any] Nil`, and the emitted Gene function
    # validates its own parameter, so the checking the ABI promises happens at
    # the registration site and inside the handler rather than in a wrapper the
    # remover could not reproduce.
    let targetParam = if typescript: "target: EventTarget" else: "target"
    let typeParam = if typescript: "type: string" else: "type"
    let handlerParam =
      if typescript: "handler: (event: unknown) => void" else: "handler"
    let captureParam = if typescript: "capture: boolean" else: "capture"
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_dom_add_event_listener(" & targetParam &
      ", " & typeParam & ", " & handlerParam & ", " & captureParam & ")" & voidReturn &
      " { target.addEventListener(type, handler" &
      (if typescript: " as EventListener" else: "") & ", capture); }")
    emitter.line("function $gene_dom_remove_event_listener(" & targetParam &
      ", " & typeParam & ", " & handlerParam & ", " & captureParam & ")" & voidReturn &
      " { target.removeEventListener(type, handler" &
      (if typescript: " as EventListener" else: "") & ", capture); }")
    emitter.line()
  if moduleUsesBuiltin(module, ["to_str"]):
    # Gene display, not JS `String()`: `null` is "nil", `undefined` is "void",
    # and a symbol is its name. Interpolation is the one place the two
    # backends have to agree character-for-character, since the result is
    # usually what the user sees.
    emitter.line("function $gene_to_str(...values" &
      (if typescript: ": unknown[]" else: "") & ")" &
      (if typescript: ": string" else: "") & " {")
    inc emitter.indent
    emitter.line("return values.map(value => {")
    inc emitter.indent
    emitter.line("if (typeof value === \"string\") return value;")
    emitter.line("if (value === null) return \"nil\";")
    emitter.line("if (value === undefined) return \"nil\";")
    emitter.line("if (typeof value === \"symbol\") return Symbol.keyFor(value) ?? value.description ?? \"\";")
    emitter.line("return String(value);")
    dec emitter.indent
    emitter.line("}).join(\"\");")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  # The VM raises on a domain violation rather than returning NaN, so the web
  # backend has to as well — otherwise `(sqrt -1)` is an error on the server and
  # a silent NaN in the browser, and the whole point of one language on both
  # sides is that it does not do that.
  if moduleUsesBuiltin(module, ["math/round"]):
    let numParam = if typescript: "x: number" else: "x"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_math_round(" & numParam & ")" & numReturn &
      " { return x < 0 ? -Math.round(-x) : Math.round(x); }")
  if moduleUsesBuiltin(module, ["math/sqrt"]):
    let numParam = if typescript: "x: number" else: "x"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_math_sqrt(" & numParam & ")" & numReturn &
      " { if (x < 0) throw new $gene_runtime_range_error(" &
      "\"math/sqrt expects a non-negative number\"); return Math.sqrt(x); }")
  # A `$math` function raises where it would invent an infinity or a NaN, as
  # `finiteMathResult` does in the VM: a NaN from arguments that were not NaN,
  # or an infinity from finite arguments. Infinite arguments pass through.
  if moduleUsesBuiltin(module, ["math/exp", "math/sin", "math/cos", "math/tan",
                                "math/pow", "math/hypot"]):
    let numReturn = if typescript: ": number" else: ""
    let totalParams = if typescript: "r: number, where: string, x: number, y: number"
                      else: "r, where, x, y"
    emitter.line("function $gene_math_total(" & totalParams & ")" & numReturn &
      " { if (r !== r) { if (x === x && y === y) throw new $gene_runtime_range_error(" &
      "where + \" has no numeric result\"); } " &
      "else if (r === Infinity || r === -Infinity) { " &
      "if (Number.isFinite(x) && Number.isFinite(y)) throw new $gene_runtime_range_error(" &
      "where + \" result is out of range\"); } return r; }")
  if moduleUsesBuiltin(module, ["math/exp", "math/sin", "math/cos", "math/tan"]):
    let unaryParams = if typescript: "x: number, where: string, op: (n: number) => number"
                      else: "x, where, op"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_math_unary(" & unaryParams & ")" & numReturn &
      " { return $gene_math_total(op(x), where, x, x); }")
  if moduleUsesBuiltin(module, ["math/hypot"]):
    let binaryParams = if typescript:
      "x: number, y: number, where: string, op: (a: number, b: number) => number"
      else: "x, y, where, op"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_math_binary(" & binaryParams & ")" & numReturn &
      " { return $gene_math_total(op(x, y), where, x, y); }")
  if moduleUsesBuiltin(module, ["math/pow"]):
    # Zero to a negative power is `1 / 0`: the VM raises the division error
    # (`biMathPow`) where `Math.pow` would return Infinity.
    let powParams = if typescript: "x: number, y: number" else: "x, y"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_math_pow(" & powParams & ")" & numReturn &
      " { if (x === 0 && y < 0) throw new $gene_runtime_fault(" &
      "{ _msg: \"division by zero\" }, [], true); " &
      "return $gene_math_total(Math.pow(x, y), \"math/pow\", x, y); }")
  if moduleUsesBuiltin(module, ["math/log", "math/log2", "math/log10"]):
    let logParams = if typescript: "x: number, where: string, op: (n: number) => number"
                    else: "x, where, op"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_math_log(" & logParams & ")" & numReturn &
      " { if (x <= 0) throw new $gene_runtime_range_error(where + " &
      "\" expects a positive number\"); return op(x); }")
  if moduleUsesBuiltin(module, ["math/asin", "math/acos"]):
    let arcParams = if typescript: "x: number, where: string, op: (n: number) => number"
                    else: "x, where, op"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_math_arc(" & arcParams & ")" & numReturn &
      " { if (x < -1 || x > 1) throw new $gene_runtime_range_error(where + " &
      "\" expects a number in -1..1\"); return op(x); }")
  # `to_int` truncates toward zero and refuses NaN and anything outside the
  # Int64 range, exactly as `biToInt` does. The range check is worth a note: the
  # profile's `Int` is `bigint` and could represent 2^63 perfectly well, so this
  # limit is not one JavaScript imposes — it is the VM's, mirrored on purpose.
  # A portable builtin that accepted here what raises there would be a
  # divergence the shared fixtures exist to prevent.
  if moduleUsesBuiltin(module, ["to_int"]):
    let numParam = if typescript: "x: number | bigint" else: "x"
    let bigReturn = if typescript: ": bigint" else: ""
    emitter.line("function $gene_to_int(" & numParam & ")" & bigReturn &
      " { if (typeof x === \"bigint\") return x; if (Number.isNaN(x)) throw new $gene_runtime_range_error(\"to_int got NaN\"); " &
      "const t = Math.trunc(x); " &
      "if (t >= 9223372036854775808 || t < -9223372036854775808) " &
      "throw new $gene_runtime_range_error(\"to_int is out of Int range: \" + x); " &
      "return BigInt(t); }")
  if moduleUsesBuiltin(module, webBitBuiltins):
    include web_bit_emit
  if moduleUsesBuiltin(module, ["math/clamp"]):
    let clampParams = if typescript: "x: number, lo: number, hi: number"
                      else: "x, lo, hi"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_math_clamp(" & clampParams & ")" & numReturn &
      " { if (lo > hi) throw new $gene_runtime_range_error(" &
      "\"math/clamp lower bound exceeds upper bound\"); " &
      "return x < lo ? lo : x > hi ? hi : x; }")
  if moduleUsesBuiltin(module, ["dom/element"]):
    let idParam = if typescript: "id: string" else: "id"
    let ret = if typescript: ": EventTarget" else: ""
    emitter.line("function $gene_dom_element(" & idParam & ")" & ret &
      " { const el = document.getElementById(id); if (!el) " &
      "throw new $gene_runtime_type_error(`dom/element: no element with id ${id}`); " &
      "return el; }")
  if moduleUsesBuiltin(module, ["dom/rect_left", "dom/rect_top",
                                "dom/rect_width", "dom/rect_height"]):
    let rectParams = if typescript:
                       "el: EventTarget, which: \"left\" | \"top\" | \"width\" | \"height\""
                     else: "el, which"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_dom_rect(" & rectParams & ")" & numReturn &
      " { return (el" & (if typescript: " as Element" else: "") &
      ").getBoundingClientRect()[which]; }")
  if moduleUsesBuiltin(module, ["event/code", "event/key"]):
    let evParams = if typescript: "event: any, field: string" else: "event, field"
    let strReturn = if typescript: ": string" else: ""
    emitter.line("function $gene_event_str(" & evParams & ")" & strReturn &
      " { const v = event?.[field]; if (typeof v !== \"string\") " &
      "throw new $gene_runtime_type_error(`event has no string ${field}`); return v; }")
  if moduleUsesBuiltin(module, ["event/button", "event/client_x",
                                "event/client_y", "event/delta_y",
                                "event/movement_x", "event/movement_y"]):
    let evParams = if typescript: "event: any, field: string" else: "event, field"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_event_num(" & evParams & ")" & numReturn &
      " { const v = event?.[field]; if (typeof v !== \"number\") " &
      "throw new $gene_runtime_type_error(`event has no numeric ${field}`); return v; }")
  if moduleUsesBuiltin(module, ["image/load"]):
    let imgParams = if typescript: "src: string, onLoad: (image: EventTarget) => void"
                    else: "src, onLoad"
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_image_load(" & imgParams & ")" & voidReturn &
      " { const image = new Image(); image.onload = () => onLoad(image); " &
      "image.onerror = () => { throw new Error(`image/load failed: ${src}`); }; " &
      "image.src = src; }")
  if moduleUsesBuiltin(module, ["files/from_input", "files/from_event",
      "files/name", "files/mime", "files/size", "files/read_base64", "files/cancel"]):
    let anyParam = if typescript: ": any" else: ""
    let targetParam = if typescript: ": EventTarget" else: ""
    let fileReturn = if typescript: ": File" else: ""
    let filesReturn = if typescript: ": File[]" else: ""
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_file(value" & anyParam & ")" & fileReturn &
      " { if (!(value instanceof File)) throw new $gene_runtime_type_error('files operation expects a File'); return value; }")
    emitter.line("function $gene_files_input(input" & targetParam & ")" & filesReturn &
      " { if (!(input instanceof HTMLInputElement) || input.type !== 'file') " &
      "throw new $gene_runtime_type_error('files/from_input expects a file input'); return Array.from(input.files || []); }")
    emitter.line("function $gene_files_event(event" & anyParam & ")" & filesReturn &
      " { return Array.from(event?.dataTransfer?.files || event?.clipboardData?.files || []).map($gene_file); }")
    let readParams = if typescript:
        "value: any, maxBytes: bigint, onRead: (data: string) => void, onError: (message: string) => void"
      else: "value, maxBytes, onRead, onError"
    emitter.line("function $gene_file_read(" & readParams & ")" &
      (if typescript: ": EventTarget" else: "") & " {")
    inc emitter.indent
    emitter.line("const file = $gene_file(value); const reader = new FileReader();")
    emitter.line("if (maxBytes < 0n || maxBytes > 67108864n) throw new $gene_runtime_range_error('files/read_base64 limit must be 0..64 MiB');")
    emitter.line("if (BigInt(file.size) > maxBytes) { queueMicrotask(() => onError('File exceeds the configured size limit.')); return reader; }")
    emitter.line("reader.onload = () => { const data = reader.result; if (typeof data !== 'string' || !data.includes(';base64,')) { onError('File did not produce base64 data.'); return; } onRead(data.slice(data.indexOf(',') + 1)); };")
    emitter.line("reader.onerror = () => onError('The selected file could not be read.');")
    emitter.line("reader.onabort = () => onError('File reading was cancelled.');")
    emitter.line("reader.readAsDataURL(file); return reader;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_file_cancel(reader" & targetParam & ")" & voidReturn &
      " { if (!(reader instanceof FileReader)) throw new $gene_runtime_type_error('files/cancel expects a FileReader'); reader.abort(); }")
  for op in ["lower", "upper"]:
    if moduleUsesBuiltin(module, ["str/" & op]):
      let params = if typescript: "s: string" else: "s"
      let returns = if typescript: ": string" else: ""
      let range = if op == "lower": "[A-Z]" else: "[a-z]"
      let offset = if op == "lower": "+ 32" else: "- 32"
      emitter.line("function $gene_ascii_" & op & "(" & params & ")" &
        returns & " { return s.replace(/" & range &
        "/g, c => String.fromCharCode(c.charCodeAt(0) " & offset & ")); }")
  # --- portable UTF-8 ---
  #
  # One encoder and one decoder, constructed once at module scope rather than
  # per call: both are stateless for these uses and constructing a TextDecoder
  # per message showed up as the second-largest allocation in a protocol that
  # decodes a name per registry entry.
  if moduleUsesBuiltin(module, ["str/to_utf8", "str/byte_size", "str/slice_bytes"]):
    let toParams = if typescript: "s: string" else: "s"
    let bufReturn = if typescript: ": Uint8Array" else: ""
    emitter.line("const $gene_utf8_encoder = new TextEncoder();")
    emitter.line("function $gene_str_to_utf8(" & toParams & ")" & bufReturn &
      " { return $gene_utf8_encoder.encode(s); }")
  if moduleUsesBuiltin(module, ["str/from_utf8", "str/slice_bytes"]):
    let fromParams = if typescript: "bytes: Uint8Array" else: "bytes"
    let strReturn = if typescript: ": string" else: ""
    emitter.line("const $gene_utf8_decoder = new TextDecoder();")
    emitter.line("function $gene_str_from_utf8(" & fromParams & ")" &
      strReturn & " { return $gene_utf8_decoder.decode(bytes); }")
  if moduleUsesBuiltin(module, ["str/slice_bytes"]):
    let params = if typescript: "s: string, start: bigint, maxBytes: bigint" else: "s, start, maxBytes"
    emitter.line("function $gene_str_slice_bytes(" & params & ")" & (if typescript: ": string" else: "") & " {")
    emitter.line("  if (start < -9223372036854775808n || start > 9223372036854775807n) throw new $gene_runtime_fault({ _msg: \"str/slice_bytes start expects an Int in int64 range\" }, [], true);")
    emitter.line("  if (maxBytes < -9223372036854775808n || maxBytes > 9223372036854775807n) throw new $gene_runtime_fault({ _msg: \"str/slice_bytes max_bytes expects an Int in int64 range\" }, [], true);")
    emitter.line("  if (start < 0n || maxBytes < 0n) throw new $gene_runtime_fault({ _msg: \"str/slice_bytes start and max_bytes must be non-negative\" }, [], true);")
    emitter.line("  const bytes = $gene_str_to_utf8(s);")
    emitter.line("  if (start > BigInt(bytes.length)) throw new $gene_runtime_fault({ _msg: \"str/slice_bytes start exceeds string byte size\" }, [], true);")
    emitter.line("  const first = Number(start);")
    emitter.line("  if (first < bytes.length && (bytes[first] & 0xc0) === 0x80) throw new $gene_runtime_fault({ _msg: \"str/slice_bytes start must be a UTF-8 boundary\" }, [], true);")
    emitter.line("  let last = first + Number(maxBytes > BigInt(bytes.length - first) ? BigInt(bytes.length - first) : maxBytes);")
    emitter.line("  while (last > first && last < bytes.length && (bytes[last] & 0xc0) === 0x80) last--;")
    emitter.line("  return $gene_str_from_utf8(bytes.subarray(first, last));")
    emitter.line("}")
  # --- WebSocket ---
  #
  # A socket travels as an `EventTarget`, so each helper casts. The cast is the
  # same one `$gene_dom_rect` makes and is sound for the same reason: the value
  # came from `ws/connect`, which is the only thing in the profile that produces
  # one.
  let wsCast = if typescript: " as WebSocket" else: ""
  if moduleUsesBuiltin(module, ["ws/connect"]):
    let connParams = if typescript: "url: string" else: "url"
    let targetReturn = if typescript: ": EventTarget" else: ""
    # `binaryType` before anything else: the default is `Blob`, whose bytes are
    # only reachable through a promise, so a handler that reads a message
    # synchronously would find `event.data` is not a buffer — and would find it
    # at runtime, with no error, on the first binary frame.
    emitter.line("function $gene_ws_connect(" & connParams & ")" &
      targetReturn & " { const socket = new WebSocket(url); " &
      "socket.binaryType = \"arraybuffer\"; return socket; }")
  if moduleUsesBuiltin(module, ["ws/connect_protocol"]):
    let connParams = if typescript: "url: string, protocol: string"
                     else: "url, protocol"
    let targetReturn = if typescript: ": EventTarget" else: ""
    emitter.line("function $gene_ws_connect_protocol(" & connParams & ")" &
      targetReturn & " { const socket = new WebSocket(url, protocol); " &
      "socket.binaryType = \"arraybuffer\"; return socket; }")
  if moduleUsesBuiltin(module, ["ws/on_open", "ws/on_close"]):
    let onParams = if typescript: "socket: EventTarget, kind: string, handler: () => void"
                   else: "socket, kind, handler"
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_ws_on(" & onParams & ")" & voidReturn &
      " { socket.addEventListener(kind, () => handler()); }")
  if moduleUsesBuiltin(module, ["ws/on_text"]):
    let onParams = if typescript: "socket: EventTarget, handler: (text: string) => void"
                   else: "socket, handler"
    let voidReturn = if typescript: ": void" else: ""
    # A socket carries both kinds on one `message` event, so each callback
    # filters for its own and ignores the other. Two listeners on one event is
    # what lets the Gene side have two separately-typed handlers.
    emitter.line("function $gene_ws_on_text(" & onParams & ")" & voidReturn &
      " { socket.addEventListener(\"message\", (event) => { " &
      "const data = (event" & (if typescript: " as MessageEvent" else: "") &
      ").data; if (typeof data === \"string\") handler(data); }); }")
  if moduleUsesBuiltin(module, ["ws/on_bytes"]):
    let onParams = if typescript: "socket: EventTarget, handler: (bytes: Uint8Array) => void"
                   else: "socket, handler"
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_ws_on_bytes(" & onParams & ")" & voidReturn &
      " { socket.addEventListener(\"message\", (event) => { " &
      "const data = (event" & (if typescript: " as MessageEvent" else: "") &
      ").data; if (data instanceof ArrayBuffer) handler(new Uint8Array(data)); }); }")
  if moduleUsesBuiltin(module, ["ws/send", "ws/send_bytes"]):
    let sendParams = if typescript: "socket: EventTarget, payload: string | Uint8Array"
                     else: "socket, payload"
    let voidReturn = if typescript: ": void" else: ""
    # Sending on a socket that is not open throws `InvalidStateError`, and a
    # connection that closed under a running game is ordinary rather than
    # exceptional — so this drops instead. §10 makes every position message a
    # full state precisely so a dropped one is merely stale.
    emitter.line("function $gene_ws_send(" & sendParams & ")" & voidReturn &
      " { const s = socket" & wsCast & "; " &
      "if (s.readyState === 1) s.send(payload); }")
  if moduleUsesBuiltin(module, ["ws/close"]):
    let closeParams = if typescript: "socket: EventTarget" else: "socket"
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_ws_close(" & closeParams & ")" & voidReturn &
      " { (socket" & wsCast & ").close(); }")
  if moduleUsesBuiltin(module, ["ws/open?"]):
    let openParams = if typescript: "socket: EventTarget" else: "socket"
    let boolReturn = if typescript: ": boolean" else: ""
    emitter.line("function $gene_ws_open(" & openParams & ")" & boolReturn &
      " { return (socket" & wsCast & ").readyState === 1; }")
  if moduleUsesBuiltin(module, ["ws/buffered"]):
    let bufParams = if typescript: "socket: EventTarget" else: "socket"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_ws_buffered(" & bufParams & ")" & numReturn &
      " { return (socket" & wsCast & ").bufferedAmount; }")
  # --- audio ---
  #
  # Two primitives rather than a node graph. §D7.9 puts a full `AudioContext`
  # binding set "at the same tier as WebGL2", which is dozens of entries; a game
  # that needs a thud when you dig and a click when you place needs a tone and a
  # noise burst, and both are three nodes built and torn down per sound. The
  # graph API is what a mod authoring music will want, and it can be added
  # without changing these.
  if moduleUsesBuiltin(module, ["audio/context"]):
    let ctxReturn = if typescript: ": EventTarget" else: ""
    emitter.line("function $gene_audio_context()" & ctxReturn &
      " { return new AudioContext(); }")
  if moduleUsesBuiltin(module, ["audio/resume"]):
    let param = if typescript: "target: EventTarget" else: "target"
    let audioCast = if typescript: " as AudioContext" else: ""
    emitter.line("function $gene_audio_resume(" & param & ")" &
      (if typescript: ": void" else: "") &
      " { void (target" & audioCast & ").resume().catch(() => {}); }")
  if moduleUsesBuiltin(module, ["audio/close"]):
    let param = if typescript: "target: EventTarget" else: "target"
    let audioCast = if typescript: " as AudioContext" else: ""
    emitter.line("function $gene_audio_close(" & param & ")" &
      (if typescript: ": void" else: "") &
      " { void (target" & audioCast & ").close().catch(() => {}); }")
  if moduleUsesBuiltin(module, ["audio/capture_open", "audio/capture_open_raw", "audio/capture_finish", "audio/capture_close",
      "audio/player_open", "audio/player_push", "audio/player_fade_stop",
      "audio/player_on_start", "audio/player_on_drain", "audio/player_queued_ms", "audio/player_played_bytes"]):
    include web_audio_emit
  if moduleUsesBuiltin(module, ["speech/recognizer_available?", "speech/recognize_start",
      "speech/recognize_stop", "speech/recognize_abort"]):
    # SpeechRecognition is not in the pinned lib.dom.d.ts. Its experimental
    # standard/vendor constructors share this small boundary, tested with a
    # deterministic recognizer fixture; speech synthesis uses DOM types below.
    if typescript:
      emitter.line("type $GeneRecognitionResult = ArrayLike<{transcript: string}> & {isFinal: boolean};")
      emitter.line("type $GeneRecognizer = {lang: string; continuous: boolean; interimResults: boolean; onresult: null | ((event: {resultIndex: number; results: ArrayLike<$GeneRecognitionResult>}) => void); onerror: null | ((event: {error: string}) => void); onend: null | (() => void); start(): void; stop(): void; abort(): void};")
      emitter.line("type $GeneSpeechCapture = EventTarget & {stopCapture(): void; abortCapture(): void};")
    let ctorReturn = if typescript: ": (new () => $GeneRecognizer) | undefined" else: ""
    let globalCast = if typescript:
        " as unknown as {SpeechRecognition?: new () => $GeneRecognizer; webkitSpeechRecognition?: new () => $GeneRecognizer}"
      else: ""
    emitter.line("function $gene_speech_constructor()" & ctorReturn &
      " { const root = globalThis" & globalCast &
      "; return root.SpeechRecognition || root.webkitSpeechRecognition; }")
    emitter.line("function $gene_speech_recognizer_available()" &
      (if typescript: ": boolean" else: "") &
      " { return typeof $gene_speech_constructor() === 'function'; }")
    let startParams = if typescript:
        "language: string, partial: (text: string) => void, final: (text: string) => void, ended: (error: string) => void"
      else: "language, partial, final, ended"
    emitter.line("function $gene_speech_recognize_start(" & startParams & ")" &
      (if typescript: ": EventTarget" else: "") & " {")
    emitter.line("  const Constructor = $gene_speech_constructor(); if (!Constructor) throw new $gene_runtime_type_error('Speech recognition is unavailable in this browser.');")
    emitter.line("  const recognizer = new Constructor(); recognizer.lang = language; recognizer.continuous = true; recognizer.interimResults = true;")
    emitter.line("  const handle = new EventTarget()" & (if typescript: " as $GeneSpeechCapture" else: "") & ";")
    emitter.line("  let finished = false; let failure = ''; const finals" &
      (if typescript: ": string[]" else: "") & " = [];")
    emitter.line("  recognizer.onresult = event => { if (finished) return; const display" &
      (if typescript: ": string[]" else: "") & " = []; for (let i = 0; i < event.results.length; i++) { const result = event.results[i]; const text = result[0]?.transcript || ''; display.push(text); if (result.isFinal) finals[i] = text; } partial(display.join(' ').trim()); };")
    emitter.line("  recognizer.onerror = event => { if (!finished) failure = event.error || 'recognition-failed'; };")
    emitter.line("  recognizer.onend = () => { if (finished) return; finished = true; try { if (!failure) final(finals.filter(Boolean).join(' ').trim()); } finally { ended(failure); } };")
    emitter.line("  handle.stopCapture = () => { if (!finished) recognizer.stop(); };")
    emitter.line("  handle.abortCapture = () => { if (finished) return; finished = true; recognizer.onresult = null; recognizer.onerror = null; recognizer.onend = null; recognizer.abort(); };")
    emitter.line("  recognizer.start(); return handle;")
    emitter.line("}")
    let handleParam = if typescript: "handle: EventTarget" else: "handle"
    let handleCast = if typescript: " as $GeneSpeechCapture" else: ""
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_speech_recognize_stop(" & handleParam & ")" & voidReturn &
      " { (handle" & handleCast & ").stopCapture(); }")
    emitter.line("function $gene_speech_recognize_abort(" & handleParam & ")" & voidReturn &
      " { (handle" & handleCast & ").abortCapture(); }")
  if moduleUsesBuiltin(module, ["speech/synth_available?", "speech/voices",
      "speech/speak", "speech/cancel"]):
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_speech_synth_available()" &
      (if typescript: ": boolean" else: "") &
      " { return typeof speechSynthesis !== 'undefined' && typeof SpeechSynthesisUtterance !== 'undefined'; }")
    emitter.line("function $gene_speech_voices()" &
      (if typescript: ": ReadonlyArray<{name: string; uri: string; language: string; local: boolean}>" else: "") &
      " { return $gene_speech_synth_available() ? speechSynthesis.getVoices().map(voice => ({name: voice.name, uri: voice.voiceURI, language: voice.lang, local: voice.localService})) : []; }")
    let speakParams = if typescript:
        "text: string, voice: string, rate: number, started: () => void, ended: (error: string) => void"
      else: "text, voice, rate, started, ended"
    emitter.line("function $gene_speech_speak(" & speakParams & ")" & voidReturn & " {")
    emitter.line("  if (!$gene_speech_synth_available()) { ended('speech-unavailable'); return; }")
    emitter.line("  const utterance = new SpeechSynthesisUtterance(text); const selected = speechSynthesis.getVoices().find(item => item.voiceURI === voice || item.name === voice); if (selected) utterance.voice = selected; utterance.rate = Math.max(0.5, Math.min(2, rate));")
    emitter.line("  let finished = false; const finish = " &
      (if typescript: "(error: string)" else: "error") &
      " => { if (!finished) { finished = true; ended(error); } };")
    emitter.line("  utterance.onstart = () => started(); utterance.onend = () => finish(''); utterance.onerror = event => finish(event.error || 'speech-failed'); speechSynthesis.speak(utterance);")
    emitter.line("}")
    emitter.line("function $gene_speech_cancel()" & voidReturn &
      " { if ($gene_speech_synth_available()) speechSynthesis.cancel(); }")
  if moduleUsesBuiltin(module, ["audio/tone"]):
    let toneParams = if typescript:
        "target: EventTarget, freq: number, duration: number, gain: number"
      else: "target, freq, duration, gain"
    let voidReturn = if typescript: ": void" else: ""
    # The gain ramps to silence rather than stopping abruptly: an oscillator cut
    # mid-cycle is a click, which is audible and sounds like a bug.
    emitter.line("function $gene_audio_tone(" & toneParams & ")" & voidReturn &
      " { const ctx = target" & (if typescript: " as AudioContext" else: "") &
      "; const t = ctx.currentTime; const osc = ctx.createOscillator(); " &
      "const g = ctx.createGain(); osc.frequency.value = freq; " &
      "g.gain.setValueAtTime(gain, t); " &
      "g.gain.exponentialRampToValueAtTime(0.0001, t + duration); " &
      "osc.connect(g); g.connect(ctx.destination); " &
      "osc.start(t); osc.stop(t + duration); }")
  if moduleUsesBuiltin(module, ["audio/noise"]):
    let noiseParams = if typescript:
        "target: EventTarget, duration: number, gain: number"
      else: "target, duration, gain"
    let voidReturn = if typescript: ": void" else: ""
    # White noise through a decaying gain, which is what a dig sounds like. The
    # buffer is built per call and is a few thousand samples; a cached one would
    # be a global whose lifetime crosses the context's.
    emitter.line("function $gene_audio_noise(" & noiseParams & ")" &
      voidReturn & " { const ctx = target" &
      (if typescript: " as AudioContext" else: "") &
      "; const t = ctx.currentTime; " &
      "const n = Math.max(1, Math.floor(ctx.sampleRate * duration)); " &
      "const buf = ctx.createBuffer(1, n, ctx.sampleRate); " &
      "const d = buf.getChannelData(0); " &
      "for (let i = 0; i < n; i++) d[i] = Math.random() * 2 - 1; " &
      "const src = ctx.createBufferSource(); src.buffer = buf; " &
      "const g = ctx.createGain(); g.gain.setValueAtTime(gain, t); " &
      "g.gain.exponentialRampToValueAtTime(0.0001, t + duration); " &
      "src.connect(g); g.connect(ctx.destination); src.start(t); }")
  if moduleUsesBuiltin(module, ["canvas/context"]):
    let elParam = if typescript: "element: EventTarget" else: "element"
    let ctxReturn = if typescript: ": CanvasRenderingContext2D" else: ""
    emitter.line("function $gene_canvas_context(" & elParam & ")" & ctxReturn &
      " { const ctx = (element" &
      (if typescript: " as HTMLCanvasElement" else: "") &
      ").getContext(\"2d\"); if (!ctx) throw new $gene_runtime_type_error(" &
      "\"canvas/context expects a canvas element\"); return ctx; }")
  if moduleUsesBuiltin(module, ["gl/context"]):
    let glParam = if typescript: "element: EventTarget" else: "element"
    let glReturn = if typescript: ": WebGL2RenderingContext" else: ""
    # Throws rather than returning null, matching `canvas/context`. A missing
    # WebGL2 context is an environment failure, not a value to branch on — and
    # the profile does not narrow a union on a truthiness test, so a nullable
    # return would be unusable anyway.
    emitter.line("function $gene_gl_context(" & glParam & ")" & glReturn &
      " { const gl = (element" &
      (if typescript: " as HTMLCanvasElement" else: "") &
      ").getContext(\"webgl2\"); if (!gl) throw new $gene_runtime_type_error(" &
      "\"gl/context requires a canvas with WebGL2 support\"); return gl; }")
  if moduleUsesBuiltin(module, ["gl/create_buffer", "gl/create_shader",
                                "gl/create_program", "gl/create_texture",
                                "gl/create_vertex_array",
                                "gl/uniform_location"]):
    let reqParams = if typescript: "value: unknown, what: string" else: "value, what"
    # WebGL's creators all return `X | null` — null on context loss, or on a
    # uniform name the linked program does not have. Gene's types say
    # non-null, and this is what makes that true: it throws where the failure
    # happens instead of handing back a null that fails at the draw call, which
    # is the same choice `canvas/context` makes. The profile cannot narrow a
    # union on a truthiness test, so a nullable handle would be unusable
    # anyway.
    emitter.line("function $gene_gl_require(" & reqParams & ")" &
      (if typescript: ": any" else: "") &
      " { if (value === null || value === undefined) throw new $gene_runtime_type_error(" &
      "what + \" returned no handle\"); return value; }")
  if moduleUsesBuiltin(module, ["canvas/set_size"]):
    let sizeParams = if typescript: "element: EventTarget, w: number, h: number"
                     else: "element, w, h"
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_canvas_set_size(" & sizeParams & ")" &
      voidReturn & " { const c = element" &
      (if typescript: " as HTMLCanvasElement" else: "") &
      "; c.width = w; c.height = h; }")
  if moduleUsesBuiltin(module, ["canvas/width", "canvas/height"]):
    let dimParams = if typescript: "element: EventTarget, which: \"width\" | \"height\""
                    else: "element, which"
    let numReturn = if typescript: ": number" else: ""
    emitter.line("function $gene_canvas_dim(" & dimParams & ")" & numReturn &
      " { return (element" &
      (if typescript: " as HTMLCanvasElement" else: "") & ")[which]; }")
  if moduleUsesBuiltin(module, ["dom/prevent_default", "dom/stop_propagation"]):
    # Typed as `Any` because an Event has no profile type; the guard is what
    # keeps a mistaken receiver from failing silently, which is the failure mode
    # that makes "is my handler even running?" hard to answer.
    let eventParam = if typescript: "event: any" else: "event"
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_dom_prevent_default(" & eventParam & ")" &
      voidReturn & " { if (typeof event?.preventDefault !== \"function\") " &
      "throw new $gene_runtime_type_error(\"dom/prevent_default expected an Event\"); " &
      "event.preventDefault(); }")
    emitter.line("function $gene_dom_stop_propagation(" & eventParam & ")" &
      voidReturn & " { if (typeof event?.stopPropagation !== \"function\") " &
      "throw new $gene_runtime_type_error(\"dom/stop_propagation expected an Event\"); " &
      "event.stopPropagation(); }")
    emitter.line()
  if moduleUsesBuiltin(module, ["session_storage/get", "session_storage/set", "session_storage/remove"]):
    let dynamic = if typescript: ": any" else: ""
    emitter.line("function $gene_session_storage_get(key" & dynamic & ") { try { return sessionStorage.getItem(key); } catch { return null; } }")
    emitter.line("function $gene_session_storage_set(key" & dynamic & ", value" & dynamic & ") { try { sessionStorage.setItem(key, value); return true; } catch { return false; } }")
    emitter.line("function $gene_session_storage_remove(key" & dynamic & ") { try { sessionStorage.removeItem(key); } catch {} }")
  if moduleUsesBuiltin(module, ["browser/copy"]):
    let dynamic = if typescript: ": any" else: ""
    emitter.line("function $gene_clipboard_copy(text" & dynamic & ", done" & dynamic & ") { if (!navigator.clipboard) { done(false); return; } navigator.clipboard.writeText(text).then(() => done(true), () => done(false)); }")
  if moduleUsesBuiltin(module, ["http/request"]):
    let dynamic = if typescript: ": any" else: ""
    emitter.line("function $gene_http_result(method" & dynamic & ", url" & dynamic & ", body" & dynamic & ", headers" & dynamic & ", done" & dynamic & ") {")
    inc emitter.indent
    emitter.line("const controller = new AbortController(); const timer = setTimeout(() => controller.abort(), 30000);")
    emitter.line("fetch(url, { method, credentials: \"same-origin\", headers, signal: controller.signal, body: method === \"GET\" || method === \"HEAD\" ? undefined : body })")
    emitter.line("  .then(response => response.text().then(text => ({ status: BigInt(response.status), text })))")
    emitter.line("  .then(result => { clearTimeout(timer); done(result.status, result.text); }, () => { clearTimeout(timer); done(0n, \"\"); });")
    dec emitter.indent
    emitter.line("}")
  if moduleUsesBuiltin(module, ["http/get", "http/post_form"]):
    let dynamic = if typescript: ": any" else: ""
    let voidReturn = if typescript: ": void" else: ""
    emitter.line("function $gene_http_request(method" & dynamic & ", url" &
      dynamic & ", body" & dynamic & ", on_ok" & dynamic & ")" & voidReturn &
      " {")
    inc emitter.indent
    emitter.line("const init = body === null ? { method } : { method, headers: { \"content-type\": \"application/x-www-form-urlencoded\" }, body };")
    emitter.line("fetch(url, init).then((response) => {")
    inc emitter.indent
    # A 4xx/5xx is a resolved promise in fetch, so it has to be turned into a
    # rejection explicitly or a failed write would run the success path.
    emitter.line("if (!response.ok) throw new Error(`${method} ${url} failed: ${response.status} ${response.statusText}`);")
    emitter.line("return response.text();")
    dec emitter.indent
    emitter.line("}).then(on_ok).catch((error) => { queueMicrotask(() => { throw error; }); });")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if moduleUsesBuiltin(module, ["html/escape", "html/attr_escape"]):
    emitter.line("function $gene_html_escape(value" &
      (if typescript: ": string" else: "") & ")" &
      (if typescript: ": string" else: "") &
      " { return value.replaceAll(\"&\", \"&amp;\").replaceAll(\"<\", \"&lt;\").replaceAll(\">\", \"&gt;\").replaceAll(\"\\\"\", \"&quot;\").replaceAll(\"'\", \"&#39;\"); }")
    emitter.line()
  if moduleUsesBuiltin(module, ["json/parse", "json/stringify"]):
    let dynamic = if typescript: ": any" else: ""
    emitter.line("function $gene_json_parse(text" &
      (if typescript: ": string" else: "") & ")" & dynamic & " {")
    inc emitter.indent
    emitter.line("let i = 0;")
    emitter.line("const ws = () => { while (/\\s/.test(text[i] ?? \"\")) i++; };")
    emitter.line("const value = ()" & dynamic & " => {")
    inc emitter.indent
    emitter.line("ws(); const start = i; const ch = text[i];")
    emitter.line("if (ch === \"\\\"\") { i++; let escaped = false; while (i < text.length) { const c = text[i++]; if (!escaped && c === \"\\\"\") break; if (!escaped && c === \"\\\\\") escaped = true; else escaped = false; } return JSON.parse(text.slice(start, i)); }")
    emitter.line("if (ch === \"[\") { i++; const out" &
      (if typescript: ": any[]" else: "") &
      " = []; ws(); if (text[i] === \"]\") { i++; return out; } while (true) { out.push(value()); ws(); if (text[i++] === \"]\") return out; } }")
    # JSON objects are Gene data, including nested and initially empty maps.
    # Retain the same property marker as a literal PropMap so dynamic writes
    # preserve exact keys instead of taking the host snake_case bridge. Define
    # own properties to preserve __proto__ as data; duplicate keys keep one slot.
    emitter.line("if (ch === \"{\") { i++; const out" & dynamic &
      " = $gene_prop_map([]); ws(); if (text[i] === \"}\") { i++; return out; } while (true) { ws(); const key = value(); ws(); if (text[i++] !== \":\") throw new SyntaxError(\"expected JSON colon\"); const item = value(); if (!Object.prototype.hasOwnProperty.call(out, key)) out[$gene_prop_order].push(key); Object.defineProperty(out, key, { value: item, enumerable: true, writable: true, configurable: true }); ws(); if (text[i++] === \"}\") return out; } }")
    emitter.line("if (text.startsWith(\"true\", i)) { i += 4; return true; } if (text.startsWith(\"false\", i)) { i += 5; return false; } if (text.startsWith(\"null\", i)) { i += 4; return null; }")
    emitter.line("const match = text.slice(i).match(/^-?(?:0|[1-9]\\d*)(?:\\.\\d+)?(?:[eE][+-]?\\d+)?/); if (!match) throw new SyntaxError(`invalid JSON at ${i}`); i += match[0].length; return /[.eE]/.test(match[0]) ? Number(match[0]) : BigInt(match[0]);")
    dec emitter.indent
    emitter.line("};")
    emitter.line("const result = value(); ws(); if (i !== text.length) throw new SyntaxError(`trailing JSON at ${i}`); return result;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_json_stringify(value" & dynamic & ", omitNil" &
      (if typescript: ": boolean = false" else: " = false") & ", indent" &
      (if typescript: ": number | bigint = 0n" else: " = 0n") & ")" &
      (if typescript: ": string" else: "") & " {")
    inc emitter.indent
    emitter.line("const step = Number(indent); if (!Number.isInteger(step) || step < 0 || step > 64) throw new $gene_runtime_type_error(\"json/stringify ^indent must be an Int between 0 and 64\");")
    emitter.line("const seen = new WeakSet();")
    emitter.line("const encode = (item" & dynamic & ", level" &
      (if typescript: ": number" else: "") & ")" &
      (if typescript: ": string" else: "") & " => {")
    inc emitter.indent
    emitter.line("if (item === null) return \"null\"; if (typeof item === \"bigint\") return item.toString(); if (typeof item === \"number\") { if (!Number.isFinite(item)) throw new $gene_runtime_type_error(\"JSON cannot encode non-finite F64\"); return String(item); } if (typeof item === \"string\" || typeof item === \"boolean\") return JSON.stringify(item);")
    emitter.line("if (typeof item !== \"object\") throw new $gene_runtime_type_error(`JSON cannot encode ${typeof item}`); if (seen.has(item)) throw new $gene_runtime_type_error(\"JSON cannot encode cycles\"); seen.add(item);")
    emitter.line("const pad = step > 0 ? \" \".repeat(step * (level + 1)) : \"\"; const close = step > 0 ? \" \".repeat(step * level) : \"\";")
    emitter.line("let result; if (Array.isArray(item)) { const encoded = item.map(entry => encode(entry, level + 1)); result = step > 0 && encoded.length > 0 ? `[\\n${encoded.map(text => pad + text).join(\",\\n\")}\\n${close}]` : `[${encoded.join(\",\")}]`; }")
    emitter.line("else { const entries = item?.$gene_map === true ? [...item] : Object.entries(item); const kept = entries.filter(([key, val]) => !(omitNil && val == null)); const render = ([key, val]) => { if (typeof key !== \"string\") throw new $gene_runtime_type_error(\"JSON Map keys must be Str\"); return step > 0 ? `${JSON.stringify(key)}: ${encode(val, level + 1)}` : `${JSON.stringify(key)}:${encode(val, level + 1)}`; }; result = step > 0 && kept.length > 0 ? `{\\n${kept.map(entry => pad + render(entry)).join(\",\\n\")}\\n${close}}` : `{${kept.map(render).join(\",\")}}`; }")
    emitter.line("seen.delete(item); return result;")
    dec emitter.indent
    emitter.line("}; return encode(value, 0);")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if needsPath:
    let dynamic = if typescript: ": any" else: ""
    emitter.line("function $gene_get(value" & dynamic & ", key" & dynamic & ")" &
      dynamic & " { const found = $gene_get_raw(value, key); return found === undefined ? null : found; }")
    emitter.line("function $gene_get_raw(value" & dynamic & ", key" & dynamic & ")" &
      dynamic & " {")
    inc emitter.indent
    # The VM's path-step table (archive/docs/spec/nil-void.md, Path reads): absences
    # read as undefined; a read that cannot be right raises. Host objects keep
    # JavaScript property semantics.
    emitter.line("if (value == null) return undefined;")
    emitter.line("if (typeof key === \"bigint\") key = Number(key);")
    emitter.line("if (value[$gene_prop_order]) { if (typeof key === \"number\") $gene_path_fault(value, key, true); if (typeof key !== \"string\") throw new $gene_runtime_type_error(\"Map/get expects a Str key\"); return Object.prototype.hasOwnProperty.call(value, key) ? value[key] : undefined; }")
    emitter.line("if (value?.$gene_map === true) { if (typeof key === \"number\") $gene_path_fault(value, key, true); return value.get(key); }")
    let streamTest = if needsStream: "value instanceof GeneStream || " else: ""
    emitter.line("if (" & streamTest & "typeof value === \"string\" || typeof value === \"number\" || typeof value === \"bigint\" || typeof value === \"boolean\" || typeof value === \"symbol\" || (Array.isArray(value) && typeof key !== \"number\" && !/^-?\\d+$/.test(String(key)))) $gene_path_fault(value, key, typeof key === \"number\");")
    emitter.line("if (typeof key === \"string\" && /^-?\\d+$/.test(key) && (Array.isArray(value?.$gene_body) || $gene_is_node(value))) key = Number(key);")
    emitter.line("if ($gene_is_node(value) && typeof key === \"number\") return $gene_at(value.body, key);")
    # A static path segment is emitted as a string, so `xs/-1` arrives here as
    # `"-1"`. JS coerces `"2"` to an index by itself but not `"-1"`, which is
    # how the from-the-end form went silently missing. Coerce only for indexed
    # containers: a Gene `Map` may legitimately be keyed by the *string*, and
    # the `$gene_map` arm above has already claimed those.
    emitter.line("if (typeof key === \"string\" && key.charCodeAt(0) === 45 && (Array.isArray(value?.$gene_body) || Array.isArray(value) || ArrayBuffer.isView(value))) { const at = Number(key); if (Number.isInteger(at)) key = at; }")
    emitter.line("if (Array.isArray(value?.$gene_body) && typeof key === \"number\") return $gene_at(value.$gene_body, key);")
    emitter.line("if (typeof key === \"number\" && (Array.isArray(value) || ArrayBuffer.isView(value))) return $gene_at(value, key);")
    # A name segment on a node reads a prop, never the node's anatomy.
    emitter.line("if ($gene_is_node(value)) { if (typeof key !== \"string\") $gene_path_fault(value, key, false); return Object.prototype.hasOwnProperty.call(value.props, key) ? value.props[key] : undefined; }")
    emitter.line("if (value[Symbol.for(\"gene.record\")] === true) { if (typeof key !== \"string\") $gene_path_fault(value, key, false); if (Object.prototype.propertyIsEnumerable.call(value, key)) return value[key]; const type = value.constructor; if (type.$gene_fields?.has(key) || type.$gene_error === true) return undefined; $gene_path_fault(value, key, false); }")
    emitter.line("if (typeof key === \"string\" && !(key in Object(value))) { const camel = key.replace(/_([a-z])/g, (_, ch) => ch.toUpperCase()); if (camel in Object(value)) key = camel; }")
    emitter.line("return value[key];")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_path_fault(value" & dynamic & ", key" & dynamic & ", index" & dynamic & ")" & (if typescript: ": never" else: "") & " {")
    inc emitter.indent
    emitter.line("const label = " & (if needsStream: "value instanceof GeneStream ? \"Stream\" : " else: "") & "typeof value === \"string\" ? \"Str\" : typeof value === \"boolean\" ? \"Bool\" : typeof value === \"symbol\" ? \"Sym\" : typeof value === \"bigint\" ? \"Int\" : typeof value === \"number\" ? \"F64\" : Array.isArray(value) ? \"List\" : (value[$gene_prop_order] || value?.$gene_map === true) ? \"Map\" : (value?.constructor?.$gene_name ?? \"Value\");")
    emitter.line("const name = typeof key === \"symbol\" ? Symbol.keyFor(key) ?? key.description : String(key);")
    emitter.line("const message = value?.[Symbol.for(\"gene.record\")] === true ? `${label} has no field '${name}'` : index ? `${label} cannot be indexed through a path` : `${label} has no fields, so '${name}' cannot be read through a path`;")
    emitter.line("throw new $gene_runtime_fault({ _msg: message }, [], true);")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_delete(value" & dynamic & ", key" & dynamic & ")" & dynamic & " {")
    inc emitter.indent
    emitter.line("if (value == null) throw new $gene_runtime_type_error(\"cannot mutate an absent value\");")
    emitter.line("if (Object.isFrozen(value)) throw new $gene_runtime_type_error(\"cannot mutate a frozen value\");")
    emitter.line("if (value?.$gene_map === true) { const had = value.has(key); const old = had ? value.get(key) : null; if (had) value.delete(key); return old; }")
    emitter.line("if (typeof key !== \"string\") throw new $gene_runtime_type_error(\"Map/delete expects a Str key\");")
    emitter.line("if (!Object.prototype.hasOwnProperty.call(value, key)) return null;")
    emitter.line("const old = value[key]; delete value[key];")
    emitter.line("if (value[$gene_prop_order]) { const at = value[$gene_prop_order].indexOf(key); if (at >= 0) value[$gene_prop_order].splice(at, 1); }")
    emitter.line("return old === undefined ? null : old;")
    dec emitter.indent
    emitter.line("}")
    emitter.line("function $gene_set(value" & dynamic & ", key" & dynamic &
      ", next" & dynamic & ")" & dynamic & " {")
    inc emitter.indent
    emitter.line("if (next === undefined) next = null;")
    emitter.line("if (value == null) throw new $gene_runtime_type_error(\"cannot mutate an absent value\");")
    emitter.line("if (Object.isFrozen(value)) throw new $gene_runtime_type_error(\"cannot mutate a frozen value\");")
    emitter.line("if (value[$gene_prop_order]) { if (typeof key !== \"string\") throw new $gene_runtime_type_error(\"Map/set expects a Str key\"); const order = value[$gene_prop_order]; const at = order.indexOf(key); if (next === undefined) { delete value[key]; if (at >= 0) order.splice(at, 1); } else { if (at < 0) order.push(key); Object.defineProperty(value, key, { value: next, enumerable: true, writable: true, configurable: true }); } return next; }")
    emitter.line("if (typeof key === \"bigint\") key = Number(key);")
    emitter.line("if (value?.$gene_map === true) throw new $gene_runtime_type_error(\"cannot mutate an immutable Map\");")
    # A negative index is resolved against the length *before* anything else
    # reads it, so the node-body and array arms below index the same slot the VM
    # would (`updateIndex`), and an out-of-range write raises instead of
    # creating an expando property.
    # Any integer-looking segment, not just the negative form: a write past the
    # end raises in the VM (`updateIndex`) where JS would grow the array or
    # attach an expando, so the coercion has to reach the bounds check for
    # `xs/9` as much as for `xs/-1`.
    emitter.line("if (typeof key === \"string\" && (Array.isArray(value?.$gene_body) || Array.isArray(value) || ArrayBuffer.isView(value))) { const code = key.charCodeAt(0); if (code === 45 || (code >= 48 && code <= 57)) { const at = Number(key); if (Number.isInteger(at)) key = at; } }")
    emitter.line("if (typeof key === \"number\" && (Array.isArray(value?.$gene_body) || Array.isArray(value) || ArrayBuffer.isView(value))) key = $gene_index(\"set\", (Array.isArray(value?.$gene_body) ? value.$gene_body : value).length, key);")
    emitter.line("if (Array.isArray(value?.$gene_body) && typeof key === \"number\") { const length = value.$gene_body.length; const previous = value.$gene_body[key]; value.$gene_body[key] = next === undefined ? null : next; if (!value.$gene_in_progress) { try { value.$gene_validate(); } catch (error) { value.$gene_body.length = length; if (key < length) value.$gene_body[key] = previous; throw error; } } return next; }")
    emitter.line("if (Array.isArray(value) && next === undefined) next = null;")
    emitter.line("if ($gene_is_node(value) && typeof key === \"string\") { if (next === undefined) delete value.props[key]; else value.props[key] = next; return next; }")
    # snake_case -> camelCase is for *host* objects, whose properties are spelled
    # the DOM's way. A declared Gene type's fields are exactly its declared
    # props, so the mapping must not apply to one — during a ctor its fields do
    # not exist yet, and rewriting `light_source` to `lightSource` would create
    # an undeclared key that the closed-schema check then rejects. `$gene_validate`
    # is what distinguishes the two, since only declared types carry it.
    emitter.line("if (typeof key === \"string\" && !(key in Object(value)) && typeof value?.$gene_validate !== \"function\") key = key.replace(/_([a-z])/g, (_, ch) => ch.toUpperCase());")
    emitter.line("const had = Object.prototype.hasOwnProperty.call(value, key); const previous = value[key];")
    emitter.line("if (next === undefined) delete value[key]; else value[key] = next;")
    # An instance still inside its ctor is exempt: its schema is incomplete by
    # construction, and `$gene_new` checks it once when the ctor finishes.
    emitter.line("if (typeof value.$gene_validate === \"function\" && !value.$gene_in_progress) { try { value.$gene_validate(); } catch (error) { if (had) value[key] = previous; else delete value[key]; throw error; } }")
    emitter.line("return next;")
    dec emitter.indent
    emitter.line("}")
    emitter.line()
  if needsCallable: emitter.emitCallableRuntime()
  if needsPathRuntime: emitter.emitPathRuntime()
  for fn in module.defaultBodies:
    emitter.emitDefaultFactory(module, fn)
  for declaration in module.enums:
    emitter.emitEnumDeclaration(declaration)
  var emittedProtocols = initHashSet[string]()
  proc emitProtocolAndParents(declaration: WebProtocolDecl) =
    if declaration.identity in emittedProtocols: return
    for parent in declaration.parents:
      if parent in module.protocols: emitProtocolAndParents(parent)
    emittedProtocols.incl declaration.identity
    emitter.emitProtocolDeclaration(declaration)
  for declaration in module.protocols:
    emitProtocolAndParents(declaration)
  var emittedTypes = initHashSet[string]()
  var visitingTypes = initHashSet[string]()
  proc emitTypeAndParent(declaration: WebTypeDecl) =
    if declaration.sourceName in emittedTypes: return
    if declaration.sourceName in visitingTypes:
      raise webError(declaration.loc,
        "web type inheritance cycle includes " & declaration.sourceName)
    visitingTypes.incl declaration.sourceName
    if declaration.parentName.len > 0:
      var foundParent = false
      for parent in module.types:
        if parent.sourceName == declaration.parentName:
          emitTypeAndParent(parent)
          foundParent = true
          break
      if not foundParent:
        for parent in module.visibleTypes:
          if parent.sourceName == declaration.parentName:
            foundParent = true
            break
      if not foundParent:
        raise newException(WebProfileError,
          "web parent type is not declared in this module: " &
          declaration.parentName)
    emitter.emitTypeDeclaration(module, declaration)
    visitingTypes.excl declaration.sourceName
    emittedTypes.incl declaration.sourceName
  for declaration in module.types:
    emitTypeAndParent(declaration)
  var emittedImpls = initHashSet[pointer]()
  proc emitImplAndSources(implementation: WebImplDecl) =
    let key = cast[pointer](implementation)
    if key in emittedImpls: return
    for methodDecl in implementation.methods:
      if methodDecl.inheritedTargetName.len > 0:
        for ancestor in module.impls:
          if ancestor.targetName == methodDecl.inheritedTargetName:
            emitImplAndSources(ancestor)
    emittedImpls.incl key
    emitter.emitImplDeclaration(implementation)
  for implementation in module.impls:
    emitImplAndSources(implementation)
  var needsEquality = needsMapEquality or moduleUsesStructuralEquality(module)
  if needsEquality:
    let needsObjectEquality =
      moduleExprUsesTypeKind(module, wtkPropMap) or
      moduleExprUsesTypeKind(module, wtkNode) or
      moduleExprUsesTypeKind(module, wtkNominal) or
      moduleExprUsesTypeKind(module, wtkAny) or
      needsPresentEquality
    emitter.emitStructuralEquality(needsMapEquality, needsObjectEquality)
  emitter.emitValidators(module)
  # Constants first: a literal has no dependencies, so one pass in source
  # order is enough and no ordering contract is needed.
  for constant in module.constants:
    if constant.imported: continue
    emitter.currentLoc = constant.loc
    let annotation = if typescript: " : " & tsType(constant.typ) else: ""
    let rendered = emitter.emitExpr(constant.value)
    # An aggregate constant is frozen: a module-level binding is reachable from
    # every function, so a mutable one would be shared mutable state — the very
    # thing rejecting top-level `var` avoids.
    let body =
      if constant.value.kind in {wekList, wekPropMap, wekMap}:
        "Object.freeze(" & rendered & ")"
      else: rendered
    emitter.line("export const " & constant.emittedName & annotation & " = " &
                 body & ";")
  if module.constants.len > 0:
    emitter.line()
  for fn in module.functions:
    emitter.emitFunction(fn)
    if fn.namespacePath.len > 0:
      emitter.line("export { " & fn.emittedName & " as " &
        mangleWebName(fn.sourceName) & " };")
  if module.namespaces.len > 0:
    for i in countdown(module.namespaces.high, 0):
      let namespace = module.namespaces[i]
      var members: seq[string]
      for fn in namespace.functions:
        let memberName = fn.sourceName.split('/')[^1]
        members.add jsString(memberName) & ": " & fn.emittedName
      for child in module.namespaces:
        if child.path.len == namespace.path.len + 1 and
            child.path[0 ..< namespace.path.len] == namespace.path:
          members.add jsString(child.sourceName) & ": " & child.emittedName
      emitter.line((if namespace.path.len == 1: "export " else: "") &
        "const " & namespace.emittedName & " = $gene_namespace({" &
        members.join(", ") & "});")
    emitter.line()
  result = emitter.lines.join("\n")
  lineLocs = emitter.lineLocs
  if result.len == 0 or result[^1] != '\n': result.add '\n'

proc emitDeclarations(module: WebModule): string =
  result.add "// Generated Gene web-profile declarations (TypeScript 5.9.2).\n"
  result.add "declare const $gene_error_message: unique symbol;\n"
  for name, target in module.emittedAliases:
    result.add "export type " & mangleWebName(name) & " = " &
      tsType(bindWebSelf(target, webType(wtkAny))) & ";\n"
  if moduleUsesTypeKind(module, wtkCallable):
    result.add "export declare class GeneCallableView {\n"
    result.add "  invoke(args: unknown[], named?: Record<string, unknown>, site?: unknown): unknown;\n"
    result.add "}\n"
  for imported in module.imports:
    var names: seq[string]
    var locals: seq[string]
    for selection in imported.selections:
      let original = mangleWebName(selection.sourceName)
      let local = mangleWebName(selection.localName)
      names.add(if original == local: original else: original & " as " & local)
      locals.add local
    let target = jsString("./" & splitFile(imported.resolvedPath).name & ".js")
    if names.len == 0:
      result.add "import " & target & ";\n"
    else:
      result.add "import { " & names.join(", ") & " } from " &
        target & ";\n"
      if imported.reexport:
        result.add "export { " & locals.join(", ") & " };\n"
  for constant in module.constants:
    if not constant.imported:
      result.add "export declare const " & constant.emittedName & ": " &
        tsType(constant.typ) & ";\n"
  if moduleUsesTypeKind(module, wtkMap):
    result.add "export declare class GeneMap<K, V> implements Iterable<[K, V]> {\n"
    result.add "  constructor(entries?: Iterable<[K, V]>);\n"
    result.add "  readonly size: number;\n"
    result.add "  get(key: K): V | null;\n"
    result.add "  has(key: K): boolean;\n"
    result.add "  delete(key: K): void;\n"
    result.add "  [Symbol.iterator](): Iterator<[K, V]>;\n"
    result.add "}\n"
  if moduleUsesTypeKind(module, wtkNode):
    result.add "export declare class GeneNode {\n"
    result.add "  head: any; props: Record<string, unknown>; body: unknown[];\n"
    result.add "  constructor(head: any, props?: Record<string, unknown>, body?: unknown[], immutable?: boolean);\n"
    result.add "}\n"
  if moduleUsesTypeKind(module, wtkRange):
    result.add "export declare class GeneRange implements Iterable<bigint> {\n"
    result.add "  constructor(start: bigint, stop: bigint, step?: bigint, inclusive?: boolean, startExcluded?: boolean);\n"
    result.add "  [Symbol.iterator](): Generator<bigint>;\n"
    result.add "}\n"
  if moduleUsesTypeKind(module, wtkStream):
    result.add "export declare class GeneEndOfStream extends Error {}\n"
    result.add "export declare class GeneStream<T> implements Iterable<T> {\n"
    result.add "  constructor(source: Iterator<T>);\n"
    result.add "  has_next(): boolean; peek(): T; next(): T; close(): null;\n"
    result.add "  [Symbol.iterator](): Generator<T, void, unknown>;\n"
    result.add "}\n"
  if moduleUsesTypeKind(module, wtkTask):
    result.add "export declare class GeneCancellation { readonly kind: \"gene_cancellation\"; }\n"
    result.add "export declare class GeneTask<T> implements PromiseLike<T> {\n"
    result.add "  constructor(promise: Promise<T>);\n"
    result.add "  readonly promise: Promise<T>; cancel(): undefined;\n"
    result.add "  then<TResult1 = T, TResult2 = never>(onfulfilled?: ((value: T) => TResult1 | PromiseLike<TResult1>) | null, onrejected?: ((reason: unknown) => TResult2 | PromiseLike<TResult2>) | null): Promise<TResult1 | TResult2>;\n"
    result.add "}\n"
  for declaration in module.enums:
    var variants: seq[string]
    for variant in declaration.variants:
      variants.add "Readonly<{ $gene_tag: " &
        jsString(declaration.sourceName & "/" & variant.sourceName) &
        "; $gene_values: ReadonlyArray<unknown> }>"
    result.add "export type " & declaration.emittedName & " = " &
      variants.join(" | ") & ";\n"
    result.add "export declare const " & declaration.emittedName & ": {\n"
    for variant in declaration.variants:
      if variant.payload.len == 0:
        result.add "  readonly " & variant.emittedName & ": " &
          declaration.emittedName & ";\n"
      else:
        var params: seq[string]
        for i, typ in variant.payload:
          params.add "value" & $i & ": " & tsType(typ)
        result.add "  readonly " & variant.emittedName & ": (" &
          params.join(", ") & ") => " & declaration.emittedName & ";\n"
    result.add "};\n"
  for declaration in module.protocols:
    result.add "export interface " & declaration.emittedName & " {\n"
    for messageDecl in declaration.messages:
      var params: seq[string]
      for param in messageDecl.params:
        params.add param.emittedName & (if param.optional: "?" else: "") & ": " & tsType(bindWebSelf(param.typ, webType(wtkAny)))
      result.add "  readonly [" & messageDecl.symbolName & "]: (" &
        params.join(", ") & ") => " & tsType(bindWebSelf(messageDecl.returnType, webType(wtkAny))) & ";\n"
    result.add "}\n"
    for messageDecl in declaration.ownMessages:
      result.add "export declare const " & messageDecl.symbolName &
        ": unique symbol;\n"
    if declaration.messages.len > 0:
      result.add "export declare const " & declaration.emittedName &
        ": Readonly<{\n"
      for messageDecl in declaration.messages:
        result.add "  " & mangleWebName(messageDecl.sourceName) & ": typeof " &
          messageDecl.symbolName & ";\n"
      result.add "  $defaults: Readonly<{\n"
      for message in declaration.messages:
        if message.defaultFactory.len == 0: continue
        result.add "    " & jsString(message.identity) &
          ": (checkSelf?: (value: unknown, where: string) => unknown) => (this: unknown, ...args: any[]) => any;\n"
      result.add "  }>;\n}>;\n"
  for declaration in module.types:
    result.add "export declare class " & declaration.emittedName &
      (if declaration.parentName.len > 0 and webBuiltinErrorJs(declaration.parentName).len == 0:
        " extends " & mangleWebName(declaration.parentName)
       else: "") & " {\n"
    for field in allFields(module, declaration):
      result.add "  " & field.emittedName &
        (if field.optional: "?" else: "") & ": " & tsType(field.typ) & ";\n"
    result.add "  $gene_body: unknown[];\n"
    for implementation in module.impls:
      if implementation.targetName != declaration.sourceName: continue
      for implMethod in implementation.methods:
        var params: seq[string]
        for param in implMethod.params:
          params.add fixedParamDeclaration(param, true)
        result.add "  readonly [" & implMethod.message.symbolName & "]: (" &
          params.join(", ") & ") => " & tsType(implMethod.returnType) & ";\n"
    result.add "  constructor(fields?: Record<string, unknown>, body?: unknown[], $in_progress?: boolean, immutable?: boolean);\n"
    let constructor = inheritedConstructor(module, declaration)
    if constructor != nil:
      var params: seq[string]
      for param in constructor.params:
        params.add fixedParamDeclaration(param, true)
      result.add "  static $gene_new(" & params.join(", ") & "): " &
        declaration.emittedName & ";\n"
    for methodDecl in declaration.methods:
      var params: seq[string]
      for param in methodDecl.params:
        params.add fixedParamDeclaration(param, true)
      result.add "  " & methodDecl.emittedName & "(" & params.join(", ") &
        "): " & tsType(methodDecl.returnType) & ";\n"
    result.add "}\n"
  for fn in module.functions:
    if not fn.publicExport and fn.namespacePath.len == 0: continue
    var params: seq[string]
    for i, param in fn.params:
      params.add param.emittedName & (if param.optional and fn.params[i .. ^1].allIt(it.optional): "?" else: "") & ": " &
        (if param.named or param.optional: "(" & tsType(param.typ) & ") | undefined"
         else: tsType(param.typ))
    if fn.namedRest.namedRest:
      params.add fn.namedRest.emittedName & ": Record<string, " &
        tsType(fn.namedRest.typ) & ">"
    result.add "export declare function " & mangleWebName(fn.sourceName) & "(" &
      params.join(", ") & "): " &
      (if fn.async: "Promise<" & tsType(fn.returnType) & ">"
       else: tsType(fn.returnType)) & ";\n"
  for namespace in module.namespaces:
    if namespace.path.len != 1: continue
    result.add "export declare const " & namespace.emittedName &
      ": Readonly<{\n"
    for fn in namespace.functions:
      var params: seq[string]
      for i, param in fn.params:
        params.add param.emittedName & (if param.optional and fn.params[i .. ^1].allIt(it.optional): "?" else: "") & ": " &
          (if param.named or param.optional: "(" & tsType(param.typ) & ") | undefined"
           else: tsType(param.typ))
      if fn.namedRest.namedRest:
        params.add fn.namedRest.emittedName & ": Record<string, " &
          tsType(fn.namedRest.typ) & ">"
      result.add "  " & mangleWebName(fn.sourceName.split('/')[^1]) & ": (" &
        params.join(", ") & ") => " &
        (if fn.async: "Promise<" & tsType(fn.returnType) & ">"
         else: tsType(fn.returnType)) & ";\n"
    for child in module.namespaces:
      if child.path.len == 2 and child.path[0] == namespace.path[0]:
        result.add "  " & mangleWebName(child.sourceName) & ": Readonly<Record<string, unknown>>;\n"
    result.add "}>;\n"

const sourceMapBase64 =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

proc encodeVlq(value: int): string =
  var encoded = if value < 0: ((-value) shl 1) or 1 else: value shl 1
  while true:
    var digit = encoded and 31
    encoded = encoded shr 5
    if encoded > 0: digit = digit or 32
    result.add sourceMapBase64[digit]
    if encoded == 0: break

proc sourceMappings(lineLocs: openArray[SourceLoc]): string =
  var previousSourceLine = 0
  var previousSourceCol = 0
  for i, loc in lineLocs:
    if i > 0: result.add ';'
    if not loc.hasSourceLoc: continue
    let sourceLine = max(0, loc.line - 1)
    let sourceCol = max(0, loc.col - 1)
    result.add encodeVlq(0) # generated column
    result.add encodeVlq(0) # source index
    result.add encodeVlq(sourceLine - previousSourceLine)
    result.add encodeVlq(sourceCol - previousSourceCol)
    previousSourceLine = sourceLine
    previousSourceCol = sourceCol

proc webAssetName*(module: WebModule): string =
  ## The base name for this module's artifacts. A file on disk is named by its
  ## path; an embedded block has no file and carries its own name.
  if module.assetName.len > 0: module.assetName
  else: splitFile(module.sourcePath).name

proc sourceMapContent(module: WebModule): string =
  ## What a browser is allowed to read. For an embedded block that is the
  ## block's own text and nothing else — reading `sourcePath` here would hand
  ## every browser the entire server module the block happens to live in.
  if module.embedded or module.hostModule: module.embeddedSource
  else: readFile(module.sourcePath)

proc emitSourceMap(module: WebModule, outputName: string,
                   lineLocs: openArray[SourceLoc]): string =
  $(%*{
    "version": 3,
    "file": outputName,
    "sourceRoot": "",
    "sources": [module.portableSourceName],
    "sourcesContent": [sourceMapContent(module)],
    "names": newSeq[string](),
    "mappings": sourceMappings(lineLocs)
  })

proc emitWebArtifacts*(module: WebModule): WebArtifacts =
  var jsLocs, tsLocs: seq[SourceLoc]
  result.js = emitModule(module, false, jsLocs)
  result.ts = emitModule(module, true, tsLocs)
  result.declarations = emitDeclarations(module)
  let base = module.webAssetName()
  result.sourceMap = emitSourceMap(module, base & ".mjs", jsLocs)
  result.tsSourceMap = emitSourceMap(module, base & ".ts", tsLocs)
  result.js.add "//# sourceMappingURL=" & base & ".mjs.map\n"
  result.ts.add "//# sourceMappingURL=" & base & ".ts.map\n"

# --- the compile_web_asset seam ----------------------------------------------
#
# One interface owns everything a caller would otherwise re-derive: when to
# compile, where the bytes go, how the map is redacted, how the entry is
# checked, and what URLs the result answers to. Two adapters sit on it — the
# file adapter above (`gene build --target web`, unchanged) and the serve
# adapter the runtime uses. Neither application code nor request handling ever
# sees JavaScript, a hash, or a source map.

type
  WebAssetRoute* = object
    ## One publishable file. The name is relative to whatever asset base the
    ## owning application is configured with, so relocating the whole
    ## deployment under a reverse-proxy prefix moves every route at once.
    fileName*: string
    contentType*: string
    body*: string
    isSourceMap*: bool

  WebAsset* = ref object
    ## An immutable compiled entry. Everything a caller might be tempted to
    ## reach for — the JavaScript, its map, the hashes, the entry's name — is
    ## private; the only public surface is "what routes do you publish" and
    ## "what does a script tag for you look like".
    name: string
    identity: string
    entryFile: string
    mapFile: string
    js: string
    sourceMap: string
    entryName: string
    entryAsync: bool
    dependencies: seq[WebAssetRoute]

# Content addressing is the cache-correctness boundary for every generated
# route, so a hash collision would serve stale bytes under a fresh URL; that
# rules out the cheap non-cryptographic hashes. SHA-256 comes from digest.nim.

proc webContentHash*(bytes: string): string =
  ## The content address every generated route is named by. Truncated to 128
  ## bits: still far past any collision an application can produce, and short
  ## enough that a URL stays readable in devtools.
  sha256Hex(bytes)[0 ..< 32]

proc audioWorkletFile(): string =
  "gene-audio-" & webContentHash(webAudioWorklet) & ".js"

proc jsIdentifierIsSafe(name: string): bool =
  if name.len == 0: return false
  for i, c in name:
    case c
    of 'A'..'Z', 'a'..'z', '_', '$': discard
    of '0'..'9':
      if i == 0: return false
    else: return false
  true

proc webAssetEntryFile*(asset: WebAsset): string = asset.entryFile
proc webAssetIdentity*(asset: WebAsset): string = asset.identity
proc webAssetName*(asset: WebAsset): string = asset.name

proc webAssetRoutes*(asset: WebAsset): seq[WebAssetRoute] =
  ## Everything this asset publishes. The map is listed even when a deployment
  ## chooses not to answer for it, so the decision stays with the server rather
  ## than being baked into bytes that are already hashed.
  result = @[WebAssetRoute(fileName: asset.entryFile,
                  contentType: "text/javascript; charset=utf-8",
                  body: asset.js),
    WebAssetRoute(fileName: asset.mapFile,
                  contentType: "application/json; charset=utf-8",
                  body: asset.sourceMap, isSourceMap: true)] & asset.dependencies
  # Every generated reference is a relative same-origin module URL. Publishing
  # the immutable helper with the graph also covers embedded web_module assets.
  if result.anyIt(it.body.contains(audioWorkletFile())):
    result.add WebAssetRoute(fileName: audioWorkletFile(),
      contentType: "text/javascript; charset=utf-8", body: webAudioWorklet)

proc webAssetMountModule*(asset: WebAsset, mountId: string): WebAssetRoute =
  ## The placement bootstrap: the only code that knows a mount id. It is a
  ## generated sibling importing a generated sibling by a relative specifier,
  ## so the pair relocates together under any asset base, and its own content
  ## address covers both the mount id and the entry hash it names — which is
  ## why the entry has to be hashed first.
  var lines: seq[string]
  lines.add "// Generated mount for " & asset.identity & "; do not edit."
  lines.add "import { " & asset.entryName & " } from " &
    jsString("./" & asset.entryFile) & ";"
  lines.add "const root = document.getElementById(" & jsString(mountId) & ");"
  lines.add "if (root === null) throw new Error(" &
    jsString("gene web mount \"" & mountId & "\" is not in the document") & ");"
  if asset.entryAsync:
    # A rejected entry must not decay into an unhandled rejection, which many
    # pages never surface. Rethrowing on the task queue makes it an ordinary
    # uncaught error: it reaches window.onerror, the console, and any error
    # reporter already installed.
    lines.add "Promise.resolve(" & asset.entryName &
      "(root)).catch((error) => { queueMicrotask(() => { throw error; }); });"
  else:
    lines.add asset.entryName & "(root);"
  let body = lines.join("\n") & "\n"
  WebAssetRoute(fileName: asset.name & ".mount-" & webContentHash(body) & ".js",
                contentType: "text/javascript; charset=utf-8", body: body)

proc checkWebEntry(module: WebModule, identity: string):
    tuple[name: string, async: bool] =
  ## `main : EventTarget -> Nil`, verified against the analyzed module rather
  ## than against a string appended after emission. A missing, duplicated, or
  ## mis-typed entry is reported at the declaration the author wrote.
  var found: WebFunction = nil
  for fn in module.functions:
    if fn.namespacePath.len == 0 and fn.sourceName == "main":
      if found != nil:
        raise webError(fn.loc, "web module " & identity &
          " declares more than one `main`")
      found = fn
  if found == nil:
    raise webError(module.loc, "web module " & identity &
      " has no entry: it must declare `(fn main [root : EventTarget] : Nil ...)`")
  if found.generator:
    raise webError(found.loc, "web module entry `main` must not be a generator")
  if found.params.len != 1:
    raise webError(found.loc,
      "web module entry `main` takes exactly one mount parameter, got " &
      $found.params.len)
  if found.params[0].typ.kind != wtkDomTarget:
    raise webError(found.loc,
      "web module entry `main` must take `EventTarget`, got " &
      typeName(found.params[0].typ))
  if found.params[0].named:
    # The host calls the entry, and a host has no props to pass. A named
    # parameter here would compile — the lowering is positional — and mean
    # nothing, which is worse than being refused.
    raise webError(found.loc,
      "web module entry `main` takes its mount positionally, not as `^" &
      found.params[0].argName & "`")
  if found.returnType.kind != wtkNil:
    raise webError(found.loc,
      "web module entry `main` must return Nil, got " &
      typeName(found.returnType))
  if not jsIdentifierIsSafe(found.emittedName):
    raise webError(found.loc, "web module entry `main` has no emittable name")
  (found.emittedName, found.async)

proc compileWebAsset*(unit: SourceUnit, identity, assetName,
                      embeddedSource: string): WebAsset =
  ## The seam. In: one synthetic source unit and the stable identity it is
  ## known by. Out: an immutable asset that knows its own URLs. Hashing order
  ## is fixed here and nowhere else, because it is genuinely circular
  ## otherwise: the JavaScript ends with the map's URL, so the map has to be
  ## finished and named before the JavaScript can be.
  var macroExports: Table[string, MacroDef]
  let module = analyzeWebUnitWithImports(unit, identity,
    initTable[string, WebFunctionSig](),
    initTable[string, WebTypeDecl](),
    initTable[string, WebEnumDecl](),
    initTable[string, WebProtocolDecl](),
    initTable[string, Table[string, MacroDef]](), macroExports,
    embedded = true)
  module.assetName = assetName
  module.embeddedSource = embeddedSource
  let entry = checkWebEntry(module, identity)
  var jsLocs: seq[SourceLoc]
  var js = emitModule(module, false, jsLocs)
  # 1. the map names a stable file, never a content-addressed one;
  let sourceMap = emitSourceMap(module, assetName & ".js", jsLocs)
  # 2. hashing it fixes the map's URL;
  let mapFile = assetName & "-" & webContentHash(sourceMap) & ".js.map"
  # 3. only now may that URL be appended to the JavaScript;
  js.add "//# sourceMappingURL=" & mapFile & "\n"
  # 4. and hashing the finished JavaScript fixes the entry's URL.
  let entryFile = assetName & "-" & webContentHash(js) & ".js"
  WebAsset(name: assetName, identity: identity, entryFile: entryFile,
           mapFile: mapFile, js: js, sourceMap: sourceMap,
           entryName: entry.name, entryAsync: entry.async)

proc writeWebModule(module: WebModule, outDir: string,
                    resultPaths: var seq[string]) =
  let artifacts = emitWebArtifacts(module)
  createDir(outDir)
  let base = module.webAssetName()
  let outputs = [
    (outDir / (base & ".mjs"), artifacts.js),
    (outDir / (base & ".ts"), artifacts.ts),
    (outDir / (base & ".d.ts"), artifacts.declarations),
    (outDir / (base & ".mjs.map"), artifacts.sourceMap),
    (outDir / (base & ".ts.map"), artifacts.tsSourceMap)
  ]
  for (path, content) in outputs:
    writeFile(path, content)
    resultPaths.add path
  if artifacts.js.contains(audioWorkletFile()):
    let path = outDir / audioWorkletFile()
    if not fileExists(path):
      writeFile(path, webAudioWorklet)
      resultPaths.add path

proc loadWebGraph(sourcePath: string,
                  readSource: proc(path: string): string {.closure.} = nil): seq[WebModule] =
  let entry = normalizedPath(absolutePath(sourcePath))
  if readSource == nil and not fileExists(entry):
    raise newException(WebProfileError, "file not found: " & sourcePath)
  var states = initTable[string, int]() # 1 visiting, 2 complete
  var modules = initTable[string, WebModule]()
  var macroArtifacts = initTable[string, Table[string, MacroDef]]()
  var order: seq[string]
  var basenames = initTable[string, string]()

  proc resolveExport(module: WebModule, name: string):
      tuple[owner: WebModule, name: string] =
    for fn in module.functions:
      if (fn.publicExport or fn.namespacePath.len > 0) and fn.sourceName == name:
        return (module, name)
    for namespace in module.namespaces:
      if namespace.path.join("/") == name:
        raise webError(module.loc, "namespace-valued imports are outside the web profile: " & name)
    for constant in module.constants:
      if not constant.imported and constant.sourceName == name:
        return (module, name)
    if module.aliases.hasKey(name): return (module, name)
    for declaration in module.types:
      if declaration.sourceName == name: return (module, name)
    for declaration in module.enums:
      if declaration.sourceName == name: return (module, name)
    for declaration in module.protocols:
      if declaration.sourceName == name: return (module, name)
    for imported in module.imports:
      if not imported.reexport: continue
      for selection in imported.selections:
        if selection.localName == name:
          return resolveExport(modules[imported.resolvedPath], selection.sourceName)
    raise webError(module.loc, "web module has no exported declaration: " & name)

  proc typeOrigin(module: WebModule, name: string): string =
    for declaration in module.types:
      if declaration.sourceName == name: return module.sourcePath & "\x1f" & name
    for declaration in module.enums:
      if declaration.sourceName == name: return module.sourcePath & "\x1f" & name
    for declaration in module.protocols:
      if declaration.sourceName == name: return module.sourcePath & "\x1f" & name
    for imported in module.imports:
      for selection in imported.selections:
        if selection.localName == name:
          return typeOrigin(modules[imported.resolvedPath], selection.sourceName)
    module.sourcePath & "\x1f" & name

  proc remapType(typ: WebType, owner: WebModule,
                 aliases: Table[string, string]): WebType =
    if typ == nil: return nil
    result = WebType(kind: typ.kind, name: typ.name,
      namedKeys: typ.namedKeys, checkedErrors: typ.checkedErrors, optionalParams: typ.optionalParams)
    if typ.kind == wtkNominal:
      result.name = aliases.getOrDefault(typeOrigin(owner, typ.name), typ.name)
    result.item = remapType(typ.item, owner, aliases)
    result.returnType = remapType(typ.returnType, owner, aliases)
    result.restType = remapType(typ.restType, owner, aliases)
    for param in typ.params: result.params.add remapType(param, owner, aliases)
    for member in typ.members: result.members.add remapType(member, owner, aliases)
    for item in typ.namedTypes: result.namedTypes.add remapType(item, owner, aliases)
    for item in typ.errorTypes: result.errorTypes.add remapType(item, owner, aliases)

  proc remapParams(params: seq[WebParam], owner: WebModule,
                   aliases: Table[string, string]): seq[WebParam] =
    for param in params:
      var mapped = param
      mapped.typ = remapType(param.typ, owner, aliases)
      result.add mapped

  proc visit(path: string) =
    if states.getOrDefault(path) == 1:
      raise newException(WebProfileError,
        "web module initialization cycle: " & path)
    if states.getOrDefault(path) == 2:
      return
    let embedded = embeddedModuleSourceByKey(path)
    let hostModule = embedded.len > 0
    if not hostModule and readSource == nil and not fileExists(path):
      raise newException(WebProfileError, "web import not found: " & path)
    states[path] = 1
    let source =
      if hostModule: embedded
      elif readSource == nil: readFile(path)
      else: readSource(path)
    let unit = readAllWithLocs(source, path)
    var importSpecs: seq[WebImport]
    for i, form in unit.forms:
      if i > 0 and form.kind == vkNode and form.head.isSym("import"):
        if form.isPathImport: continue
        let loc =
          if unit.locs.hasKey(form.bits): unit.locs[form.bits]
          else: unit.formLocs[i]
        importSpecs.add parseWebImport(form, loc, path)
    for spec in importSpecs:
      visit(spec.resolvedPath)
    var imported = initTable[string, WebFunctionSig]()
    var importedTypes = initTable[string, WebTypeDecl]()
    var importedConstants = initTable[string, WebConstant]()
    var importedAliases = initTable[string, WebType]()
    var importedEnums = initTable[string, WebEnumDecl]()
    var importedProtocols = initTable[string, WebProtocolDecl]()
    var importedMacros = initTable[string, Table[string, MacroDef]]()
    var typeAliases = initTable[string, string]()
    for spec in importSpecs:
      for selection in spec.selections:
        if macroArtifacts[spec.resolvedPath].hasKey(selection.sourceName): continue
        let resolved = resolveExport(modules[spec.resolvedPath], selection.sourceName)
        typeAliases[typeOrigin(resolved.owner, resolved.name)] = selection.localName
    for spec in importSpecs:
      let importedModule = modules[spec.resolvedPath]
      let dependencyMacros = macroArtifacts[spec.resolvedPath]
      importedMacros[spec.sourcePath] = dependencyMacros
      var protocolAliases = initTable[string, string]()
      for selection in spec.selections:
        if dependencyMacros.hasKey(selection.sourceName): continue
        let resolved = resolveExport(importedModule, selection.sourceName)
        for declaration in resolved.owner.protocols:
          if declaration.sourceName == resolved.name:
            protocolAliases[resolved.name] = selection.localName
      for selection in spec.selections:
        if dependencyMacros.hasKey(selection.sourceName):
          if spec.reexport:
            raise webError(spec.loc, "macro re-exports are outside the web profile")
          continue
        let resolved = resolveExport(importedModule, selection.sourceName)
        let dependency = resolved.owner
        let resolvedName = resolved.name
        if dependency.aliases.hasKey(resolvedName):
          importedAliases[selection.localName] = dependency.aliases[resolvedName]
          continue
        var found: WebFunction = nil
        for fn in dependency.functions:
          if fn.sourceName == resolvedName:
            found = fn
            break
        if found == nil:
          var foundConstant: WebConstant = nil
          for constant in dependency.constants:
            if constant.sourceName == resolvedName:
              foundConstant = constant
              break
          if foundConstant != nil:
            # Keep the literal for static analysis, but reference the exported
            # ESM binding at runtime so collection constants retain identity.
            importedConstants[selection.localName] = WebConstant(
              sourceName: selection.localName,
              emittedName: mangleWebName(selection.localName),
              typ: foundConstant.typ, value: foundConstant.value,
              imported: true, loc: spec.loc)
            continue
          var foundDeclaration = false
          for declaration in dependency.types:
            if declaration.sourceName == resolvedName:
              let bodySchema = allBodySchema(dependency, declaration)
              var implementedProtocols: seq[string]
              for visible in dependency.visibleProtocols:
                protocolAliases[visible.sourceName] = typeAliases.getOrDefault(
                  typeOrigin(dependency, visible.sourceName), visible.sourceName)
              for protocolName in allImplementedProtocols(dependency,
                                                          declaration):
                implementedProtocols.add protocolAliases.getOrDefault(
                  protocolName, protocolName)
              var fields = allFields(dependency, declaration)
              for field in fields.mitems:
                field.typ = remapType(field.typ, dependency, typeAliases)
              var bodyFields: seq[WebType]
              for field in bodySchema.fixed:
                bodyFields.add remapType(field, dependency, typeAliases)
              var methods: seq[WebMethod]
              for methodDecl in allTypeMethods(dependency, declaration):
                methods.add WebMethod(sourceName: methodDecl.sourceName,
                  emittedName: methodDecl.emittedName,
                  params: remapParams(methodDecl.params, dependency, typeAliases),
                  returnType: remapType(methodDecl.returnType, dependency, typeAliases),
                  body: methodDecl.body, loc: methodDecl.loc,
                  sourceForm: methodDecl.sourceForm,
                  generator: methodDecl.generator,
                  declaresOverride: methodDecl.declaresOverride,
                  annotationSelf: remapType(methodDecl.annotationSelf, dependency, typeAliases))
              var protocolMethods: seq[WebImplMethod]
              for methodDecl in allProtocolMethods(dependency, declaration):
                protocolMethods.add WebImplMethod(protocolName: methodDecl.protocolName,
                  targetName: selection.localName, message: methodDecl.message,
                  params: remapParams(methodDecl.params, dependency, typeAliases),
                  returnType: remapType(methodDecl.returnType, dependency, typeAliases),
                  annotationSelf: remapType(methodDecl.annotationSelf, dependency, typeAliases),
                  body: methodDecl.body, sourceForm: methodDecl.sourceForm, loc: methodDecl.loc,
                  generator: methodDecl.generator)
              var protocolBindings = initTable[string, WebType]()
              for ancestor in typeLineage(dependency, declaration):
                for identity, binding in ancestor.protocolBindings:
                  if not protocolBindings.hasKey(identity):
                    protocolBindings[identity] = remapType(binding, dependency, typeAliases)
              let originalCtor = inheritedConstructor(dependency, declaration)
              let constructor = if originalCtor == nil: nil
                else: WebConstructor(params: remapParams(originalCtor.params,
                                       dependency, typeAliases),
                  body: originalCtor.body, loc: originalCtor.loc,
                  sourceForm: originalCtor.sourceForm)
              importedTypes[selection.localName] = WebTypeDecl(
                sourceName: selection.localName,
                emittedName: mangleWebName(selection.localName),
                originId: dependency.sourcePath & "\x1f" & resolvedName,
                fields: fields, bodyFields: bodyFields,
                bodyRest: remapType(bodySchema.rest, dependency, typeAliases),
                methods: methods, constructor: constructor,
                implementedProtocols: implementedProtocols,
                protocolMethods: protocolMethods, protocolBindings: protocolBindings,
                implementsError: declaration.implementsError,
                faultBranch: declaration.faultBranch,
                loc: spec.loc)
              foundDeclaration = true
          for declaration in dependency.enums:
            if declaration.sourceName == resolvedName:
              var variants: seq[WebEnumVariant]
              for variant in declaration.variants:
                var mapped = WebEnumVariant(sourceName: variant.sourceName,
                  emittedName: variant.emittedName)
                for payload in variant.payload:
                  mapped.payload.add remapType(payload, dependency, typeAliases)
                variants.add mapped
              importedEnums[selection.localName] = WebEnumDecl(
                sourceName: selection.localName,
                identityName: declaration.identityName,
                emittedName: mangleWebName(selection.localName),
                variants: variants, loc: spec.loc)
              foundDeclaration = true
          for declaration in dependency.protocols:
            if declaration.sourceName == resolvedName:
              let importedProtocol = WebProtocolDecl(
                sourceName: selection.localName,
                emittedName: mangleWebName(selection.localName), loc: spec.loc,
                identity: declaration.identity, parents: declaration.parents,
                universal: declaration.universal, resolvedClosure: true)
              for messageDecl in declaration.messages:
                importedProtocol.messages.add WebProtocolMessage(
                  sourceName: messageDecl.sourceName,
                  symbolName: mangleWebName(selection.localName) & "." &
                    mangleWebName(messageDecl.sourceName),
                  params: remapParams(messageDecl.params, dependency, typeAliases),
                  returnType: remapType(messageDecl.returnType, dependency, typeAliases),
                  loc: spec.loc, identity: messageDecl.identity,
                  ownerIdentity: messageDecl.ownerIdentity, ownerName: messageDecl.ownerName,
                  sourceForm: messageDecl.sourceForm,
                  generator: messageDecl.generator,
                  universalDefault: messageDecl.universalDefault,
                  selfDependent: messageDecl.selfDependent,
                  defaultFactory: (if messageDecl.defaultFactory.len == 0: "" else:
                    mangleWebName(selection.localName) & ".$defaults[" & jsString(messageDecl.identity) & "]"))
                if messageDecl.ownerIdentity == declaration.identity:
                  importedProtocol.ownMessages.add importedProtocol.messages[^1]
              importedProtocols[selection.localName] = importedProtocol
              foundDeclaration = true
          if not foundDeclaration:
            raise webError(spec.loc, "web module has no exported declaration: " &
              resolvedName)
          continue
        if imported.hasKey(selection.localName):
          raise webError(spec.loc, "duplicate web import: " & selection.localName)
        var paramTypes: seq[WebType]
        var anyNamed = false
        let mappedParams = remapParams(found.params, dependency, typeAliases)
        for param in mappedParams:
          paramTypes.add param.typ
          if param.named or param.optional: anyNamed = true
        # The named parameters travel with the import. Without this an imported
        # `^`-taking function looks positional at every call site outside its
        # own module, which is every call site that matters for an API — and
        # the call would fail on arity rather than on anything a reader could
        # act on.
        var mappedRest = found.namedRest
        if mappedRest.namedRest:
          mappedRest.typ = remapType(mappedRest.typ, dependency, typeAliases)
        imported[selection.localName] = WebFunctionSig(
          params: paramTypes,
          namedParams: (if anyNamed: mappedParams else: @[]),
          namedRest: mappedRest,
          returnType: remapType(found.returnType, dependency, typeAliases),
          callName: mangleWebName(selection.localName),
          valueName: mangleWebName(selection.localName),
          generator: false, async: found.async)
    var macroExports: Table[string, MacroDef]
    let module = analyzeWebModuleWithImports(source, path, imported,
                                             importedTypes, importedEnums,
                                             importedProtocols,
                                             importedMacros, macroExports,
                                             importedConstants, importedAliases,
                                             hostModule = hostModule)
    if hostModule:
      # The source map publishes the module's own text; there is no file behind
      # `path` to read.
      module.embeddedSource = source
    let base = splitFile(path).name
    if basenames.hasKey(base) and basenames[base] != path:
      raise newException(WebProfileError,
        "web output module name collision: " & basenames[base] & " and " & path)
    basenames[base] = path
    modules[path] = module
    macroArtifacts[path] = macroExports
    states[path] = 2
    order.add path

  visit(entry)
  for path in order:
    result.add modules[path]

proc buildWebModule*(sourcePath, outDir: string): seq[string] =
  for module in loadWebGraph(sourcePath):
    writeWebModule(module, outDir, result)

proc compileWebFileAsset*(sourcePath: string,
                          readSource: proc(path: string): string {.closure.}): WebAsset =
  ## Publish an authored Gene module graph using the same mount mechanism as
  ## web_module. The native caller supplies the source reads;
  ## no application JS bootstrap or temporary emitted directory is required.
  let modules = loadWebGraph(sourcePath, readSource)
  let entry = modules[^1]
  let main = checkWebEntry(entry, sourcePath)
  var emitted: seq[WebArtifacts]
  var fingerprint = ""
  for module in modules:
    if module.externs.len > 0:
      raise webError(module.loc,
        "web/load serves Gene modules only; js/fn imports require an explicit external asset host")
    let artifacts = emitWebArtifacts(module)
    emitted.add artifacts
    fingerprint.add module.webAssetName() & "\x00" & artifacts.js & "\x00" & artifacts.sourceMap
  let prefix = "client-" & webContentHash(fingerprint) & "-"
  result = WebAsset(name: entry.webAssetName(), identity: prefix & entry.webAssetName(),
    entryName: main.name, entryAsync: main.async)
  for i, module in modules:
    let base = module.webAssetName()
    var js = emitted[i].js
    for dependency in modules:
      let name = dependency.webAssetName()
      js = js.replace(jsString("./" & name & ".mjs"),
                      jsString("./" & prefix & name & ".mjs"))
    js = js.replace("sourceMappingURL=" & base & ".mjs.map",
                    "sourceMappingURL=" & prefix & base & ".mjs.map")
    let file = prefix & base & ".mjs"
    let mapFile = file & ".map"
    if i == modules.high:
      result.entryFile = file
      result.mapFile = mapFile
      result.js = js
      result.sourceMap = emitted[i].sourceMap
    else:
      result.dependencies.add WebAssetRoute(fileName: file,
        contentType: "text/javascript; charset=utf-8", body: js)
      result.dependencies.add WebAssetRoute(fileName: mapFile,
        contentType: "application/json; charset=utf-8", body: emitted[i].sourceMap,
        isSourceMap: true)

const webAssetCacheFormat = 1

const webAssetCacheLimit* = 64
  ## Entries kept. A source tree that is run from content-addressed snapshots
  ## names a new entry path for every change, so the oldest entries go.

proc pruneWebAssetCache(cacheDir, keep: string) =
  var entries: seq[(Time, string)]
  try:
    for kind, path in walkDir(cacheDir):
      if kind == pcFile and path.endsWith(".json"):
        entries.add (getLastModificationTime(path), path)
  except OSError:
    return
  if entries.len <= webAssetCacheLimit: return
  entries.sort(proc (a, b: (Time, string)): int = cmp(b[0], a[0]))
  for i in webAssetCacheLimit ..< entries.len:
    if entries[i][1] != keep:
      try: removeFile(entries[i][1])
      except OSError: discard

proc webAssetToJson(asset: WebAsset, entry, compiler: string,
                    sources: seq[(string, string)]): JsonNode =
  var dependencies = newJArray()
  for route in asset.dependencies:
    dependencies.add %*{"file": route.fileName, "type": route.contentType,
                        "body": route.body, "map": route.isSourceMap}
  var files = newJArray()
  for (path, digest) in sources:
    files.add %*{"path": path, "sha256": digest}
  %*{"format": webAssetCacheFormat, "compiler": compiler, "entry": entry,
     "name": asset.name, "identity": asset.identity,
     "entryFile": asset.entryFile, "mapFile": asset.mapFile,
     "js": asset.js, "sourceMap": asset.sourceMap,
     "entryName": asset.entryName, "entryAsync": asset.entryAsync,
     "dependencies": dependencies, "sources": files}

proc cachedField(node: JsonNode, key: string, kind: JsonNodeKind): JsonNode =
  ## A stored value of exactly the expected kind. A file that parses but has
  ## the wrong shape must never reach the page as an empty or partial script.
  if node == nil or node.kind != JObject or not node.hasKey(key) or
      node[key].kind != kind:
    raise newException(ValueError, "damaged web asset cache entry: " & key)
  node[key]

proc webAssetFromJson(node: JsonNode): WebAsset =
  result = WebAsset(
    name: node.cachedField("name", JString).getStr(),
    identity: node.cachedField("identity", JString).getStr(),
    entryFile: node.cachedField("entryFile", JString).getStr(),
    mapFile: node.cachedField("mapFile", JString).getStr(),
    js: node.cachedField("js", JString).getStr(),
    sourceMap: node.cachedField("sourceMap", JString).getStr(),
    entryName: node.cachedField("entryName", JString).getStr(),
    entryAsync: node.cachedField("entryAsync", JBool).getBool())
  for item in node.cachedField("dependencies", JArray).items:
    result.dependencies.add WebAssetRoute(
      fileName: item.cachedField("file", JString).getStr(),
      contentType: item.cachedField("type", JString).getStr(),
      body: item.cachedField("body", JString).getStr(),
      isSourceMap: item.cachedField("map", JBool).getBool())

proc compileWebFileAssetCached*(sourcePath: string,
                                readSource: proc(path: string): string {.closure.},
                                cacheDir, compilerDigest: string): WebAsset =
  ## `compileWebFileAsset` with the finished asset remembered on disk. Loading
  ## and emitting a client's module graph is the slow part of starting an
  ## application, and its output is a pure function of the compiler and of the
  ## source text it read, so an entry is reused only while the same compiler
  ## runs and every source file it read still hashes to what it did. Anything
  ## else, including an unreadable, partial or stale file, compiles again. One
  ## file per entry path, so a new compiler replaces its predecessor's output
  ## instead of leaving it behind.
  if cacheDir.len == 0 or compilerDigest.len == 0 or readSource == nil:
    return compileWebFileAsset(sourcePath, readSource)
  let entry = normalizedPath(absolutePath(sourcePath))
  let file = cacheDir / (webContentHash(entry) & ".json")
  try:
    if fileExists(file):
      let node = parseJson(readFile(file))
      if node.cachedField("format", JInt).getInt() == webAssetCacheFormat and
          node.cachedField("compiler", JString).getStr() == compilerDigest and
          node.cachedField("entry", JString).getStr() == entry:
        var fresh = true
        for item in node.cachedField("sources", JArray).items:
          if sha256Hex(readSource(item.cachedField("path", JString).getStr())) !=
              item.cachedField("sha256", JString).getStr():
            fresh = false
            break
        if fresh: return webAssetFromJson(node)
  except CatchableError:
    discard
  var sources: seq[(string, string)]
  var seen = initHashSet[string]()
  let recording = proc(path: string): string =
    result = readSource(path)
    if path notin seen:
      seen.incl path
      sources.add (path, sha256Hex(result))
  result = compileWebFileAsset(sourcePath, recording)
  try:
    createDir(cacheDir)
    let temporary = file & ".tmp-" & $getCurrentProcessId()
    writeFile(temporary, $webAssetToJson(result, entry, compilerDigest, sources))
    moveFile(temporary, file)
    pruneWebAssetCache(cacheDir, file)
  except CatchableError:
    discard
