import gene/[web, vm, types]
import std/[json, os, osproc, sequtils, strutils, tempfiles, unittest]

proc jsExpected(value: Value): string =
  # Preserve Gene Int vs F64 and nil vs undefined in Node's strict comparisons.
  case value.kind
  of vkNil: "null"
  of vkBool: $value.boolVal
  of vkInt: value.intToString & "n"
  of vkString: $(%value.strVal)
  of vkList: "[" & value.listItems.mapIt(jsExpected(it)).join(", ") & "]"
  else: raise newException(ValueError, "unexpected VM result: " & $value.kind)

proc checkPaths(functions, assertions: string, vmCall = "") =
  let root = createTempDir("gene-web-paths-", "")
  defer: removeDir(root)
  let source = root / "paths.gene"
  writeFile(source, "(mod paths ^profile web)\n" & functions)
  discard buildWebModule(source, root / "out")
  var script = """
    import assert from 'node:assert/strict';
    import * as m from './paths.mjs';
  """
  if vmCall.len > 0:
    let oracle = root / "oracle.gene"
    writeFile(oracle, functions & "\n(var expected " & vmCall & ")\n")
    let app = newApplication(root)
    let module = app.loadFileModule(oracle)
    let expected = module.moduleRootNamespace.nsScope.lookup("expected")
    script.add "const vm = " & jsExpected(expected) & ";\n"
  let driver = root / "out" / "check.mjs"
  writeFile(driver, script & assertions)
  let ran = execCmdEx("node " & quoteShell(driver))
  if ran.exitCode != 0: raise newException(ValueError, ran.output)

proc rejectPath(expression, diagnostic: string) =
  let root = createTempDir("gene-web-invalid-path-", "")
  defer: removeDir(root)
  let source = root / "invalid_path.gene"
  writeFile(source, "(mod invalid_path ^profile web)\n" &
    "(fn rejected [data : Any] : Any " & expression & ")")
  var message = ""
  try:
    discard buildWebModule(source, root / "out")
  except WebProfileError as error:
    message = error.msg
  if diagnostic notin message:
    raise newException(ValueError, expression & ": expected " & diagnostic & ", got " & message)

suite "web paths: reads and guards":
  test "nested, negative and computed positions and names":
    checkPaths("""
      (fn lookup_rows [data : Any, index : Int, key : Str] : (List Any)
        [data/rows/0/name data/rows/-1/name data/rows/%index/%key
         (/rows/-1/name data) ((Path "rows" index key) data) data/rows/-3/name])
    """, """
      const data = {rows: [{name: 'Ada'}, {name: 'Grace'}]};
      assert.deepEqual(m.lookup_rows(data, -2n, 'name'), vm);
      assert.deepEqual(vm, ['Ada', 'Grace', 'Ada', 'Grace', 'Ada', null]);
    """, """(lookup_rows {^rows [{^name "Ada"} {^name "Grace"}]} -2 "name")""")

  test "spliced text stays a literal key even when it looks like path syntax":
    checkPaths("""
      (fn literal_key [data : Any, key : Str] : (List Any)
        (set data/%key 7)
        (let before [data/%key (/%key data) ((Path key) data)])
        (/%key .set data 8)
        [before data/%key (/%key .delete data) (/%key .has? data)])
    """, """
      for (const key of ['.size', '?.size', '.P:msg', '*', '?', '!']) {
        const data = {};
        assert.deepEqual(m.literal_key(data, key), vm, key);
        assert.deepEqual(data, {});
      }
      assert.deepEqual(vm, [[7n, 7n, 7n], 8n, 8n, false]);
    """, """(literal_key {} ".size")""")

  test "literal sends dispatch, including the callable /.size path":
    checkPaths("""
      (fn sizes [data : Any, key : Str] : (List Any)
        [data/%key data/.size (/.size data) data/rows/.size data/rows/.empty?])
    """, """
      assert.deepEqual(m.sizes({'.size': 9n, rows: [1n]}, '.size'), vm);
      assert.deepEqual(vm, [9n, 2n, 2n, 1n, false]);
    """, """(sizes {^".size" 9 ^rows [1]} ".size")""")

  test "wildcards skip misses, retain stored nil and stop at the first complete branch":
    checkPaths("""
      (fn query_rows [data : Any] : (List Any)
        (let p /rows/*/v)
        [data/rows/*/v (p .first data) (p .has? data) ($into (p .all data) [])
         data/rows/*/v/? ($into (/rows/*/v/? .all data) [])])
    """, """
      assert.deepEqual(m.query_rows({rows: [{}, {v: null}, {v: false}, {v: 3n}]}), vm);
      assert.deepEqual(vm, [null, null, true, [null, false, 3n], false, [false, 3n]]);
      assert.deepEqual(m.query_rows({rows: [{}]}), [null, null, false, [], null, []]);
    """, """(query_rows {^rows [{} {^v nil} {^v false} {^v 3}]})""")

  test "default applies to absence, not a stored nil":
    checkPaths("""
      (fn fallback [data : Any] : (List Any)
        (let p (Path "v" ^default "none"))
        [(p data) (p .first data) (/v .has? data)])
    """, """
      assert.deepEqual(m.fallback({}), ['none', 'none', false]);
      assert.deepEqual(m.fallback({v: null}), [null, null, true]);
      assert.deepEqual(m.fallback({v: false}), [false, false, true]);
    """)

  test "guards before a wildcard test the parent, not the result count":
    checkPaths("""
      (fn optional_row [data : Any] : Any data/rows/?/*/name)
      (fn required_row [data : Any] : Any data/rows/!/*/name)
    """, """
      for (const read of [m.optional_row, m.required_row]) {
        assert.equal(read({rows: [{}, {name: 'Ada'}]}), 'Ada');
        assert.equal(read({rows: []}), null);
      }
      for (const [data, found] of [[{}, 'missing'], [{rows: null}, 'nil']]) {
        assert.equal(m.optional_row(data), null);
        assert.throws(() => m.required_row(data), {name: 'PathMissing', at: 1n, found});
      }
    """)

  test "! cannot follow a plural segment, even across ?":
    rejectPath("data/rows/*/v/?/!", "plural")
    rejectPath("/rows/*/v/!", "plural")

  test "a dynamically plural segment also rejects a later !":
    checkPaths("""
      (fn guarded_pick [data : Any, pick : Any] : Any data/%pick/!)
    """, """
      assert.equal(m.guarded_pick(['ok'], 0n), 'ok');
      assert.throws(() => m.guarded_pick(['ok'], [0n]), /plural/);
    """)

  test "retired ^strict points to the guard instead of silently changing semantics":
    checkPaths("""
      (fn strict_path [] : Any
        (let p (Path "v" ^^strict))
        (try (p {^v 1}) catch Fault $err/.message))
    """, """
      assert.match(m.strict_path(), /\^strict was retired/);
    """)

suite "web paths: writes":
  test "create, update, set and delete distinguish absence from stored nil":
    checkPaths("""
      (fn edit_row [data : Any] : (List Any)
        (let p /row/v)
        (p .create data nil)
        (let present (p .has? data))
        (p .update data 2)
        (let updated data/row/v)
        (p .set data 3)
        [present updated (p .delete data) (p .has? data) (p .delete data)])
      (fn replace_row [data : Any] : Any (/row/v .update data 1))
      (fn add_row [data : Any] : Any (/row/v .create data 1))
    """, """
      const data = {row: {}};
      assert.deepEqual(m.edit_row(data), vm);
      assert.deepEqual(vm, [true, 2n, 3n, false, null]);
      assert.deepEqual(data, {row: {}});
      assert.throws(() => m.replace_row(data), {name: 'PathMissing'});
      assert.throws(() => m.add_row({row: {v: null}}), {name: 'PathExists'});
    """, "(edit_row {^row {}})")

  test "computed writes receive the key and old value and return the new value":
    checkPaths("""
      (fn pair_value [key : Str, old : Any] : (List Any) [key old])
      (fn computed [data : Any] : (List Any)
        (let p /v)
        (let initial (p .set_with data pair_value))
        (let next (p .update_with data pair_value))
        [initial next data/v])
      (fn require_value [data : Any] : Any (/v .update_with data pair_value))
    """, """
      const data = {};
      assert.throws(() => m.require_value(data), {name: 'PathMissing'});
      assert.deepEqual(m.computed(data), vm);
      assert.deepEqual(data.v, ['v', ['v', null]]);
    """, "(computed {})")

  test "missing writes report the full Path, failing position and reason":
    checkPaths("""
      (fn direct_write [data : Any] : Any (set data/rows/0/a/b 1))
      (fn dynamic_write [data : Any, index : Int] : Any (set data/rows/%index/a/b 1))
      (fn path_write [data : Any] : Any (/rows/0/a/b .set data 1))
      (fn optional_write [data : Any] : Any (set data/rows/0/?/a 1))
    """, """
      for (const write of [m.direct_write, d => m.dynamic_write(d, 0n), m.path_write]) {
        for (const [rows, at, found] of [[[], 1n, 'missing'], [[{}], 2n, 'missing'],
                                        [[null], 2n, 'nil'], [[{a: null}], 3n, 'nil']]) {
          assert.throws(() => write({rows}), e => {
            assert.equal(e.name, 'PathMissing');
            assert.deepEqual([e.at, e.found], [at, found]);
            assert.equal(e.path({rows: [{a: {b: 42n}}]}), 42n);
            return true;
          });
        }
      }
      const data = {rows: []};
      assert.equal(m.optional_write(data), null);
      assert.deepEqual(data.rows, []);
    """)

suite "web paths: plural selectors":
  test "relative ranges exclude the end by default and can include it or reverse":
    checkPaths("""
      (fn slices [xs : (List Int)] : (List Any)
        (let tail ($range 1 -1 ^^include_end))
        [xs/%tail ($into ((Path ($range 1 -1)) .all xs) [])
         ($into ((Path tail) .all xs) []) ($into ((Path ($range 3 0 -1)) .all xs) [])])
    """, """
      assert.deepEqual(m.slices([10n, 20n, 30n, 40n]), vm);
      assert.deepEqual(vm, [20n, [20n, 30n], [20n, 30n, 40n], [40n, 30n, 20n]]);
    """, "(slices [10 20 30 40])")

  test "regex keys and overlapping List alternatives deduplicate by location":
    checkPaths("""
      (fn select_keys [data : Any] : (List Any)
        (let tags #"^tag_")
        (let picks : (List Any) ["tag_b" tags "tag_a" "other"])
        [data/%tags ($into ((Path tags) .all data) []) ($into ((Path picks) .all data) [])])
    """, """
      assert.deepEqual(m.select_keys({tag_a: 1n, other: 1n, tag_b: 2n}), vm);
      assert.deepEqual(vm, [1n, [1n, 2n], [2n, 1n, 1n]]);
    """, "(select_keys {^tag_a 1 ^other 1 ^tag_b 2})")

  test "plural writes reach every selected child once":
    checkPaths("""
      (fn increment_key [key : Str, old : Int] : Int (+ old 1))
      (fn write_many [data : Any] : (List Any)
        (let span ($range 1 -1 ^^include_end))
        (set data/rows/%span/v 9)
        (let tags #"^tag_")
        (let picks : (List Any) ["tag_a" tags])
        (let changed ((Path picks) .update_with data increment_key))
        [($into (/rows/*/v .all data) []) changed data/tag_a data/tag_b])
    """, """
      const data = {rows: [{v: 0n}, {}, {}], tag_a: 1n, tag_b: 2n};
      assert.deepEqual(m.write_many(data), vm);
      assert.deepEqual(vm, [[0n, 9n, 9n], [2n, 3n], 2n, 3n]);
      assert.deepEqual(data.rows, [{v: 0n}, {v: 9n}, {v: 9n}]);
    """, "(write_many {^rows [{^v 0} {} {}] ^tag_a 1 ^tag_b 2})")

  test "plural delete faults before mutation even for one or zero hits":
    checkPaths("""
      (fn refuse_delete [data : Any] : (List Bool)
        [(try ((Path "xs" [0 1]) .delete data) false catch Fault true)
         (try ((Path "xs" ($range 0 0)) .delete data) false catch Fault true)
         (try ((Path #"^tag_") .delete data) false catch Fault true)])
    """, """
      const data = {xs: [1n, 2n], tag_a: 3n};
      assert.deepEqual(m.refuse_delete(data), [true, true, true]);
      assert.deepEqual(data, {xs: [1n, 2n], tag_a: 3n});
    """)

  test "Predicate filters without mapping and descendants walk depth first":
    checkPaths("""
      (fn positive [n : Int] : Bool (> n 0))
      (fn filtered [xs : (List Int)] : Any
        (let keep ($path/Predicate positive))
        ($into ((Path `* keep) .all xs) []))
      (fn below [data : Any] : Any ($into ((Path $path/descendants) .all data) []))
    """, """
      assert.deepEqual([m.filtered([-1n, 2n, 0n, 3n]), m.below({xs: [[1n], 2n]})], vm);
      assert.deepEqual(vm, [[2n, 3n], [[[1n], 2n], [1n], 1n, 2n]]);
    """, "[(filtered [-1 2 0 3]) (below {^xs [[1] 2]})]")

suite "web paths: composition and lazy traversal":
  test "held and literal messages, inferred Map and a mid-path send":
    checkPaths("""
      (type Box
        (message items [] : (List Int) [10 20])
        (message pick [] : (List Any)
          (let k Self:items)
          (let d {^a self ^xs [1 2]})
          [d/a/%k/0 (/a/%k/1 d) (/a/.items/0 d) d/a/.items/1 d/xs/.size]))
      (fn run [] : (List Any) ((Box) .pick))
    """, "assert.deepEqual(m.run(), vm);", "(run)")

  test "named generator fans out, bounded Stream ranges leave the remainder":
    checkPaths("""
      (fn ^^generator pairs [v : Int] : (Stream Int Never) (yield v) (yield (+ v 1)))
      (fn run [] : (List Any)
        (let s ($to_stream [1 2 3]))
        (let prefix ($into ((Path ($range 0 2)) .all s) []))
        [prefix ($into s []) ($into ((Path `* pairs) .all [1 3]) [])])
    """, "assert.deepEqual(m.run(), vm);", "(run)")

  test "imports, predicate combinators and aliased descendants":
    checkPaths("""
      (import $path/[Predicate not descendants])
      (fn run [] : Any
        (let positive (Predicate (fn [x : Int] : Bool (> x 0))))
        ($into ((Path `* (not positive)) .all [1 0 -1]) []))
      (fn walk [data : Any] : Any ($into ((Path descendants) .all data) []))
    """, """
      assert.deepEqual(m.run(), [0n, -1n]);
      const shared = {a: 1n};
      assert.deepEqual(m.walk([shared, shared]), [shared, 1n, shared, 1n]);
    """)

  test "a failed typed write does not change the field":
    checkPaths("""
      (type Box ^props {^v Int})
      (fn run [] : (List Any)
        (let box (Box ^v 2))
        [(try (/v .set box "bad") catch Fault 9) box/v])
    """, "assert.deepEqual(m.run(), vm);", "(run)")

  test "typed Path boundaries preserve methods, defaults and missing indices":
    checkPaths("""
      (fn pick [] : Path (Path "rows" -1 ^default 7))
      (fn use_path [p : Path, d : Any] : (List Any)
        [(p d) (p .has? d) (/rows/-1 .has? d)])
      (fn replace [p : Path, d : Any] : Any (p .set d 9))
      (fn direct [d : Any] : Any (set d/rows/-1 9))
    """, """
      const p = m.pick(), d = {rows: [null]};
      assert.deepEqual(m.use_path(p, d), [null, true, true]);
      assert.deepEqual(m.use_path(p, {rows: []}), [7n, false, false]);
      assert.equal(m.replace(p, d), 9n);
      assert.deepEqual(d.rows, [9n]);
      assert.equal(m.direct({rows: [1n]}), 9n);
      for (const set of [m.direct, d => m.replace(p, d)]) {
        assert.throws(() => set({rows: []}), {name: 'RuntimeFault'});
        assert.throws(() => set({rows: null}), {name: 'PathMissing', at: 1n, found: 'nil'});
      }
      assert.throws(() => m.use_path(() => 1n, d), {name: 'TypeFault'});
    """)

  test "Str-only PropMap keys and Path segments match the VM":
    checkPaths("""
      (fn run [] : (List Any)
        (let d {^a 1 ^b 2 ^"*" 9 ^".size" 8})
        (var keys : (List Str) [])
        (var matched : (List Bool) [])
        (map_for [k v] in d
          (keys .push k)
          (matched .push (== k "a")))
        (let hm : (Map Any Int) {{(quote a) : 10 "a" : 20}})
        (let sym (quote a))
        (let str_k "a")
        [keys
         matched
         d/%str_k
         ((Path "*") d)
         ((Path ".size") d)
         ((Path `.size) d)
         ((Path `?.size) nil)
         ($into ((Path `*) .all [1 2]) [])
         ((Path ($path/as_key (quote a))) hm)
         ((Path ($path/as_key "a")) hm)
         (try (do d/%sym "ok") catch Fault "path-sym-rejected")
         (try (do (Path sym) "ok") catch Fault "ctor-sym-rejected")
         (try (do (d .delete sym) "ok") catch Fault "delete-sym-rejected")])
    """, "assert.deepEqual(m.run(), vm);", "(run)")
