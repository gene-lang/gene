// Exercise the per-output view dispatch on the compiled browser client.
// A command result or reply is read by what it is: Gene source highlights,
// a document renders, JSON keeps its braces readable, and plain output stays
// plain. The detector itself is specified where it lives; this checks the
// rendering decision the user sees.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { installDom, dispatch, findAll, findByClass, findByTag } from './gene_editor_dom.mjs';

const { document } = installDom();
const load = name => import(pathToFileURL(join(process.argv[2], name + '.mjs')).href);
const { block_view } = await load('view');

const noop = () => {};
let nextId = 0;
const render = (block, expanded = false) => {
  const id = `block${++nextId}`;
  const target = document.createElement('article');
  target.appendChild(block_view({ id, role: 'assistant', ...block }, false, noop, expanded, noop));
  document.body.appendChild(target);
  return target;
};
const textOf = node => node.textContent;

// A Gene result is highlighted as Gene, not shown as grey text.
const gene = render({ phase: 'command', name: 'sh', status: 'done', text: '(fn twice [n] (* n 2))' }, true);
assert.ok(findByClass(gene, 'gene_code'), 'Gene command output was not highlighted');
assert.ok(findByClass(gene, 'gene_keyword'), 'Gene command output has no keyword token');
assert.match(textOf(gene), /Gene/);

// A document renders as a document.
const markdown = render({ phase: 'command', name: 'sh', status: 'done', text: '# Notes\n\n- one thing\n- another' });
const heading = findByTag(markdown, 'H1');
assert.ok(heading, 'Markdown command output did not render a heading');
assert.match(textOf(heading), /Notes/);
assert.equal(findByClass(markdown, 'gene_code'), null);

// Plain command output stays plain: nothing is guessed into a document.
const plain = render({ phase: 'command', name: 'sh', status: 'done', text: 'total 0\ndrwxr-xr-x  2 user staff 64 Jan  1 00:00 .' });
assert.equal(findByClass(plain, 'gene_code'), null);
assert.equal(findByTag(plain, 'H1'), null);

// JSON Lines is JSON-shaped: every line is an object, so it keeps JSON
// highlighting instead of becoming markdown prose.
const jsonLines = render({ phase: 'reply', final: true, durable: true, text: '{"a": 1}\n{"b": 2}\n{"c": 3}' });
assert.match(textOf(jsonLines), /JSON Lines · 3 rows/);
assert.equal(findByTag(jsonLines, 'H1'), null);
const jsonRows = findAll(jsonLines, node => node.tagName === 'DETAILS' && node.classList?.contains('json_row'));
assert.equal(jsonRows.length, 3, 'each JSON Lines row needs its own disclosure');
assert.ok(findByClass(jsonLines, 'gene_property'), 'JSON Lines lost JSON highlighting');

// A JSON reply is code, not one run-on markdown paragraph.
const json = render({ phase: 'reply', final: true, durable: true, text: '{"a": 1, "b": [1, 2]}' });
assert.match(textOf(json), /JSON/);
assert.equal(findByTag(json, 'H1'), null);

// A JSON result is highlighted, re-indented, and the raw text is one click
// away. The formatted view keeps key order and number spelling.
const compact = '{"a":1,"b":[1,2],"n":-0.50e2}';
const jsonCommand = render({ phase: 'command', name: 'sh', status: 'done', text: compact }, true);
const pres = findAll(jsonCommand, node => node.nodeType === 1 && node.tagName === 'PRE');
assert.equal(pres.length, 2, 'JSON output did not offer both views');
assert.match(pres[0].textContent, /\n  "a": 1,/);
assert.match(pres[0].textContent, /-0.50e2/); // number spelling preserved
assert.equal(pres[1].hidden, true, 'raw text was shown over the formatted view');
const toggle = findByClass(jsonCommand, 'json_toggle');
assert.ok(toggle, 'JSON output has no raw/formatted toggle');
dispatch(toggle, 'click');
assert.equal(pres[1].hidden, false, 'raw view did not open');
assert.equal(pres[0].hidden, true, 'formatted view did not close');
assert.equal(toggle.textContent, 'Formatted');
dispatch(toggle, 'click');
assert.equal(pres[0].hidden, false);
assert.equal(toggle.textContent, 'Raw');

// A truncated JSON value is highlighted but not re-indented: there is nothing
// to toggle, and the cut text must stay visible exactly as received.
const cut = render({ phase: 'command', name: 'sh', status: 'done', text: '{"a": 1, "b":' }, true);
assert.equal(findByClass(cut, 'json_toggle'), null);
assert.match(textOf(cut), /\{"a": 1, "b":/);

// A prose reply is still a document.
const reply = render({ phase: 'reply', final: true, durable: true, text: '## Done\n\n- one thing\n- another' });
const replyHeading = findByTag(reply, 'H2');
assert.ok(replyHeading, 'a document-shaped reply stopped rendering as markdown');
assert.match(textOf(replyHeading), /Done/);

// The chrome on a typed output: the kind label is a menu, Raw shows the
// original text, and Copy is always beside them. A choice re-renders only this
// output's body.
const markdownReply = render({ phase: 'command', name: 'sh', status: 'done', text: '## Done\n\n- one thing\n- another' });
const menu = findByClass(markdownReply, 'kind_menu');
assert.ok(menu, 'a typed output has no kind menu');
const options = findAll(menu, node => node.tagName === 'OPTION');
assert.equal(options.length, 5, 'the kind menu must offer Auto, JSON, Gene, Markdown and Text');
assert.equal(menu.value, 'auto');
assert.ok(textOf(options[0]).startsWith('Auto · Markdown'), 'Auto does not name the detected kind');
assert.ok(findByTag(markdownReply, 'H2'), 'the reply did not render as markdown first');

// Choosing Text re-renders the body as plain text.
menu.value = 'text';
dispatch(menu, 'change');
assert.equal(findByTag(markdownReply, 'H2'), null, 'choosing Text kept the markdown heading');
assert.match(textOf(markdownReply), /## Done/);

// Choosing Markdown brings the document back.
menu.value = 'markdown';
dispatch(menu, 'change');
assert.ok(findByTag(markdownReply, 'H2'), 'choosing Markdown did not restore the document');

// Raw swaps in the original text and back.
const rawButton = findByClass(markdownReply, 'output_raw');
assert.ok(rawButton, 'a typed output has no Raw button');
dispatch(rawButton, 'click');
assert.ok(findByClass(markdownReply, 'raw_output'), 'Raw did not show the original text');
assert.equal(findByTag(markdownReply, 'H2'), null);
assert.equal(rawButton.textContent, 'Rendered');
dispatch(rawButton, 'click');
assert.ok(findByTag(markdownReply, 'H2'), 'Raw did not return to the rendered view');
assert.equal(rawButton.textContent, 'Raw');

// Copy is on the chrome, whatever the view, and copies the original text
// rather than the formatted form.
const copies = [];
const copyTarget = document.createElement('article');
copyTarget.appendChild(block_view(
  { id: 'copy1', role: 'assistant', phase: 'command', name: 'sh', status: 'done', text: '{"a":1,"b":[1,2]}' },
  false, text => { copies.push(text); }, true, noop));
const copyButton = findAll(copyTarget, node => node.tagName === 'BUTTON' && node.classList?.contains('output_copy'))[0];
assert.ok(copyButton, 'a typed output has no Copy action');
dispatch(copyButton, 'click');
assert.deepEqual(copies, ['{"a":1,"b":[1,2]}'], 'Copy did not copy the original text');

// A Gene command's Auto label names the detected kind.
const geneCommand = render({ phase: 'command', name: 'sh', status: 'done', text: '(fn twice [n] (* n 2))' }, true);
const geneMenu = findByClass(geneCommand, 'kind_menu');
assert.ok(textOf(findAll(geneMenu, node => node.tagName === 'OPTION')[0]).startsWith('Auto · Gene'));

// Fenced blocks dispatch on their language, and an unlabeled fence body is
// classified as JSON or Gene before it is shown as plain code.
const jsonFence = render({ phase: 'reply', final: true, durable: true, text: 'Here it is:\n\n```json\n{"a": 1}\n```' });
assert.ok(findByClass(jsonFence, 'json_toggle'), 'a json fence did not render as JSON');
const unlabeledFence = render({ phase: 'reply', final: true, durable: true, text: '```\n{"a": 1}\n```' });
assert.ok(findByClass(unlabeledFence, 'json_toggle'), 'an unlabeled JSON fence was not detected');
const geneFence = render({ phase: 'reply', final: true, durable: true, text: '```gene\n(fn twice [n] (* n 2))\n```' });
assert.ok(findByClass(geneFence, 'gene_code'), 'a gene fence lost its highlighting');
const plainFence = render({ phase: 'reply', final: true, durable: true, text: '```\nplain words\n```' });
assert.equal(findByClass(plainFence, 'gene_code'), null);
assert.equal(findByClass(plainFence, 'json_toggle'), null);

// A request is a list of items, each typed by its origin or its text.
const requestText = [
  '[7.files] line 1: (append_prompt "files" x)',
  '["a.txt" "src"]',
  '[7.result] line 2: Outcome ^prompt',
  '# Plan',
  '- step one',
  '- step two',
  '[7.patch] applied: x +1 -1',
].join('\n');
const request = render({
  phase: 'turn/request', role: 'assistant', text: requestText,
  items: [
    { id: '7.files', header: '[7.files] line 1: (append_prompt "files" x)', origin: 'gene', text: '["a.txt" "src"]' },
    { id: '7.result', header: '[7.result] line 2: Outcome ^prompt', origin: 'text', text: '# Plan\n- step one\n- step two' },
    { id: '7.patch', header: '[7.patch]', origin: 'system', text: 'applied: x +1 -1', inline: true },
  ],
});
assert.match(textOf(request), /Request · 3 items · \d+ bytes/);
const itemHeaders = findAll(request, node => node.classList?.contains('request_item_header'));
assert.equal(itemHeaders.length, 3, 'request items lost their headers');
assert.match(textOf(itemHeaders[1]), /\[7\.result\]/);
assert.ok(findByClass(request, 'gene_code'), 'a Gene data item lost its highlighting');
assert.ok(findByTag(request, 'H1'), 'a markdown item did not render');
const itemCopies = findAll(request, node => node.classList?.contains('output_copy'));
assert.equal(itemCopies.length, 3, 'each request item needs a Copy action');
const wholeCopies = findAll(request, node => node.tagName === 'BUTTON' && node.textContent === 'Copy whole request');
assert.equal(wholeCopies.length, 1, 'a request needs a whole-request Copy action');

// A long item starts closed: its first line is the preview and the body only
// appears when the reader opens it.
const longBody = Array.from({ length: 30 }, (_, index) => `line ${index + 1}`).join('\n');
const longRequest = render({
  phase: 'turn/request', role: 'assistant', text: 'x',
  items: [
    { id: '7.long', header: '[7.long] line 1: output', origin: 'text', text: longBody },
    { id: '7.short', header: '[7.short]', origin: 'text', text: 'short body' },
  ],
});
const itemDetails = findAll(longRequest, node => node.tagName === 'DETAILS' && node.classList?.contains('request_item'));
assert.equal(itemDetails.length, 2);
assert.equal(itemDetails[0].hasAttribute('open'), false, 'a long item must start closed');
assert.equal(itemDetails[1].hasAttribute('open'), true, 'a short item must start open');
assert.ok(findByClass(longRequest, 'request_item_preview'), 'a closed long item needs a preview');
assert.equal(findAll(itemDetails[0], node => node.classList?.contains('output_view')).length, 0,
  'a closed long item built its typed body');
itemDetails[0].open = true;
// A real `toggle` event does not bubble; the shim bubbles everything, so stop
// it before the parent request's disclosure handler sees it.
dispatch(itemDetails[0], 'toggle', { cancelBubble: true });
assert.equal(findAll(itemDetails[0], node => node.classList?.contains('output_view')).length, 1,
  'opening a long item did not build its typed body');

// A stored request without the item index keeps the single-text fallback.
const legacyRequest = render({ phase: 'turn/request', role: 'assistant', text: 'plain request' });
assert.match(textOf(legacyRequest), /Request/);
assert.equal(findAll(legacyRequest, node => node.classList?.contains('request_item_header')).length, 0);

// A weak guess does not change how a reply reads: replies keep the markdown
// renderer by default, so a list still renders as a list.
const weak = render({ phase: 'reply', final: true, durable: true, text: '- one thing\n- another' });
assert.ok(findByTag(weak, 'UL'), 'a reply list stopped rendering as markdown');

// A command whose output merely detected as Gene carries `{kind: 'gene'}` with
// no path. There is no file to open, so the transcript must still render and
// offer no editor button; a page `/view` read carries a path and offers one.
const { Client, render_block } = await load('main');
const { EditorPanel } = await load('editor');
const { create_output } = await load('live_output');
const editorClient = Object.assign(Object.create(Client.prototype), {
  selected: 'session', services: {}, status: {}, expanded: [], generation: 0n,
  safe_ui: false, live_output: create_output(), editor: Object.assign(Object.create(EditorPanel.prototype), { available: true }),
});
const hasEditorButton = target => findAll(target, node => node.tagName === 'BUTTON' &&
  node.textContent === 'Open in Gene editor').length > 0;
const detectedTarget = document.createElement('div');
render_block(editorClient, detectedTarget, { id: 'session/c1', phase: 'command', role: 'assistant',
  name: 'run', command_id: 'c1', status: 'done', text: '(fn twice [n] (* n 2))', view: { kind: 'gene' } });
assert.match(detectedTarget.textContent, /fn twice/, 'a detected Gene result stopped rendering');
assert.equal(hasEditorButton(detectedTarget), false, 'a result with no path offered the editor');
const pageTarget = document.createElement('div');
render_block(editorClient, pageTarget, { id: 'session/c2', phase: 'command', role: 'assistant',
  name: 'view', status: 'done', text: '(fn twice [n] (* n 2))',
  view: { kind: 'gene', path: 'src/twice.gene', from: 1n, to: 1n } });
assert.equal(hasEditorButton(pageTarget), true, 'a /view page lost its editor button');

// Chrome (kind menu, Raw, Copy) appears where the text was typed away from its
// plain default, and an output carries one Copy, not two.
const chromeOf = node => findByClass(node, 'output_chrome');
const copyButtons = node => findAll(node, item => item.tagName === 'BUTTON' && item.textContent === 'Copy').length;
const proseReply = render({ phase: 'reply', final: true, durable: true, text: 'Done. The build passed.' });
assert.equal(chromeOf(proseReply), null, 'a plain markdown reply grew chrome');
assert.equal(chromeOf(weak), null, 'a markdown list reply grew chrome');
assert.equal(chromeOf(plain), null, 'a plain command result grew chrome');
const response = render({ phase: 'code', role: 'assistant', text: '(Outcome ^^done ^reply "ok")' }, true);
assert.equal(chromeOf(response), null, 'a model response grew chrome');
assert.equal(copyButtons(response), 1, 'a model response needs exactly one Copy');
assert.ok(chromeOf(json), 'a JSON reply lost its chrome');
assert.ok(chromeOf(gene), 'a Gene command result lost its chrome');
assert.equal(copyButtons(gene), 1, 'chrome and the Gene disclosure each offered Copy');
// A weak suspicion is offered through the menu instead of being rendered.
const suspected = render({ phase: 'command', name: 'sh', status: 'done', text: '[docs](https://example.com/docs)' });
assert.ok(chromeOf(suspected), 'a weakly suspected result offered no kind menu');
assert.equal(findByTag(suspected, 'A'), null, 'a weak guess was rendered without being asked');

// A fence labeled with another language is that language; only an unlabeled
// fence has its body classified.
const labeled = render({ phase: 'reply', final: true, durable: true, text: '```python\n{"a": 1}\n```' });
assert.equal(findByClass(labeled, 'gene_property'), null, 'a python fence was read as JSON');
assert.doesNotMatch(textOf(labeled), /JSON/);
const unlabeled = render({ phase: 'reply', final: true, durable: true, text: '```\n{"a": 1}\n```' });
assert.ok(findByClass(unlabeled, 'gene_property'), 'an unlabeled JSON fence lost its highlighting');

console.log('output view dispatch ok');
