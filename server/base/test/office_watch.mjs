// Run with: node --test test/office_watch.mjs
// The editor sometimes never comes to life. The page makes its scripts run in the order in
// which they are asked for, tells an editor that is dead from a slow line, and opens the
// document again a few times, always in a new window of the editor.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import words, { words as say } from './office_words.mjs';
import vm from 'node:vm';

const html = readFileSync(new URL('../lib/perimetr_cloud/office/page.html', import.meta.url), 'utf8');
const source = html.match(/<script nonce="@@nonce@@">([\s\S]*?)<\/script>/)[1];
const edit = { documentType: 'word', editorConfig: { mode: 'edit' } };

// `answer` is what the server says to /session-again. The clock moves only with `tick`.
function mount(answer = n => ({ config: { ...edit, n } }), config = edit) {
  const said = [], elements = new Map(), every = [], frames = [];
  const make = () => {
    const on = {};
    return { on, textContent: '', hidden: true, style: {}, dataset: {}, focus() {}, addEventListener(type, work) { on[type] = work; } };
  };
  for (const name of ['#state', '#convert', '#closing', '#back', '#again']) elements.set(name, make());
  elements.get('#back').href = '/drive?folder=x';
  const page = {
    AbortSignal, on: {}, clearTimeout() {}, setTimeout: () => 0,
    addEventListener(type, work) { page.on[type] = work; },
    setInterval: (work, ms) => every.push({ work, ms }),
    location: { assign: to => said.push('went ' + to) },
    performance: { now: () => 1 },
    fetch: async (path, options) => {
      said.push(path + (options?.keepalive ? ' at the end' : ''));
      if (path !== '/session-again') return { ok: true, text: async () => 'live' };
      const got = answer(said.filter(x => x === path).length);
      if (got === 'lost') throw new TypeError('no line');
      return { ok: !got.status, status: got.status || 200, json: async () => { if (got.status) throw new SyntaxError('text'); return got; } };
    },
    DocsAPI: { DocEditor: function (_, config) {
      const on = {}, frame = { config, on, resources: 0, nodes: [] };
      const w = { performance: { getEntriesByType: () => ({ length: frame.resources }) }, addEventListener(type, work) { on[type] = work; } };
      frame.w = vm.createContext(w);
      elements.set('iframe', { contentWindow: w });
      frames.push(frame);
      page.events = config.events;
      this.destroyEditor = () => said.push('destroyed');
    } },
    document: { body: { dataset: {} }, querySelector: name => elements.get(name) ?? null }
  };
  page.window = page;
  vm.runInNewContext(source.replace('@@config@@', JSON.stringify(config)).replace('@@handover@@', '24000').replace('@@words@@', () => words), page);
  const p = { said, page, frames, state: elements.get('#state'), button: elements.get('#again'), data: page.document.body.dataset };
  p.last = () => frames.at(-1);
  // As index.html and require.js do it.
  p.boot = (frame = p.last()) => {
    vm.runInContext('var require={waitSeconds:30,callback(){}};', frame.w);
    frame.loader = vm.runInContext('var cfg=require;var require;require=undefined;require=require||function(){};cfg', frame.w);
    return frame;
  };
  p.ask = frame => {
    const on = {}, node = { async: true, on, addEventListener(type, work) { on[type] = work; } };
    frame.loader.onNodeCreated?.(node, {}, 'x', '/x.js');
    frame.nodes.push(node);
    return node;
  };
  p.tick = async (n = 1) => {
    for (let i = 0; i < n; i++) {
      for (const { work, ms } of every) if (ms === 1000) work();
      for (let k = 0; k < 8; k++) await null;
    }
  };
  p.agains = () => said.filter(x => x === '/session-again').length;
  return p;
}

test('the scripts of the editor run in the order in which they are asked for', () => {
  const p = mount(), frame = p.boot();
  assert.equal(typeof vm.runInContext('require', frame.w), 'function');
  assert.equal(typeof frame.loader.callback, 'function');
  // The loader never gives up by itself: it would ask the person to wait and start anew.
  assert.equal(frame.loader.waitSeconds, 0);
  assert.equal(p.ask(frame).async, false);
});

test('a dead editor is opened again in a new window of its own', async () => {
  const p = mount(), frame = p.boot(), node = p.ask(frame);
  node.on.load();
  frame.on.error({ message: 'x is not a function' });
  await p.tick(3);
  assert.equal(p.agains(), 0);
  await p.tick(5);
  assert.equal(p.agains(), 1);
  assert.equal(p.frames.length, 2);
  assert.deepEqual(p.said.filter(x => x !== '/session-state'), ['/session-again', 'destroyed']);
  assert.equal(p.last().config.n, 1);
  assert.equal(p.state.textContent, say.opening);
  // The new one is watched from its own start, and the old one says nothing any more.
  p.ask(p.boot()).on.load();
  frame.on.error({});
  await p.tick(10);
  assert.equal(p.agains(), 1);
  p.page.events.onAppReady.call(null);
  p.page.events.onDocumentReady();
  assert.equal(p.data.ready, 'yes');
  await p.tick(200);
  assert.equal(p.agains(), 1);
  assert.equal(p.state.textContent, say.open);
});

test('a script that does not arrive at all is a reason, too', async () => {
  const p = mount(), frame = p.boot();
  p.ask(frame).on.error();
  await p.tick(6);
  assert.equal(p.agains(), 1);
});

test('without any error it takes longer, but the page does not wait for ever', async () => {
  const p = mount(), frame = p.boot();
  p.ask(frame).on.load();
  await p.tick(44);
  assert.equal(p.agains(), 0);
  await p.tick(3);
  assert.equal(p.agains(), 1);
});

test('a slow line and a large file are not dead', async () => {
  const p = mount(), frame = p.boot(), one = p.ask(frame);
  assert.notEqual(p.state.textContent, say.slow);
  await p.tick(25);
  // The person reads why, and the windows of the desktop clients show it.
  assert.equal(p.state.textContent, say.slow);
  assert.equal(p.data.ready, 'yes');
  await p.tick(600);
  assert.equal(p.agains(), 0);
  // They may open it again themselves.
  assert.equal(p.button.hidden, false);
  one.on.load();
  for (let i = 0; i < 20; i++) { frame.resources++; await p.tick(30); }
  assert.equal(p.agains(), 0);
  p.page.events.onAppReady.call(null);
  // The engine reads a large file, or asks for its password.
  await p.tick(900);
  assert.equal(p.agains(), 0);
  p.page.events.onDocumentReady();
  assert.equal(p.button.hidden, true);
  assert.equal(p.state.textContent, say.open);
});

test('an error after the editor is there does not open a large document again', async () => {
  const p = mount(), frame = p.boot();
  p.ask(frame).on.load();
  await p.tick(4);
  p.page.events.onAppReady.call(null);
  frame.on.error({ message: 'ResizeObserver loop' });
  // The engine still converts it.
  await p.tick(400);
  assert.equal(p.agains(), 0);
  // The person may still do that.
  assert.equal(p.button.hidden, false);
  p.button.on.click();
  await p.tick(1);
  assert.equal(p.agains(), 1);
});

test('nor does one from before, if the editor came to life all the same', async () => {
  const p = mount(), frame = p.boot();
  p.ask(frame).on.load();
  frame.on.error({});
  await p.tick(2);
  p.page.events.onAppReady.call(null);
  await p.tick(400);
  assert.equal(p.agains(), 0);
  p.page.events.onDocumentReady();
  assert.equal(p.button.hidden, true);
  assert.equal(p.state.textContent, say.open);
});

test('the number of tries is limited, then the person decides', async () => {
  const p = mount();
  for (let i = 0; i < 6; i++) {
    const frame = p.boot();
    p.ask(frame).on.error();
    await p.tick(20);
  }
  assert.equal(p.agains(), 2);
  assert.equal(p.frames.length, 3);
  assert.equal(p.state.textContent, say.failed);
  assert.equal(p.button.hidden, false);
  assert.equal(p.data.ready, 'yes');
  // An answer about the document does not hide it.
  p.button.on.click();
  await p.tick(1);
  assert.equal(p.agains(), 3);
  assert.equal(p.frames.length, 4);
  assert.equal(p.button.hidden, true);
});

test('if the server cannot open it again the page says so', async () => {
  for (const answer of ['lost', { status: 403 }, { note: 'Документ уже правят двое' }]) {
    const p = mount(() => answer);
    p.ask(p.boot()).on.error();
    await p.tick(20);
    assert.equal(p.agains(), 1);
    assert.equal(p.frames.length, 1);
    assert.equal(p.state.textContent, answer.note ?? say.failed);
    assert.equal(p.button.hidden, false);
    p.button.on.click();
    await p.tick(1);
    // Without a session only the folder can open it.
    assert.equal(p.said.includes('went /drive?folder=x'), answer.status === 403);
  }
});

test('whoever leaves before the document is there says goodbye', () => {
  const p = mount();
  p.page.on.pagehide({ persisted: false });
  assert.ok(p.said.includes('/session-close at the end'));
});

test('a question for the password is no dead editor', async () => {
  const p = mount(undefined, { ...edit, locked: true }), frame = p.boot();
  p.ask(frame).on.load();
  p.page.events.onAppReady.call(null);
  frame.on.error({});
  await p.tick(300);
  assert.equal(p.agains(), 0);
  assert.notEqual(p.state.textContent, say.slow);
});
