// Run with: node --test test/office_limit.mjs
// The space of a client is used up while they type: the page saves the last edits, and only
// then the open editor takes the right to edit away. It is not loaded a second time.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import words from './office_words.mjs';
import vm from 'node:vm';

const html = readFileSync(new URL('../lib/perimetr_cloud/office/page.html', import.meta.url), 'utf8');
const source = html.match(/<script nonce="@@nonce@@">([\s\S]*?)<\/script>/)[1];

// Everything runs a hundred times faster than on a clock.
function mount(t, answers) {
  let open = true;
  t.after(() => { open = false; });
  const said = [], elements = new Map();
  const make = () => ({ textContent: 'Сохраняем документ…', hidden: true, style: {}, dataset: {}, addEventListener() {}, focus() {} });
  for (const name of ['#state', '#convert', '#closing', '#back', '#again']) elements.set(name, make());
  const cover = elements.get('#closing'), state = elements.get('#state');
  const tips = { closeTip: name => said.push('closed: ' + name) };
  elements.set('iframe', { contentWindow: { addEventListener() {}, Common: { UI: { TooltipManager: tips } }, editor: { isDocumentModified: () => false, asc_Save() {} } } });
  const page = {
    AbortSignal, addEventListener() {}, setInterval: () => 0, clearTimeout, location: { assign() {} },
    performance: { now: () => performance.now() * 100 },
    setTimeout: (work, ms) => setTimeout(() => open && work(), ms / 100),
    fetch: async path => {
      said.push(cover.hidden ? path : path + ' covered');
      return { ok: true, text: async () => answers(path, said) };
    },
    DocsAPI: { DocEditor: function (_, { events }) {
      page.events = events;
      this.denyEditingRights = why => said.push(`${cover.hidden ? '' : 'covered '}denied: ${why}`);
      this.destroyEditor = () => said.push('destroyed');
    } },
    document: { body: { dataset: {} }, querySelector: name => elements.get(name) ?? null }
  };
  page.window = page;
  const config = { documentType: 'word', editorConfig: { mode: 'edit' } };
  vm.runInNewContext(source.replace('@@config@@', JSON.stringify(config)).replace('@@handover@@', '24000').replace('@@words@@', () => words), page);
  page.events.onDocumentReady();
  return { said, state, cover, page };
}
const wait = ms => new Promise(done => setTimeout(done, ms));

test('the last edits are saved, then the open editor only reads', async t => {
  let asked = 0;
  const p = mount(t, path => path === '/session-state' ? 'limit' : path === '/session-save' && ++asked < 3 ? 'saving' : 'saved');
  await wait(300);
  const lost = () => p.page.events.onInfo({ data: { connection: 'reconnecting' } });
  const denied = p.said.findIndex(x => x.includes('denied: '));
  assert.ok(denied > 0, p.said.join('\n'));
  assert.match(p.said[denied], /^covered denied: Только чтение\. Место для ваших файлов закончилось/);
  assert.equal(p.said.slice(0, denied).filter(x => x === '/session-save covered').length, 3);
  // The document can be opened again at once.
  assert.equal(p.said[denied - 1], '/session-close covered');
  // The page keeps its explanation and asks nothing more.
  assert.equal(p.said.length, denied + 1);
  assert.match(p.state.textContent, /^Только чтение\. Место для ваших файлов закончилось/);
  assert.equal(p.cover.hidden, true);
  p.page.events.onDocumentStateChange({ data: false });
  await wait(100);
  assert.equal(p.said.length, denied + 1);
  // The editor has left the engine on purpose, so it must not talk of a lost connection.
  lost();
  assert.equal(p.said.at(-1), 'closed: disconnect');
});

test('without a confirmed save nothing is taken away', async t => {
  const p = mount(t, path => path === '/session-state' ? 'limit' : 'pending');
  await wait(450);
  assert.ok(p.said.includes('/session-save covered'));
  assert.ok(!p.said.some(x => x.includes('denied')));
  // Here the connection is lost indeed.
  p.page.events.onInfo({ data: { connection: 'reconnecting' } });
  assert.ok(!p.said.some(x => x.includes('closed')));
  await wait(400);
  assert.ok(p.said.indexOf('/session-state') < p.said.lastIndexOf('/session-state'));
});
