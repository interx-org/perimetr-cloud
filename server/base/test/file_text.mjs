// Run with node --test test/file_text.mjs. The page and the server stay in memory.
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const source = readFileSync(new URL('../priv/text.js', import.meta.url), 'utf8');
const words = Object.fromEntries('saved saving unsaved offline lost kept rest copied'.split(' ').map(word => [word, word]));

// A page with this text. `answer(text, n)` is what the server says to the n-th save.
function page(text, answer) {
  const element = (more = {}) => ({dataset: {}, listeners: {}, addEventListener(name, fn) { this.listeners[name] = fn; }, querySelectorAll: () => [], ...more});
  const area = element({value: '', readOnly: false, focus() { this.focused = true; }, setSelectionRange(from, to) { this.marked = this.value.slice(from, to); }});
  const root = element({dataset: {...words, id: 'f1', version: '1', write: '', csrf: 'c', page: 'p', encoding: 'utf-8', content: '/content', open: '/file?id=', download: '/download?id='}});
  const all = {file: root, 'file-source': area, 'file-state': element(), 'file-problem': element(), 'file-data': {textContent: Buffer.from(text).toString('base64')}, 'file-name': element(), 'file-download': element()};
  const sent = [], events = {}, here = element();
  vm.runInNewContext(source, {
    document: {...here, body: element(), hidden: false, getElementById: id => all[id] ?? null, querySelector: () => null, addEventListener() {}},
    window: {}, navigator: {onLine: true}, location: {}, history: {replaceState() {}}, atob, TextDecoder, TextEncoder, Uint8Array,
    addEventListener: (name, fn) => { events[name] = fn; },
    // The pauses of the page pass a hundred times faster.
    performance: {now: () => performance.now() * 100}, setTimeout: (fn, time) => setTimeout(fn, time / 100), clearTimeout,
    async fetch(_, {body, headers}) {
      const n = sent.push({text: Buffer.from(body).toString(), version: headers['File-Version']});
      const data = await answer(sent[n - 1].text, n);
      return {status: 200, json: async () => data};
    }
  });
  return {
    area, sent, state: all['file-state'].dataset, told: all['file-problem'],
    type(text) { area.value = text; area.listeners.input(); },
    // Whether the browser asks before it closes the page.
    asks() { let asked = false; events.beforeunload({preventDefault() { asked = true; }}); return asked; }
  };
}
async function until(check) {
  for (let i = 0; i < 400; i++) { if (check()) return; await new Promise(done => setTimeout(done, 5)); }
  assert.fail('did not happen in time');
}

test('only what was sent counts as saved', async () => {
  let arrive;
  const p = page('one', (_, n) => n === 1 ? new Promise(done => { arrive = done; }) : {version: n + 1});
  p.type('one two');
  await until(() => p.sent.length === 1);
  p.type('one two three');
  arrive({version: 2});
  await until(() => p.state.kind === 'unsaved');
  await until(() => p.state.kind === 'saved');
  assert.deepEqual(p.sent, [{text: 'one two', version: '1'}, {text: 'one two three', version: '2'}]);
  assert.equal(p.asks(), false);
});

test('a text that lies beside the file: the page is over, and nothing is lost', async () => {
  const p = page('one', () => ({version: 1, kept: true}));
  p.type('one two');
  await until(() => p.state.kind === 'saved');
  assert.deepEqual([p.told.textContent, p.area.readOnly, p.asks()], ['kept', true, false]);
});

test('what was typed while the text was on its way there is named, and the page asks', async () => {
  let arrive;
  const p = page('one\nend', () => new Promise(done => { arrive = done; }));
  p.type('one two\nend');
  await until(() => p.sent.length === 1);
  p.type('one two three\nend');
  arrive({version: 1, kept: true});
  await until(() => p.area.readOnly);
  assert.deepEqual([p.state.kind, p.told.textContent, p.told.hidden], ['unsaved', 'rest', false]);
  // The words that are only here are marked, so that they can be copied.
  assert.equal(p.area.marked, ' three');
  assert.equal(p.asks(), true);
  await new Promise(done => setTimeout(done, 400));
  assert.equal(p.sent.length, 1);
});
