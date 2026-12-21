// Shared JS/TS Path runtime. Keep the public segment list intact; only the
// execution plan flattens nested Paths. undefined is a miss, null a stored nil.
const { $gene_path, $gene_path_splice, $gene_path_tool, $gene_path_marker,
        $gene_path_step, $gene_path_set } = (() => {
  const segmentTag = Symbol.for('gene.path_segment');
  const order = Symbol.for('gene.prop-order');
  const record = Symbol.for('gene.record');
  const isPath = (v /*: any*/) => v?.[Symbol.for('gene.path_value')] === true;
  const isText = (v /*: any*/) => typeof v === 'string';
  const text = (v /*: any*/) => v;
  const own = (v /*: any*/, k /*: any*/) => Object.prototype.hasOwnProperty.call(v, k);
  const isHash = (v /*: any*/) => v?.$gene_map === true && !v[order];
  const isRecord = (v /*: any*/) => v?.[record] === true;
  const isStream = (v /*: any*/) => v instanceof GeneStream ||
    (typeof v?.has_next === 'function' && typeof v.next === 'function' && typeof v.close === 'function');
  const isRange = (v /*: any*/) => v instanceof GeneRange ||
    (v?.constructor?.name === 'GeneRange' && typeof v.step === 'bigint');
  const isMap = (v /*: any*/) => v != null && typeof v === 'object' &&
    (v[order] || isHash(v) || Object.getPrototypeOf(v) === Object.prototype || Object.getPrototypeOf(v) === null);

  function fault(_msg /*: string*/) /*: never*/ {
    throw new $gene_runtime_fault({ _msg });
  }

  function missing(path /*: any*/, i /*: number*/, found /*: string*/, detail = '') /*: never*/ {
    const _msg = detail || `Path ! guard failed at segment ${i + 1}: the value is ${found}`;
    throw new $gene_path_missing({ _msg, path, at: BigInt(i), found });
  }

  function label(v /*: any*/) {
    if (v == null) return 'Nil';
    if (Array.isArray(v)) return 'List';
    if ($gene_is_node(v)) return 'Node';
    if (isStream(v)) return 'Stream';
    if (isMap(v)) return 'Map';
    switch (typeof v) {
      case 'string': return 'Str';
      case 'symbol': return 'Sym';
      case 'number': return 'F64';
      case 'bigint': return 'Int';
      case 'boolean': return 'Bool';
      default: return v.constructor?.$gene_name ?? 'Value';
    }
  }

  function accepts(fn /*: any*/, count /*: number*/) {
    if (fn?.[Symbol.for('gene.callable_view')]) return true;
    if (typeof fn !== 'function' || isPath(fn)) return false;
    const shape = fn[Symbol.for('gene.callable_shape')];
    if (shape) return (shape.required ?? shape.positionals) <= count && count <= shape.positionals;
    return fn.length === count;
  }

  function invoke(fn /*: any*/, ...args /*: any[]*/) {
    return $gene_invoke_callable(fn, args) ?? null;
  }

  // Selectors that are also ordinary $path functions must retain their
  // identity across modules. Never interpret a user Map as a segment object.
  const markers = new Map();
  function $gene_path_marker(name /*: string*/) /*: any*/ {
    if (name === '?' || name === '!' || name === '*') return name;
    if (!['children', 'props', 'descendants'].includes(name)) fault(`Unknown Path marker: ${name}`);
    if (!markers.has(name)) {
      const fn = (v /*: any*/) => Array.from(select(name, v));
      Object.defineProperty(fn, segmentTag, { value: name });
      markers.set(name, fn);
    }
    return markers.get(name);
  }

  function $gene_path_splice(v /*: any*/) {
    if (!isText(v)) return v;
    const key = text(v);
    return kind(key) === 'key' ? key : $gene_path_tool('as_key', key);
  }

  const plural = new Set(['children', 'props', 'descendants', 'generator', 'list', 'range', 'regex']);
  const slots = new Set(['key', 'as_key', 'index', 'list', 'range', 'regex']);
  const readOnly = new Set(['children', 'props', 'descendants', 'predicate']);
  const guard = (k /*: string*/) => k === '?' || k === '!';

  function kind(seg /*: any*/) /*: string*/ {
    if (isText(seg)) {
      const s = text(seg);
      if (s === '*') return 'children';
      if (guard(s)) return s;
      if (s.startsWith('?.')) return 'optional';
      if (s.startsWith('.')) return 'message';
      return 'key';
    }
    if (typeof seg === 'bigint' || typeof seg === 'number') return 'index';
    if (seg?.[segmentTag]) return seg[segmentTag];
    if (isPath(seg)) return 'nested';
    if (Array.isArray(seg)) return 'list';
    if (seg instanceof RegExp) return 'regex';
    if (isRange(seg)) return 'range';
    if (seg?.[Symbol.for('gene.generator')]) return 'generator';
    if (typeof seg === 'function' || seg?.[Symbol.for('gene.callable_view')]) return 'call';
    fault(`Unsupported Path segment: ${label(seg)}`);
  }

  function validateList(parts /*: any[]*/, at /*: number*/) {
    let positions = false, names = false;
    for (const part of parts) {
      switch (kind(part)) {
        case 'index': case 'range': positions = true; break;
        case 'key': case 'as_key': case 'regex': names = true; break;
        default: fault(`Path segment ${at}: a List of segments holds Ints and Ranges, or names and Regexes`);
      }
    }
    if (positions && names) fault(`Path segment ${at}: a List of segments is all positions (Ints, Ranges) or all names (Strs, Regexes), not both`);
  }

  function plan(body /*: any[]*/) {
    const steps /*: any[]*/ = [];
    let singular = true, selector = true;
    function add(parts /*: any[]*/) {
      for (const seg of parts) {
        const k = kind(seg);
        if (k === 'nested') { add(seg.segments()); continue; }
        if (plural.has(k)) singular = false;
        if (!slots.has(k) && !guard(k)) selector = false;
        if (!singular && k === '!') fault('Path: ! cannot follow a plural segment');
        if (k === 'list') validateList(seg, steps.length + 1);
        if ((k === 'call' || k === 'generator') && !accepts(seg, 1)) {
          fault(`Path segment ${steps.length + 1} must accept one argument`);
        }
        steps.push({ k, seg });
      }
    }
    add(body);
    return { steps, singular, selector };
  }

  // Container views. A Node has two distinct sets of slots; a numeric-looking
  // name still denotes a prop. Typed records keep their body separately.
  function positions(v /*: any*/) /*: any*/ {
    if (Array.isArray(v) || ArrayBuffer.isView(v)) return v;
    if ($gene_is_node(v)) return v.body;
    if (isRecord(v)) return v.$gene_body;
    return null;
  }

  function* keys(v /*: any*/) /*: Generator<any>*/ {
    if (isHash(v)) {
      for (const [key] of v) yield key;
    } else if ($gene_is_node(v)) {
      yield* keys(v.props);
    } else if (isRecord(v)) {
      for (const key of Object.keys(v)) if (key !== '$gene_body' && v[key] !== undefined) yield key;
    } else if (isMap(v)) {
      yield* (v[order] ?? Object.keys(v));
    } else {
      fault(`${label(v)} has no keys, so a Regex segment cannot select from it; to match a string write ($path/match re)`);
    }
  }

  function read(v /*: any*/, key /*: any*/) /*: any*/ {
    if (v == null) return undefined;
    if (isHash(v)) return v.has(key) ? v.get(key) : undefined;
    if (typeof key === 'bigint') return $gene_get_raw(v, key);
    if ($gene_is_node(v)) return own(v.props, key) ? v.props[key] : undefined;
    if (Array.isArray(v) || ArrayBuffer.isView(v) || isRange(v) || isStream(v)) {
      fault(`${label(v)} has no fields, so '${key}' cannot be read through a path`);
    }
    if (isRecord(v) && key === '$gene_body') fault(`${label(v)} has no field '${key}'`);
    if (isMap(v) && !v[order]) {
      const field = hostKey(v, key);
      return own(v, field) ? v[field] : undefined;
    }
    return $gene_get_raw(v, key);
  }

  function props(v /*: any*/) {
    if (v == null) return [];
    if (!$gene_is_node(v) && !isRecord(v)) fault(`${label(v)} has no props for a path to select; props reads the props of a Node`);
    return Array.from(keys(v), key => read(v, key));
  }

  function pushChildren(stack /*: any[]*/, v /*: any*/) {
    const base = stack.length;
    if ($gene_is_node(v) || isRecord(v)) {
      for (const item of props(v)) stack.push(item);
    } else if (isMap(v) && !v[Symbol.for('gene.namespace')]) {
      for (const key of keys(v)) stack.push(read(v, key));
    }
    for (const item of positions(v) ?? []) stack.push(item);
    for (let i = base, j = stack.length - 1; i < j; i++, j--) [stack[i], stack[j]] = [stack[j], stack[i]];
  }

  function* select(name /*: string*/, v /*: any*/) /*: Generator<any>*/ {
    if (v == null) return;
    if (name === 'props') yield* props(v);
    else if (name === 'descendants') {
      const stack /*: any[]*/ = [];
      pushChildren(stack, v);
      while (stack.length) {
        const item = stack.pop();
        pushChildren(stack, item);
        yield item;
      }
    } else if (isStream(v)) yield* v;
    else {
      const children = positions(v);
      if (!children) fault(`${label(v)} has no children for a path to select; \`*\` reads the children of a Node, a List, or a Stream`);
      yield* children;
    }
  }

  // Resolve negatives before applying excluded/inclusive endpoints. Keep the
  // entire calculation wide, even when the container itself is small.
  function bounds(r /*: any*/, size = 0n) {
    const normalize = (i /*: bigint*/) => i < 0n ? size + i : i;
    const step = BigInt(r.step);
    const start = normalize(r.start) + (r.startExcluded ? step : 0n);
    const stop = normalize(r.stop) + (r.inclusive ? (step > 0n ? 1n : -1n) : 0n);
    return { start, stop, step };
  }

  function rangeSize(r /*: any*/) {
    const { start, stop, step } = bounds(r);
    const distance = step > 0n ? stop - start : start - stop;
    return distance <= 0n || step === 0n ? 0n : 1n + (distance - 1n) / (step > 0n ? step : -step);
  }

  function* slice(r /*: any*/, size /*: bigint*/) {
    const { start, stop, step } = bounds(r, size);
    if (step === 0n) return;
    const min = step > 0n ? 0n : -1n, max = size + min;
    const clip = (i /*: bigint*/) => i < min ? min : i > max ? max : i;
    const end = clip(stop);
    for (let i = clip(start); step > 0n ? i < end : i > end; i += step) yield i;
  }

  function* streamSlice(source /*: any*/, r /*: any*/) {
    const { start, stop, step } = bounds(r);
    if (r.start < 0n || r.stop < 0n || step <= 0n) {
      fault('a Range over a Stream reads forward: its bounds and step must not be negative');
    }
    if (start >= stop) return;
    let index = 0n;
    try {
      while (index < stop && source.has_next()) {
        const item = source.next(), i = index++;
        if (i >= start && (i - start) % step === 0n) yield item;
      }
    } finally {
      // On reaching stop the borrowed Stream remains usable, including when
      // first() returns on exactly the last item of the slice.
      if (index < stop) source.close();
    }
  }

  // A List opens alternatives in written order and deduplicates locations,
  // not values. Empty patterns and explicit out-of-bounds slots differ.
  function* targets(v /*: any*/, step /*: any*/) /*: Generator<any>*/ {
    const list = step.k === 'list';
    const seen = list ? new Set() : null;
    const size = positions(v)?.length;
    function* candidates() /*: Generator<any>*/ {
      for (const seg of list ? step.seg : [step.seg]) {
        const k = kind(seg);
        if (k === 'range' || k === 'index') {
          if (size == null) fault(`${label(v)} cannot be indexed through a path`);
          const n = BigInt(size);
          if (k === 'range') {
            for (const key of slice(seg, n)) yield { key };
          } else {
            const raw = typeof seg === 'number' && !Number.isInteger(seg) ? n : BigInt(seg);
            const key = raw < 0n ? n + raw : raw;
            yield key < 0n || key >= n ? { key: seg, miss: true } : { key };
          }
        } else if (k === 'regex') {
          const re = new RegExp(seg);
          for (const key of keys(v)) {
            re.lastIndex = 0;
            if (typeof key === 'string' && re.test(key)) yield { key };
          }
        } else {
          const key = k === 'as_key' ? seg.body[0] : text(seg);
          if (!isHash(v) && !isText(key)) fault(`a Path through $path/as_key needs a name here, got ${label(key)}`);
          yield { key: isHash(v) ? key : text(key) };
        }
      }
    }
    for (const target of candidates()) {
      const id = target.miss ? String(target.key) : target.key;
      if (seen?.has(id)) continue;
      seen?.add(id);
      yield target;
    }
  }

  function traversal(v /*: any*/) {
    const body = positions(v);
    const list = body != null || isStream(v) || isRange(v);
    const map = !!(isMap(v) || $gene_is_node(v) || isRecord(v));
    const entries /*: any[]*/ = [['list', list], ['map', map]];
    if (list) entries.push(['list_size', body ? BigInt(body.length) : isRange(v) ? rangeSize(v) : -1n]);
    if (map) entries.push(['map_size', BigInt(Array.from(keys(v)).length)]);
    return $gene_prop_map(entries);
  }

  function send(v /*: any*/, name /*: string*/) /*: any*/ {
    if (!name) fault('Path message segment requires a name');
    if (isRecord(v)) {
      const method = v[Symbol.for('gene.path.method.' + name)]?.();
      if (method) return method.call(v) ?? null;
    }
    const body = positions(v);
    switch (name) {
      case 'message': return $gene_any_message(v);
      case 'trim': if (typeof v === 'string') return v.trim(); break;
      case 'size': case 'empty?': {
        const n = typeof v === 'string' ? BigInt(v.length) : body ? BigInt(body.length) :
          isMap(v) ? BigInt(Array.from(keys(v)).length) :
          isRange(v) ? rangeSize(v) : v instanceof Set ? BigInt(v.size) : null;
        if (n != null) return name === 'size' ? n : n === 0n;
        break;
      }
      case 'map_size': case 'map_empty?': {
        const n = Array.from(keys(v)).length;
        return name === 'map_size' ? BigInt(n) : n === 0;
      }
      case 'head': return $gene_is_node(v) ? v.head : isRecord(v) ? v.constructor : null;
      case 'body': if ($gene_is_node(v) || isRecord(v)) return body.slice(); break;
      case 'props': if ($gene_is_node(v) || isRecord(v)) return $gene_prop_map(Array.from(keys(v), k => [k, read(v, k)])); break;
      case 'first': if (body) return body[0] ?? null; break;
      case 'last': if (body) return body[body.length - 1] ?? null; break;
      case 'nil?': return v == null;
      case 'to_str': return v == null ? 'nil' : typeof v === 'symbol' ? (Symbol.keyFor(v) ?? v.description ?? '') : String(v);
      case 'upper': if (typeof v === 'string') return v.toUpperCase(); break;
      case 'lower': if (typeof v === 'string') return v.toLowerCase(); break;
    }
    fault(`${label(v)} does not understand .${name}`);
  }

  function predicate(callback /*: any*/) {
    if (!accepts(callback, 1)) fault('a Predicate callback must be a function that accepts one argument');
    const node = new GeneNode(Symbol.for('Predicate'), { callback });
    return Object.defineProperty(node, segmentTag, { value: 'predicate' });
  }

  function test(p /*: any*/, v /*: any*/) {
    if (p?.[segmentTag] !== 'predicate') fault('expected a Predicate');
    const result = invoke(p.props.callback, v);
    if (typeof result !== 'boolean') fault(`a Predicate callback must answer a Bool, got ${label(result)}`);
    return result;
  }

  function match(re /*: RegExp*/, v /*: any*/) {
    if (typeof v !== 'string') fault(`$path/match expects a Str, got ${label(v)}`);
    const hit = new RegExp(re).exec(v);
    if (!hit) return undefined;
    const groups = Object.freeze(hit.slice(1).map(s => s ?? null));
    const named = $gene_prop_map(Object.entries(hit.groups ?? {}).map(([k, s]) => [k, s ?? null]));
    const bytes = new TextEncoder();
    const start = BigInt(bytes.encode(v.slice(0, hit.index)).length);
    const end = start + BigInt(bytes.encode(hit[0]).length);
    return new GeneNode(Symbol.for('Match'), { text: hit[0], groups, named, start, end }, [], true);
  }

  function $gene_path_tool(name /*: string*/, ...args /*: any[]*/) /*: any*/ {
    const [arg, value] = args;
    if (name === 'and') return predicate((v /*: any*/) => args.every(p => test(p, v)));
    if (name === 'or') return predicate((v /*: any*/) => args.some(p => test(p, v)));
    if (name === 'exists?') {
      if (args.length !== 2 || !isPath(arg)) fault('$path/exists? expects a Path and a value');
      return arg['has?'](value);
    }
    if (args.length !== 1) fault(`$path/${name} expects one argument`);
    switch (name) {
      case 'Predicate': return predicate(arg);
      case 'not': return predicate((v /*: any*/) => !test(arg, v));
      case 'head': return predicate((v /*: any*/) => $gene_is_node(v) ? v.head === arg : isRecord(v) && v.constructor === arg);
      case 'as_key': case 'match': {
        if (name === 'match' && !(arg instanceof RegExp)) fault('$path/match expects a Regex');
        const head = name === 'match' ? 'path_match' : 'selector_key';
        return Object.defineProperty(new GeneNode(Symbol.for(head), {}, [arg]), segmentTag, { value: name });
      }
      case 'traversal': return traversal(arg);
      case 'children': case 'props': case 'descendants': return $gene_path_marker(name)(arg);
      default: fault(`Unknown $path function: ${name}`);
    }
  }

  // A lookup through nil is a miss for reads and assertions, but a strict
  // parent walk reports that the container itself was nil.
  const nilParent = Symbol();

  // Each step yields zero or more branches. Only a lookup or match yields
  // undefined: a rejected guard simply ends its branch, even before a '!'.
  function* expand(path /*: any*/, step /*: any*/, i /*: number*/, v /*: any*/) /*: Generator<any>*/ {
    const { k, seg } = step;
    if (v == null && (k === 'key' || k === 'index' || k === 'as_key')) {
      yield nilParent;
      return;
    }
    switch (k) {
      case '?': if (v != null) yield v; return;
      case '!': if (v == null) missing(path, i, 'nil'); yield v; return;
      case 'predicate': if (test(seg, v)) yield v; return;
      case 'message': yield send(v, text(seg).slice(1)); return;
      case 'optional': if (v != null) yield send(v, text(seg).slice(2)); return;
      case 'call': yield invoke(seg, v); return;
      case 'generator': {
        const source = invoke(seg, v);
        if (isStream(source) || typeof source?.next === 'function') yield* source;
        else yield source;
        return;
      }
      case 'match': yield match(seg.body[0], v); return;
      case 'children': case 'props': case 'descendants': yield* select(k, v); return;
      case 'key': yield read(v, text(seg)); return;
      case 'as_key': {
        const key = seg.body[0];
        if (isHash(v)) { yield read(v, key); return; }
        if (isText(key)) { yield read(v, text(key)); return; }
        if (typeof key !== 'number' && typeof key !== 'bigint') { yield undefined; return; }
        step = { k: 'index', seg: key };
        break;
      }
      case 'range':
        if (v == null) return;
        if (isStream(v)) { yield* streamSlice(v, seg); return; }
    }
    if (v == null) { yield undefined; return; }
    for (const t of targets(v, step)) yield t.miss ? undefined : read(v, t.key);
  }

  // The same depth-first cursor drives first, all, has? and strict write
  // parents. Closing it unwinds any outstanding generator/Stream frames.
  function* walk(path /*: any*/, steps /*: any[]*/, root /*: any*/, end = steps.length, op = '') /*: Generator<any>*/ {
    const frames /*: any[]*/ = [[root ?? null].values()];
    try {
      while (frames.length) {
        const i = frames.length - 1;
        const { value, done } = frames[i].next();
        if (done) { frames.pop(); continue; }
        if (value === undefined || value === nilParent) {
          let j = i;
          while (j < end && !guard(steps[j].k)) j++;
          if (j < end && steps[j].k === '!') missing(path, j, 'missing');
          if (op && j === end) {
            if (value === nilParent) missing(path, i - 1, 'nil', `Path ${op}: the parent of segment ${i} is nil`);
            missing(path, i - 1, 'missing', `Path write: segment ${i} found nothing; the parent of a write must exist (guard it with ? to skip)`);
          }
        } else if (i === end) yield value;
        else frames.push(expand(path, steps[i], i, value));
      }
    } finally {
      while (frames.length) {
        try { frames.pop().return?.(); } catch (_) { /* preserve the primary result or failure */ }
      }
    }
  }

  // Deleting a position shifts its siblings. A record must still conform
  // after a removal; undo that slot (not previous writes) on failure.
  function remove(parent /*: any*/, key /*: any*/) {
    if (Object.isFrozen(parent)) fault(`cannot mutate immutable ${label(parent)}`);
    if (typeof key === 'bigint') {
      const body = positions(parent), index = Number(key);
      if (!Array.isArray(body) || Object.isFrozen(body)) fault('cannot delete from an immutable body');
      const [old] = body.splice(index, 1);
      if (isRecord(parent) && !parent.$gene_in_progress) {
        try { parent.$gene_validate(); } catch (error) { body.splice(index, 0, old); throw error; }
      }
      return old ?? null;
    }
    if ($gene_is_node(parent)) return $gene_delete(parent.props, key);
    if (isRecord(parent)) {
      if (key === '$gene_body') fault('cannot delete the body as a field');
      if (!own(parent, key)) return null;
      const old = $gene_delete(parent, key);
      if (!parent.$gene_in_progress) {
        try { parent.$gene_validate(); } catch (error) { parent[key] = old; throw error; }
      }
      return old;
    }
    if (isMap(parent) && !isHash(parent)) return $gene_delete(parent, parent[order] ? key : hostKey(parent, key));
    fault(`delete cannot remove a key from ${label(parent)} through a path`);
  }

  // Foreign JS objects use camelCase; branded Gene maps and node props
  // keep their exact names. Never follow an inherited host setter.
  function hostKey(parent /*: any*/, key /*: string*/) {
    if (own(parent, key)) return key;
    const camel = key.replace(/_([a-z])/g, (_, ch) => ch.toUpperCase());
    return own(parent, camel) ? camel : key;
  }

  function store(parent /*: any*/, key /*: any*/, value /*: any*/) {
    if (Object.isFrozen(parent)) fault(`cannot mutate immutable ${label(parent)}`);
    if (isHash(parent)) fault('cannot mutate an immutable Map');
    const node = $gene_is_node(parent);
    if (node) parent = typeof key === 'bigint' ? parent.body : parent.props;
    // Keep node props exact and avoid inherited JS setters on foreign objects.
    if (isMap(parent) && !parent[order]) {
      if (!node) key = hostKey(parent, key);
      if (Object.isFrozen(parent)) fault('cannot mutate an immutable Map');
      Object.defineProperty(parent, key, { value: value ?? null, writable: true, enumerable: true, configurable: true });
      return value ?? null;
    }
    if (key === '__proto__' && !parent[order] && !own(parent, key)) fault('cannot set an inherited prototype');
    return $gene_set(parent, key, value);
  }

  // Plain paths have no branches to resume. Preserve undefined until the
  // caller chooses a default: a stored null is a hit, not a missing slot.
  function $gene_path_step(parent /*: any*/, key /*: any*/) /*: any*/ {
    if (parent == null) return undefined;
    if (typeof key !== 'bigint') {
      if (typeof key !== 'string') fault(`Unsupported Path segment: ${label(key)}`);
      return read(parent, key);
    }
    const body = positions(parent);
    if (!body) fault(`${label(parent)} cannot be indexed through a path`);
    const at = key < 0n ? body.length + Number(key) : Number(key);
    return at < 0 || at >= body.length ? undefined : body[at] ?? null;
  }

  function $gene_path_set(root /*: any*/, parts /*: any[]*/, value /*: any*/, path /*: any*/ = null) /*: any*/ {
    let parent = root;
    const last = parts.length - 1;
    for (let i = 0; i <= last; i++) {
      // Build the diagnostic Path only on failure. Never repeat a lookup.
      if (parent == null) missing(path ?? $gene_path(parts.map($gene_path_splice)), i, 'nil',
        `Path set: the parent of segment ${i + 1} is nil`);
      const key = parts[i];
      if (typeof key !== 'bigint' && typeof key !== 'string') fault(`Unsupported Path segment: ${label(key)}`);
      const child = $gene_path_step(parent, key);
      if (i === last) {
        if (typeof key === 'bigint' && child === undefined) fault(`set index out of range: ${key}`);
        return store(parent, key, value);
      }
      if (child === undefined) missing(path ?? $gene_path(parts.map($gene_path_splice)), i, 'missing',
        `Path write: segment ${i + 1} found nothing; the parent of a write must exist (guard it with ? to skip)`);
      parent = child;
    }
  }

  function write(path /*: any*/, steps /*: any[]*/, singular /*: boolean*/, op /*: string*/, root /*: any*/, payload /*: any*/ = null) {
    if (!steps.length) fault(`${op} needs a non-empty Path`);
    if (!singular && op === 'delete') fault('Path/delete requires a singular Path; delete one location at a time');
    const computed = op === 'set_with' || op === 'update_with';
    let last = -1;
    for (const [i, { k, seg }] of steps.entries()) {
      if (readOnly.has(k)) fault('`*`, $path/children, $path/props, $path/descendants, and Predicates are read-only; write through a Range, a List of segments, or a Regex');
      if (slots.has(k)) last = i;
      if (op === 'create' && (k === 'regex' || (k === 'list' && seg.some((p /*: any*/) => p instanceof RegExp)))) {
        fault('create adds a named key, and a Regex names no key; use set to write the keys it matches');
      }
    }
    if (computed && !accepts(payload, 2)) fault(`${op} expects a callback that accepts two arguments: (fn [seg v] ...)`);
    if (last < 0 || steps.slice(last + 1).some(s => !guard(s.k))) fault('a write Path must end in a selector');

    const results /*: any[]*/ = [];
    for (const parent of walk(path, steps, root, last, op)) {
      if (parent == null) missing(path, last, 'nil', `Path ${op}: the parent of segment ${last + 1} is nil`);
      // Snapshot slots per parent, not the whole walk. A later failure does
      // not roll back earlier branches, even if they share the same parent.
      for (const { key, miss } of Array.from(targets(parent, steps[last]))) {
        const old = miss || (op === 'delete' && last + 1 === steps.length) ? undefined : read(parent, key);
        if (last + 1 < steps.length && old == null) {
          if (steps[last + 1].k === '!') missing(path, last + 1, old === undefined ? 'missing' : 'nil');
          continue;
        }
        if (op === 'delete') { results.push(miss ? null : remove(parent, key)); continue; }
        const index = typeof key === 'bigint' || miss;
        if (op === 'create') {
          if (index) fault('create needs a name; to add to a List use insert');
          if (old !== undefined) throw new $gene_path_exists({ _msg: `Path create: the key '${key}' already exists`, path, key });
        } else if (old === undefined) {
          if (op === 'update' || op === 'update_with') {
            const target = index ? `position ${key}` : `key '${key}'`;
            missing(path, last, 'missing', `Path ${op}: there is no ${target} to update; use set to create it`);
          }
          if (index) fault(`set index out of range: ${key}`);
        }
        const value = computed ? invoke(payload, key, old ?? null) : payload;
        results.push(store(parent, key, value));
      }
    }
    return singular ? results[0] ?? null : results;
  }

  function $gene_path(segments /*: any[]*/, fallback /*: any*/ = null, retiredStrict = false) /*: any*/ {
    const body = segments.slice();
    const { steps, singular, selector } = plan(body);
    const plain = body.length > 0 && body.every(part => typeof part === 'bigint' ||
      (isText(part) && kind(part) === 'key'));
    function first(root /*: any*/, absent /*: any*/) /*: any*/ {
      if (retiredStrict) fault('Path ^strict was retired; end the path with ! to require a value');
      if (plain) {
        let current = root;
        for (const key of body) {
          current = $gene_path_step(current, key);
          if (current === undefined) return absent;
        }
        return current;
      }
      for (const value of walk(path, steps, root)) return value;
      return absent;
    }
    const path /*: any*/ = $gene_path_value((root /*: any*/) => first(root, fallback));
    Object.assign(path, {
      first: path,
      all: (root /*: any*/) => new GeneStream(walk(path, steps, root)),
      'has?': (root /*: any*/) => first(root, undefined) !== undefined,
      'singular?': () => singular,
      'selector?': () => selector,
      segments: () => body.slice(),
      size: () => BigInt(body.length),
      last: () => body[body.length - 1] ?? null,
      parent: () => $gene_path(body.slice(0, -1), fallback),
      append: (...more /*: any[]*/) => $gene_path([...body, ...more], fallback),
      concat: (other /*: any*/) => {
        if (!isPath(other)) fault('Path/concat expects two Paths');
        return $gene_path(body.concat(other.segments()), fallback);
      },
      delete: (root /*: any*/) => write(path, steps, singular, 'delete', root)
    });
    for (const op of ['set', 'create', 'update', 'update_with', 'set_with']) {
      path[op] = plain && op === 'set'
        ? (root /*: any*/, value /*: any*/) => $gene_path_set(root, body, value, path)
        : (root /*: any*/, payload /*: any*/) => write(path, steps, singular, op, root, payload);
    }
    return path;
  }

  return { $gene_path, $gene_path_splice, $gene_path_tool, $gene_path_marker,
           $gene_path_step, $gene_path_set };
})();
