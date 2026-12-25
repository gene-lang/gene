// Node validation harness for the Gene wasm host ABI v0 (archive/docs/workflows.md §A.4).
//
//   nimble wasm            # builds web/gene.js + web/gene.wasm
//   node tests/test_wasm.mjs   # runs this
//
// Demonstrates the whole boundary: alloc a source buffer, gene_eval, read the
// status + rendered result + captured print output back out of wasm memory,
// gene_result_free. No raw Gene value ever crosses to JS — only i32 handles and
// UTF-8 byte ranges.

import {readFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
import {resolve} from 'node:path';

const moduleUrl = process.env.GENE_WASM_MODULE
  ? pathToFileURL(resolve(process.env.GENE_WASM_MODULE))
  : new URL('../web/gene.js', import.meta.url);
const {default: GeneModule} = await import(moduleUrl.href);

const M = await GeneModule();

function geneEval(src) {
  const bytes = new TextEncoder().encode(src);
  const p = M._gene_alloc(bytes.length);
  if (bytes.length > 0 && p === 0) throw new Error("gene_alloc failed");
  if (bytes.length > 0) M.HEAPU8.set(bytes, p);
  const h = M._gene_eval(p, bytes.length);
  if (h === 0) throw new Error("gene_eval rejected input");
  M._gene_free(p);
  const readStr = (ptr, len) => len === 0 ? "" :
      new TextDecoder().decode(M.HEAPU8.subarray(ptr, ptr + len));
  const result = {
    status: M._gene_result_status(h),
    text:   readStr(M._gene_result_text_ptr(h), M._gene_result_text_len(h)),
    out:    readStr(M._gene_result_out_ptr(h),  M._gene_result_out_len(h)),
  };
  M._gene_result_free(h);
  return result;
}

// [source, expected status, expected text, expected captured output]
const cases = [
  ["", 0, "nil", ""],
  ["true", 0, "true", ""],
  ["false", 0, "false", ""],
  ["nil", 0, "nil", ""],
  ["(+ 1 2)", 0, "3", ""],
  ["(if true 1 2)", 0, "1", ""],
  ["(fn f [n] (macro m [] (+ n 1)) (m)) [(f 2) (f 9)]", 0, "[3 10]", ""],
  ["(fn f [] (macro spin [] (while true nil)) " +
   "(try (eval (quote (spin)) ^in (env ^policy {^timeout_ms 20})) " +
   "catch Error ($str/contains? $err/.message \"timeout\"))) (f)", 0, "true", ""],
  ["(macro computed [x] (let n (+ x 1)) `(+ %n %(* n 2))) (computed 2)",
   0, "9", ""],
  ["(macro add_one [value] `(do (let tmp 1) (+ tmp %value))) " +
   "(let tmp 100) [(add_one tmp) tmp]", 0, "[2 100]", ""],
  ["(fn helper [x] (* x 100)) (macro computed [x] (helper x)) " +
   "(macro emitted [x] `(helper %x)) " +
   "(fn caller [helper] [(computed 2) (emitted 2)]) " +
   "(caller (fn [x] (+ x 1)))", 0, "[200 3]", ""],
  ["(macro finish [] `(do (let value 9) (return value))) " +
   "(fn f [] (finish) 0) (f)", 0, "9", ""],
  ["(fn show! [expression] (eval expression ^in caller_env)) " +
   "(fn f [x] (show! (+ x 1))) (f 5)", 0, "6", ""],
  ["[true false nil]", 0, "[true false nil]", ""],
  ['($println "hi")', 0, "nil", "hi\n"],
  ['(let pending ([1 2] => $println)) (pending .close)', 0, "nil", ""],
  ['([1 2] -> $each $println)', 0, "nil", "1\n2\n"],
  ['(var factor 2) (let pending ([1 2] => * factor)) ' +
   '(set factor 10) (pending -> $into [])', 0, "[2 4]", ""],
  ['([1 2 3] => * 2 -> $take 2 => + 1 -> $into [])', 0, "[3 5]", ""],
  ['(type Box ^props {^n Int} (message value [] self/n)) ' +
   '([(Box ^n 2) (Box ^n 3)] => Self:value -> $into [])', 0, "[2 3]", ""],
  ['(let f : (Callable [Int Int] Int) +) (f 2 3)', 0, "5", ""],
  ['(var count 0) (fn next [] (set count (+ count 1)) count) ' +
   '(fn target [x : Int, ^n : Int = (next)] : Int (+ x n)) ' +
   '(let s ($runtime/signature target)) ' +
   '(let b ($runtime/bind_shape s [10] {})) ' +
   '(let args b/positional) (let named b/named) ' +
   '[count s/positional/0/type (target args ... named ...) (target args ... named ...)]',
   0, '[0 Int 11 12]', ''],
  ['(let checked : (Callable [Int Int] Int ^errors []) +) ' +
   '(let s ($runtime/signature checked)) ' +
   '(let b ($runtime/bind_shape s [2 3] {})) (let args b/positional) ' +
   '[s/origin s/result (checked args ...)]',
   0, '[checked_view Int 5]', ''],
  ['(var called 0) (fn annotation [] (set called 1) Int) ' +
   '(fn target [x : (annotation)] x) (let s ($runtime/signature target)) ' +
   '[called s/positional/0/type_known s/result_known]',
   0, '[0 false false]', ''],
  ['(protocol P (message copy [other : Self] : Self)) ' +
   '(type Parent ^props {}) (impl P for Parent (message copy [other : Self] : Self other)) ' +
   '(type Child : Parent ^props {}) ' +
   '(let declared ($runtime/signature P:copy)) ' +
   '(let selected ($runtime/signature P:copy (Child))) ' +
   '[declared/abstract_self declared/positional/1/type ' +
   '(same? selected/positional/1/type Parent) selected/receiver_included ' +
   '(same? selected/declaring_protocol P)]',
   0, '[true Self true true true]', ''],
  ['(var calls 0) (type Point ^props {^x Int} ' +
   '(ctor [x : Int] (set calls (+ calls 1)) (self .set_prop `x x))) ' +
   '(let direct ($runtime/signature Point)) (let ctor ($runtime/constructor_signature Point)) ' +
   '[calls direct/construction ctor/construction ctor/minimum_positional ' +
   '(same? ctor/result Point)]',
   0, '[0 data new 1 true]', ''],
  ['(let s ($runtime/signature /name)) ' +
   '[s/category s/minimum_positional s/result_known]',
   0, '[path 1 false]', ''],
  ['(type Box ^props {^n Int} (message value [] self/n)) ' +
   '(let f : (Callable [Box] Int) Self:value) (f (Box ^n 7))', 0, "7", ""],
  ['(let f : (Callable [Int] Int) (fn [x] "bad")) ' +
   '(try (f 1) false catch TypeFault true)', 0, "true", ""],
  ['(fn local_error [] (type Local : Error ^props {^code Int} (message message [] : Str ^errors [] ^^override $"code ${self/code}")) ' +
   '' +
   '(fail (Local ^code 7))) ' +
   '(let later (try (local_error) catch Error (fn [] $err/.message))) (later)',
   0, '"code 7"', ""],
  ['(let checked : (Callable [] Any ^errors []) ' +
   '(fn [] (fail (Error ^_msg "original")))) ' +
   '(fn outer [] ^errors [] (checked)) ' +
   '(try (outer) catch ContractViolation $err/cause/.message)',
   0, '"original"', ""],
  ['(fn checked [] ^errors [] ' +
   '(try (let n : Int "bad") catch TypeFault (let saved $err) (fail saved))) ' +
   '(try (checked) catch TypeFault true)', 0, "true", ""],
  ['(mod checked ^errors_mode strict) ' +
   '(fn add_one [n : Int] : Int ^errors [] (+ n 1)) (add_one 6)', 0, "7", ""],
  ['(let source ($to_stream [1 2])) (let bounded ($take source 0)) ' +
   '(bounded .close) (source .next)', 0, "1", ""],
  ['(type Rows ^props {} (message to_stream [] ($to_stream [1 2]))) ' +
   '((Rows) => + 1 -> $into [])', 0, "[2 3]", ""],
  ['(fn drop_first [x] (if (== x 1) (then nil) (else x))) ' +
   '([1 2] => drop_first -> $into [])', 0, "[nil 2]", ""],
  ['(fn drop_first [x] (if (== x 1) (then nil) (else x))) ' +
   '($into ($filter_map ($to_stream [1 2]) drop_first) [])', 0, "[2]", ""],
  ['($str/join ["a" "b"] "-")', 0, '"a-b"', ""],
  ['(fn ^^generator empty [] (return)) ((empty) .has_next)', 0, "false", ""],
  ['(let produce (fn ^^generator [] (yield 1) (yield 2))) ' +
   '((produce) -> $into [])', 0, "[1 2]", ""],
  ['(type Parent ^props {^n Int} ' +
   '(message ^^generator values [] : (Stream Int Never) (yield self/n))) ' +
   '(type Child : Parent ^props {}) (((Child ^n 7) .values) -> $into [])',
   0, "[7]", ""],
  ['(fn ^^generator bad [] : (Stream Int Never) ' +
   '(try (yield 1) ensure (fail (Error ^_msg "cleanup")))) ' +
   '(let s (bad)) (s .next) (try (s .close) false catch ContractViolation true)',
   0, "true", ""],
  ['(import $log/[new_logger log_debug]) ' +
   '(var logger (new_logger "app/wasm")) ' +
   '(var touched ($cell false)) ' +
   '(log_debug logger (do (touched .set true) "hidden")) ' +
   '(touched .get)', 0, "false", ""],
  ["($json/stringify {^a 1 ^b [true nil]})", 0, '"{\\"a\\":1,\\"b\\":[true,null]}"', ""],
  ["(foo-undefined)", 1, "undefined symbol: foo-undefined", ""],
  ["(((", 3,
    "unexpected EOF: unclosed '('\n" +
      "  while reading '(' opened at 1:3; expected ')'\n" +
      "  while reading '(' opened at 1:2; expected ')'\n" +
      "  while reading '(' opened at 1:1; expected ')'",
    ""],
];

if (process.env.GENE_WASM_VALUE_CASES === '1') {
  const fixtures = JSON.parse(readFileSync(
    new URL('./fixtures/value_operations.json', import.meta.url), 'utf8'));
  for (const fixture of fixtures.cases) {
    cases.push([fixture.source, fixture.status ?? 0,
                fixture.text ?? {contains: fixture.contains}, '']);
  }
  // The Gene artifact builder uses the same byte-native digest API.
  cases.push(['($crypto/sha256 ($binary/from_list [0 255 128 97]))', 0,
    '"79301df919df82d717f591339d85235fb8bb8683b2c74680306959327d4a4464"', '']);
}

let failed = 0;
for (const [src, wantStatus, wantText, wantOut] of cases) {
  const r = geneEval(src);
  const textMatches = typeof wantText === 'string' ? r.text === wantText :
    r.text.includes(wantText.contains);
  const ok = r.status === wantStatus && textMatches && r.out === wantOut;
  if (!ok) {
    failed++;
    console.error(`FAIL ${src}`);
    console.error(`  got   status=${r.status} text=${JSON.stringify(r.text)} out=${JSON.stringify(r.out)}`);
    console.error(`  want  status=${wantStatus} text=${JSON.stringify(wantText)} out=${JSON.stringify(wantOut)}`);
  } else {
    console.log(`ok   ${src}  ->  ${JSON.stringify(r.text)}${r.out ? "  out=" + JSON.stringify(r.out) : ""}`);
  }
}

const strictFailure = geneEval(
  '(mod checked ^errors_mode strict) (fn invalid [] ^errors [] (fail (Error ^_msg \"x\")))');
if (strictFailure.status === 0 || !strictFailure.text.includes('error checking:')) {
  failed++;
  console.error(`FAIL wasm strict error policy: ${JSON.stringify(strictFailure)}`);
} else {
  console.log('ok   wasm rejects an unchecked ordinary error under strict policy');
}

const logResult = geneEval(
  '(import $log/[new_logger]) ' +
  '(var logger (new_logger "app/wasm" ^payload {^token "secret"})) ' +
  '(logger .warn "host warning")');
if (logResult.status !== 0 || logResult.text !== "nil" ||
    !logResult.out.includes('^level "warn"') ||
    !logResult.out.includes('^logger "app/wasm"') ||
    !logResult.out.includes('^message "host warning"') ||
    !logResult.out.includes('[redacted]')) {
  failed++;
  console.error("FAIL wasm host logging sink");
  console.error(`  got ${JSON.stringify(logResult)}`);
} else {
  console.log("ok   wasm host logging sink captures redacted output");
}
console.log(failed === 0 ? `\nall ${cases.length} wasm ABI cases passed` : `\n${failed} FAILED`);
process.exit(failed === 0 ? 0 : 1);
