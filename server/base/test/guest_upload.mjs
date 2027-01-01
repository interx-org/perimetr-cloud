// Run with node --test test/guest_upload.mjs. The page and the server stay in memory.
import test from 'node:test';
import assert from 'node:assert/strict';
import {createHash, webcrypto} from 'node:crypto';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const source = readFileSync(new URL('../priv/guest.js', import.meta.url), 'utf8');
const BLOCK = 1048576;
const words = Object.fromEntries('cancel cancelled changed check done lost other_name over progress refused rename resume retry retrying signed_out skip taken taken_folder waits wrong_name'
  .split(' ').map(word => [word, word === 'progress' ? '%{done}/%{all}' : word]));

// As much of an element as the script uses.
class Element {
  constructor(tag) { Object.assign(this, {tag, dataset: {}, children: [], listeners: {}, attributes: {}, hidden: false, textContent: '', value: ''}); }
  append(...all) { this.children.push(...all); }
  replaceChildren(...all) { this.children = all; }
  contains() { return false; }
  focus() {}
  scrollIntoView() {}
  reset() {}
  setAttribute(name, value) { this.attributes[name] = value; }
  addEventListener(name, fn) { this.listeners[name] = fn; }
  all() { return this.children.flatMap(child => [child, ...child.all()]); }
  querySelector(tag) { return this.all().find(child => child.tag === tag); }
  click() { return this.listeners.click?.(); }
}

const hash = (digest, bytes) => createHash('sha256').update(digest).update(bytes).digest();

// Keeps what was sent like the server. `trouble(step, query)` may break a request or refuse it.
function server(trouble = () => null) {
  const uploads = {}, files = {}, log = [];
  let count = 0;
  const answer = (data, status = 200) => ({ok: status === 200, status, json: async () => data});
  return {
    uploads, files, log,
    async fetch(address, {body, signal}) {
      const [path, text] = address.split('?'), step = path.replace('/upload', ''), query = Object.fromEntries(new URLSearchParams(text));
      log.push([step, query]);
      const before = await trouble(step, query, 'before', signal);
      if (before) return before === 'lost' ? Promise.reject(new TypeError('network')) : answer(before, 422);
      const place = query.file ?? query.name;
      let result;
      if (step === '') {
        const old = Object.values(uploads).find(u => u.place === place && u.size === +query.size && !query.fresh);
        if (files[place] && !query.file) return answer({reason: 'already_exists', taken: {id: 'f1', kind: 'file', version: files[place].version}}, 422);
        const u = old || {id: 'u' + ++count, place, size: +query.size, data: Buffer.alloc(0), digest: Buffer.alloc(0)};
        uploads[u.id] = u;
        result = {id: u.id, offset: u.data.length, digest: u.digest.toString('hex'), block: BLOCK};
      } else if (step === '/chunk') {
        const u = uploads[query.id], part = Buffer.from(await body.arrayBuffer());
        if (u.data.length !== +query.offset) return answer({reason: 'conflict'}, 422);
        u.data = Buffer.concat([u.data, part]);
        u.digest = hash(u.digest, part);
        result = {offset: u.data.length};
      } else if (step === '/finish') {
        const u = uploads[query.id];
        if (u) { assert.equal(u.data.length, u.size); files[place] = {data: u.data, version: (+query.version || 0) + 1}; delete uploads[query.id]; }
        result = {id: 'f1', version: files[place].version};
      } else { delete uploads[query.id]; result = {}; }
      return await trouble(step, query, 'after', signal) === 'lost' ? Promise.reject(new TypeError('network')) : answer(result);
    }
  };
}

function page(net) {
  const root = new Element('section'), rows = new Element('ul'), form = new Element('form'), input = new Element('input');
  const state = new Element('p'), show = new Element('a'), button = new Element('button');
  root.dataset = {words: JSON.stringify(words), folder: 'folder'};
  root.append(rows);
  form.append(input);
  button.dataset = {file: 'f1', version: '3', name: 'old.bin'};
  const fields = [], left = [], events = {};
  const document = {
    activeElement: null,
    getElementById: id => ({uploads: root, upload: form, 'uploads-state': state, 'uploads-show': show})[id],
    querySelectorAll: () => [button],
    createElement(tag) { const e = new Element(tag); if (tag === 'input') fields.push(e); return e; }
  };
  const location = {href: 'https://site.test/?folder=folder&after=x', assign: url => left.push(url)};
  vm.runInNewContext(source, {
    document, location, fetch: net.fetch, URL, URLSearchParams, AbortController, Uint8Array, crypto: webcrypto, window: {crypto: webcrypto},
    history: {replaceState() {}}, addEventListener: (name, fn) => { events[name] = fn; }, removeEventListener() {},
    setTimeout: (fn, time) => setTimeout(fn, time / 100), clearTimeout
  });
  return {
    rows, state, left, button, field: fields[0],
    choose(...files) { input.files = files; form.listeners.submit({preventDefault() {}}); },
    // The choices of one file by the word on them.
    choice: (n, word) => rows.children[n].children[1].all().find(e => e.textContent === word),
    text: n => rows.children[n].children[0].children[2].textContent,
    kind: n => rows.children[n].dataset.kind,
    // Whether the browser asks before it closes the page.
    asks() { let asked = false; events.beforeunload({preventDefault() { asked = true; }}); return asked; }
  };
}

const file = (name, size, byte = 7) => Object.assign(new Blob([Buffer.alloc(size, byte)]), {name});
async function until(check) {
  for (let i = 0; i < 400; i++) { if (check()) return; await new Promise(done => setTimeout(done, 5)); }
  assert.fail('did not happen in time');
}

test('several files go up, not more than three at once, and then the folder is shown', async () => {
  let now = 0, most = 0;
  const net = server(async (step, _, when) => {
    if (step !== '/chunk') return;
    if (when === 'before') { most = Math.max(most, ++now); await new Promise(done => setTimeout(done, 5)); } else now--;
  });
  const p = page(net);
  p.choose(...[1, 2, 3, 4, 5].map(n => file(n + '.bin', BLOCK + n)), file('empty', 0));
  await until(() => p.left.length);
  assert.equal(most, 3);
  assert.deepEqual(Object.keys(net.files).sort(), ['1.bin', '2.bin', '3.bin', '4.bin', '5.bin', 'empty']);
  assert.equal(net.files['5.bin'].data.length, BLOCK + 5);
  assert.deepEqual(p.left, ['/?folder=folder&uploaded=6']);
  assert.equal(p.state.textContent, '6/6');
});

test('a lost connection is no failure: every byte arrives once', async () => {
  // Each request is lost once on the way there or, when it has worked, on the way back.
  const seen = new Set();
  const net = server((step, query, when) => {
    const key = [step, query.offset, when].join();
    return seen.has(key) ? null : seen.add(key) && 'lost';
  });
  const p = page(net);
  p.choose(file('big.bin', 2 * BLOCK + 3));
  await until(() => p.left.length);
  assert.equal(net.files['big.bin'].version, 1);
  assert.equal(net.files['big.bin'].data.length, 2 * BLOCK + 3);
});

test('a file chosen again after the page was closed goes on, another one begins anew', async () => {
  for (const [byte, begun] of [[7, 1], [8, 2]]) {
    const net = server(), part = Buffer.alloc(BLOCK, 7);
    net.uploads.old = {id: 'old', place: 'big.bin', size: BLOCK + 3, data: part, digest: hash(Buffer.alloc(0), part)};
    const p = page(net);
    p.choose(file('big.bin', BLOCK + 3, byte));
    await until(() => p.left.length);
    assert.equal(net.log.filter(([step]) => step === '').length, begun);
    assert.ok(net.files['big.bin'].data.equals(Buffer.alloc(BLOCK + 3, byte)));
  }
});

test('without a connection it stops in the end, and the person goes on with it', async () => {
  let gone = true;
  const net = server((step, _, when) => gone && step === '/chunk' && when === 'before' ? 'lost' : null);
  const p = page(net);
  p.choose(file('a.bin', 3));
  await until(() => p.kind(0) === 'asks');
  assert.equal(p.text(0), 'lost');
  assert.deepEqual(p.left, []);
  gone = false;
  p.choice(0, 'resume').click();
  await until(() => p.left.length);
  assert.equal(net.files['a.bin'].data.length, 3);
});

test('a name that is taken is a question: a new version, another name or nothing', async () => {
  for (const answer of ['over', 'rename', 'skip']) {
    const net = server(), p = page(net);
    net.files['a (2).txt'] = {data: Buffer.from('old'), version: 4};
    p.choose(file('a (2).txt', 5));
    await until(() => p.kind(0) === 'asks');
    assert.equal(p.text(0), 'taken');
    assert.equal(net.files['a (2).txt'].data.toString(), 'old');
    if (answer === 'rename') {
      const form = p.rows.children[0].children[1].querySelector('form'), input = form.querySelector('input');
      assert.equal(input.value, 'a (3).txt');
      form.listeners.submit({preventDefault() {}});
    } else p.choice(0, answer).click();
    // What was sent for the first place has been cancelled, if there was something.
    assert.deepEqual(net.uploads, {});
    if (answer === 'skip') await until(() => p.kind(0) === 'skipped');
    else await until(() => p.left.length);
    if (answer === 'over') assert.deepEqual([net.files.f1.version, net.files.f1.data.length], [5, 5]);
    if (answer === 'rename') assert.equal(net.files['a (3).txt'].data.length, 5);
    assert.equal(net.files['a (2).txt'].data.toString(), 'old');
  }
});

test('the page asks before it is left with a file on its way, and only then', async () => {
  let hold = true;
  const net = server((step, query, when) => {
    if (step === '/chunk' && when === 'before' && query.id === 'u1' && hold) return new Promise(done => { hold = done; });
  });
  const p = page(net);
  assert.equal(p.asks(), false);
  p.choose(...['1', '2', '3', '4'].map(name => file(name, 3)));
  await until(() => p.kind(0) === 'runs' && typeof hold === 'function');
  assert.equal(p.asks(), true);
  // A question to the person is open work as well: nothing of it is a file yet.
  net.files.taken = {data: Buffer.from('old'), version: 1};
  p.choose(file('taken', 3));
  await until(() => p.kind(4) === 'asks');
  for (const n of [1, 2, 3]) await until(() => p.kind(n) === 'done');
  assert.equal(p.asks(), true);
  const go = hold;
  hold = false;
  go();
  await until(() => p.kind(0) === 'done');
  assert.equal(p.asks(), true);
  p.choice(4, 'skip').click();
  await until(() => p.left.length);
  // The page goes on to the folder by itself.
  assert.equal(p.asks(), false);

  const only = page(server());
  only.choose(file('1', 3));
  only.choice(0, 'cancel').click();
  assert.equal(only.asks(), false);
});

test('what is cancelled leaves nothing, and the next one takes its place', async () => {
  let hold = true;
  const net = server((step, _, when, signal) => {
    if (step === '/chunk' && when === 'before' && hold) return new Promise((_, stop) => signal.addEventListener('abort', () => stop(new Error('aborted'))));
  });
  const p = page(net);
  p.choose(...['1', '2', '3', '4'].map(name => file(name, 3)));
  await until(() => Object.keys(net.uploads).length === 3);
  assert.equal(p.text(3), 'waits');
  hold = false;
  for (const n of [0, 1, 2]) p.choice(n, 'cancel').click();
  await until(() => p.left.length);
  assert.deepEqual(Object.keys(net.files), ['4']);
  assert.deepEqual(net.uploads, {});
  assert.deepEqual([0, 1, 2, 3].map(p.kind), ['skipped', 'skipped', 'skipped', 'done']);
});

test('before another place the old upload is cancelled, and a lost cancel stops nothing', async () => {
  for (const answer of ['over', 'rename']) {
    for (const cut of [false, true]) {
      // Somebody takes the name while the file is on its way.
      const net = server((step, query, when) => {
        if (when !== 'before') return;
        if (step === '/finish' && query.name === 'a.txt') return {reason: 'already_exists', taken: {id: 'f1', kind: 'file', version: 4}};
        if (step === '/cancel' && cut) return 'lost';
      });
      const p = page(net);
      p.choose(file('a.txt', 5));
      await until(() => p.kind(0) === 'asks');
      const [old] = Object.keys(net.uploads);
      if (answer === 'rename') p.rows.children[0].children[1].querySelector('form').listeners.submit({preventDefault() {}});
      else p.choice(0, 'over').click();
      await until(() => p.left.length);
      const steps = net.log.map(([step]) => step).slice(3);
      assert.deepEqual(steps, ['/cancel', '', '/chunk', '/finish']);
      const [, cancelled] = net.log[3];
      assert.deepEqual([cancelled.id, cancelled.name, cancelled.size], [old, 'a.txt', '5']);
      assert.deepEqual(Object.keys(net.uploads), cut ? [old] : []);
      if (answer === 'over') assert.equal(net.files.f1.version, 5);
      else assert.equal(net.files['a (2).txt'].data.length, 5);
    }
  }
});

test('a cancel that hangs holds the new upload for a moment only', async () => {
  const net = server((step, query, when) => {
    if (step === '/finish' && query.name) return {reason: 'already_exists', taken: {id: 'f1', kind: 'file', version: 4}};
    if (step === '/cancel' && when === 'before') return new Promise(() => {});
  });
  const p = page(net);
  p.choose(file('a.txt', 5));
  await until(() => p.kind(0) === 'asks');
  p.choice(0, 'over').click();
  await until(() => p.left.length);
  assert.equal(net.files.f1.version, 5);
});

test('whoever cancels a file that is there already learns the truth', async () => {
  for (const [lost, kind] of [['after', 'done'], ['before', 'skipped']]) {
    // The last request has made the file or has never come, its answer stays away.
    let hold = true;
    const net = server((step, _, when, signal) => {
      if (step === '/finish' && when === lost && hold) return new Promise((_, stop) => signal.addEventListener('abort', () => stop(new Error('aborted'))));
      if (step === '/cancel' && when === 'before' && !Object.keys(net.uploads).length) return {reason: 'not_found'};
    });
    const p = page(net);
    p.choose(file('a.txt', 5));
    await until(() => net.log.some(([step]) => step === '/finish'));
    await new Promise(done => setTimeout(done, 20));
    hold = false;
    p.choice(0, 'cancel').click();
    await until(() => p.kind(0) === kind);
    assert.equal(p.text(0), kind === 'done' ? 'done' : 'cancelled');
    assert.equal(!!net.files['a.txt'], kind === 'done');
    assert.deepEqual(net.uploads, {});
  }
});

test('a refused cancel does not mean that the file is there', async () => {
  // The last request has never come, and meanwhile the server has dropped the upload itself.
  let hold = true;
  const net = server((step, _, when, signal) => {
    if (when !== 'before') return;
    if (step === '/finish' && hold) return new Promise((_, stop) => signal.addEventListener('abort', () => stop(new Error('aborted'))));
    if (['/cancel', '/finish'].includes(step)) return {reason: 'not_found'};
  });
  const p = page(net);
  p.choose(file('a.txt', 5));
  await until(() => net.log.some(([step]) => step === '/finish'));
  hold = false;
  p.choice(0, 'cancel').click();
  await until(() => ['done', 'skipped'].includes(p.kind(0)));
  assert.deepEqual([p.kind(0), p.text(0)], ['skipped', 'cancelled']);
  assert.deepEqual(net.log.map(([step]) => step).slice(-2), ['/cancel', '/finish']);
  assert.deepEqual(net.files, {});
});

test('without a connection nobody is told that the last step was cancelled', async () => {
  let gone = false;
  const net = server((step, _, when) => {
    if (step === '/finish' && when === 'after' && !gone) { gone = true; return 'lost'; }
    if (gone === true && when === 'before') return 'lost';
  });
  const p = page(net);
  p.choose(file('a.txt', 5));
  await until(() => gone);
  p.choice(0, 'cancel').click();
  await until(() => p.kind(0) === 'asks');
  assert.equal(p.text(0), 'lost');
  gone = 'over';
  p.choice(0, 'resume').click();
  await until(() => p.left.length);
  assert.equal(net.files['a.txt'].data.length, 5);
});

test('a new version of a listed file, which somebody else has changed meanwhile', async () => {
  let changed = true;
  const net = server((step, query) => step === '' && changed && query.version === '3' && {reason: 'conflict', taken: {id: 'f1', kind: 'file', version: 9}});
  const p = page(net);
  p.button.click();
  p.field.files = [file('new.bin', 4)];
  p.field.listeners.change();
  await until(() => p.kind(0) === 'asks');
  assert.equal(p.text(0), 'changed');
  p.choice(0, 'over').click();
  await until(() => p.left.length);
  assert.equal(net.files.f1.version, 10);
  // The part of a long folder that was open stays open.
  assert.deepEqual(p.left, ['/?folder=folder&after=x&uploaded=1']);
});
