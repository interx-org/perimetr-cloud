// Run with: node --test test/office_keep_letters.mjs
// Verifies that page.html preserves keystrokes refused by ONLYOFFICE during
// co-editing paragraph lock round-trips after Enter (Word/Cell/Slide) as well
// as PDF form font loading.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import words from './office_words.mjs';
import vm from 'node:vm';

const html = readFileSync(new URL('../lib/perimetr_cloud/office/page.html', import.meta.url), 'utf8');
const scriptMatch = html.match(/<script nonce="@@nonce@@">([\s\S]*?)<\/script>/);
assert.ok(scriptMatch, 'inline script found in page.html');
const rawScript = scriptMatch[1];

function mountPage(config, iframeWindow) {
  const script = rawScript
    .replace('@@config@@', JSON.stringify(config))
    .replace('@@handover@@', '24000')
    .replace('@@words@@', () => words);

  const elements = new Map();
  const makeEl = () => ({
    textContent: '',
    hidden: false,
    disabled: false,
    href: 'https://127.0.0.1:8443/drive',
    style: {},
    dataset: {},
    addEventListener() {},
    focus() {}
  });
  for (const sel of ['#state', '#convert', '#closing', '#back']) elements.set(sel, makeEl());
  const iframeEl = { contentWindow: iframeWindow };
  elements.set('iframe', iframeEl);

  let docEditorOpts = null;
  const timers = new Set();
  const realSetTimeout = setTimeout;
  const realClearTimeout = clearTimeout;

  const sandbox = {
    performance: { now: () => performance.now() },
    AbortSignal,
    fetch: async () => ({ ok: true, text: async () => 'live', json: async () => ({}) }),
    location: { assign() {} },
    confirm: () => true,
    addEventListener() {},
    setInterval: () => 0,
    setTimeout: (fn, ms) => {
      const id = realSetTimeout(() => { timers.delete(id); fn(); }, ms);
      timers.add(id);
      return id;
    },
    clearTimeout: id => {
      timers.delete(id);
      realClearTimeout(id);
    },
    DocsAPI: {
      DocEditor: function (_id, opts) {
        docEditorOpts = opts;
        this.destroyEditor = () => {};
      }
    },
    document: {
      body: { dataset: {} },
      querySelector: sel => elements.get(sel) || makeEl()
    },
    window: null
  };
  sandbox.window = sandbox;
  vm.runInNewContext(script, sandbox);

  return {
    events: docEditorOpts.events,
    sandbox,
    cleanup() {
      for (const id of timers) realClearTimeout(id);
      timers.clear();
    }
  };
}

function makeWordIframe(lockMs = 95) {
  const listeners = { keydown: [], keyup: [], pointerdown: [], mousedown: [] };
  let paragraphs = ['Срок аренды: 11 месяцев.'];

  const Mc = {
    GYd: 0,
    HYd: 0
  };
  // Exact Closure-compiled shapes from ONLYOFFICE 10.0.0 sdkjs/word
  const McProto = {};
  McProto.kma = new Function('return 0===this.GYd?!1:!0');
  McProto.r6 = new Function('return 0===this.HYd?!1:!0');
  Object.setPrototypeOf(Mc, McProto);

  const editorProto = {
    S_b: 0,
    M7: new Function('return 0!==this.S_b'),
    RGd(_oldChars, _newChars) {
      return false;
    },
    GLb(codes) {
      // Just like ONLYOFFICE Word z.KY -> z.Jdb: refuses input returning false while Mc.kma() is true!
      if (this.protectedPlace || this.M7() || Mc.kma()) return false;
      const text = Array.isArray(codes)
        ? codes.map(c => String.fromCodePoint(c)).join('')
        : String(codes);
      paragraphs[paragraphs.length - 1] += text;
      return true;
    },
    isDocumentModified() {
      return false;
    },
    asc_Save() {}
  };
  const ed = Object.create(editorProto);

  const helperProto = {};
  helperProto.dla = new Function('k', 'if(this.sb.M7())return!1;return!0');
  helperProto.Qwi = new Function(
    'k',
    'p',
    'p&&0!==p.length?!0!==this.sb.RGd(p,k)&&this.sb.GLb(k):this.sb.GLb(k)'
  );
  helperProto.clear = function () {
    this.Text = '';
    this.domValue = '';
  };

  const helper = Object.create(helperProto);
  helper.sb = ed;
  helper.Text = '';
  helper.domValue = '';

  class FakeKeyboardEvent {
    constructor(type, init = {}) {
      this.type = type;
      this.key = init.key || '';
      this.code = init.code || '';
      this.keyCode = init.keyCode || 0;
      this.which = init.which || this.keyCode;
      this.shiftKey = !!init.shiftKey;
      this.ctrlKey = !!init.ctrlKey;
      this.altKey = !!init.altKey;
      this.metaKey = !!init.metaKey;
      this.defaultPrevented = false;
      this.stopped = false;
      this.target = target;
    }
    preventDefault() { this.defaultPrevented = true; }
    stopImmediatePropagation() { this.stopped = true; }
    stopPropagation() {}
  }

  const dispatch = ev => {
    const arr = listeners[ev.type] || [];
    for (const fn of arr) {
      fn(ev);
      if (ev.stopped) break;
    }
  };

  const target = {
    dispatchEvent: dispatch
  };

  const iframeWindow = {
    KeyboardEvent: FakeKeyboardEvent,
    editor: ed,
    Asc: { editor: ed },
    AscCommon: { Mc, ys: helper },
    document: { activeElement: target },
    addEventListener(type, fn) {
      if (!listeners[type]) listeners[type] = [];
      listeners[type].push(fn);
    }
  };

  // Register ONLYOFFICE's own keydown listener AFTER capture listeners registered on DocumentReady?
  // Wait: ONLYOFFICE registers its listeners BEFORE onDocumentReady fires!
  // Note: browser capture listeners on `window` (`w.addEventListener(..., true)`) ALWAYS run BEFORE
  // listeners on `#area_id` (`jJ.addEventListener('keydown', ...)`), even when registered later!
  // To model target vs window capture accurately, target.dispatchEvent runs window capture listeners
  // first and ONLYOFFICE's `#area_id` listener last!
  const onlyofficeAreaKeydown = ev => {
    if (ed.M7()) return;
    if (ev.keyCode === 13) {
      // ONLYOFFICE z.zvd: refuses Enter if Mc.kma() is true!
      if (!Mc.kma()) {
        paragraphs.push('');
        // Co-editing fast mode: Enter triggers background getLock on previous paragraph!
        Mc.GYd++;
        setTimeout(() => { Mc.GYd = Math.max(0, Mc.GYd - 1); }, lockMs);
      }
      helper.clear();
    }
  };

  // Wrap dispatch so window capture listeners run before `#area_id` target listener
  target.dispatchEvent = ev => {
    const arr = listeners[ev.type] || [];
    for (const fn of arr) {
      fn(ev);
      if (ev.stopped) return !ev.defaultPrevented;
    }
    if (ev.type === 'keydown') onlyofficeAreaKeydown(ev);
    return !ev.defaultPrevented;
  };

  const pressEnter = () => {
    const kd = new FakeKeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13 });
    target.dispatchEvent(kd);
    const ku = new FakeKeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13 });
    target.dispatchEvent(ku);
  };

  const typeChar = ch => {
    const code = ch.codePointAt(0);
    const kd = new FakeKeyboardEvent('keydown', { key: ch, code: 'KeyX', keyCode: code, which: code });
    target.dispatchEvent(kd);
    if (!kd.stopped) {
      helper.domValue += ch;
      // Simulate InputHelper.Odf diffing domValue vs helper.Text and calling Qwi -> sb.GLb
      const prev = [...helper.Text].map(c => c.codePointAt(0));
      const cur = [...helper.domValue].map(c => c.codePointAt(0));
      let w = 0;
      while (w < prev.length && w < cur.length && prev[w] === cur[w]) w++;
      const removed = prev.length > w ? prev.slice(w) : undefined;
      const added = cur.slice(w);
      helper.Qwi(added, removed);
      helper.Text = helper.domValue;
    }
    const ku = new FakeKeyboardEvent('keyup', { key: ch, code: 'KeyX', keyCode: code, which: code });
    target.dispatchEvent(ku);
  };

  // The editor moves the cursor on pointerdown already, before any mousedown.
  const click = ({ inDocument }) => {
    let reached = true;
    for (const type of ['pointerdown', 'mousedown']) {
      const ev = new FakeKeyboardEvent(type);
      ev.target = { closest: sel => (inDocument && sel === '#editor_sdk' ? {} : null) };
      for (const fn of listeners[type]) fn(ev);
      if (ev.stopped) reached = false;
      else if (inDocument) paragraphs.push('cursor moved');
    }
    return reached;
  };

  return { iframeWindow, paragraphs, click, pressEnter, typeChar, Mc, editor: ed };
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

test('Word co-editing preserves all characters typed immediately after Enter and consecutive fast Enters', async () => {
  const sim = makeWordIframe();
  const page = mountPage(
    {
      documentType: 'word',
      document: { title: 'Договор.docx', fileType: 'docx' },
      editorConfig: { mode: 'edit', coEditing: { mode: 'fast', change: false } }
    },
    sim.iframeWindow
  );

  try {
    page.events.onAppReady();
    page.events.onDocumentReady();

    for (const ch of ' [1-в конец]') { sim.typeChar(ch); await sleep(15); }
    sim.pressEnter();
    for (const ch of '[2-сразу]') { sim.typeChar(ch); await sleep(15); }
    // Consecutive Enter BEFORE the 95ms getLock from the previous Enter even finished!
    sim.pressEnter();
    for (const ch of '[3-подряд]') { sim.typeChar(ch); await sleep(15); }
    sim.pressEnter();
    for (const ch of '[4-подряд]') { sim.typeChar(ch); await sleep(15); }
    // Double Enter (empty paragraph) while lock is still in flight
    sim.pressEnter();
    sim.pressEnter();
    for (const ch of '[6-после пустой строки]') { sim.typeChar(ch); await sleep(15); }

    await sleep(600);

    assert.deepEqual(sim.paragraphs, [
      'Срок аренды: 11 месяцев. [1-в конец]',
      '[2-сразу]',
      '[3-подряд]',
      '[4-подряд]',
      '',
      '[6-после пустой строки]'
    ]);
  } finally {
    page.cleanup();
  }
});

// A busy server or a stream that stalls answers after seconds, and the person types on.
test('letters wait as long as the editor waits for the lock, and only then', async () => {
  const sim = makeWordIframe(4500);
  const page = mountPage(
    {
      documentType: 'word',
      document: { title: 'Договор.docx', fileType: 'docx' },
      editorConfig: { mode: 'edit', coEditing: { mode: 'fast', change: false } }
    },
    sim.iframeWindow
  );
  try {
    page.events.onAppReady();
    page.events.onDocumentReady();
    sim.pressEnter();
    for (const ch of 'целая строка') { sim.typeChar(ch); await sleep(15); }
    // An impatient click must not cost the letters either.
    await sleep(500);
    assert.equal(sim.click({ inDocument: true }), false);
    // A button or a warning of the editor stays usable, and the letters still wait.
    assert.equal(sim.click({ inDocument: false }), true);
    await sleep(4500);
    assert.deepEqual(sim.paragraphs, ['Срок аренды: 11 месяцев.', 'целая строка']);

    // Refused for another reason, for example in a protected place: not kept for later.
    sim.editor.protectedPlace = true;
    sim.typeChar('x');
    await sleep(3000);
    sim.editor.protectedPlace = false;
    await sleep(100);
    assert.equal(sim.paragraphs.at(-1), 'целая строка');
  } finally {
    page.cleanup();
  }
});

test('PDF form field font loading keeps refused letters, loads Open Sans, and drops held letters on mousedown', async () => {
  const listeners = {};
  let ready = false;
  let fontsLoaded = null;
  let fieldText = '';

  const proto = {
    GLb(codes) {
      if (!ready) return false;
      fieldText += codes.map(c => String.fromCodePoint(c)).join('');
      return true;
    },
    asc_loadFontsFromServer(fonts) {
      fontsLoaded = fonts;
    }
  };
  proto.asc_enterText = proto.GLb;
  const ed = Object.create(proto);
  const iframeWindow = {
    editor: ed,
    Asc: { editor: ed },
    AscCommon: {},
    addEventListener(type, fn) {
      (listeners[type] ||= []).push(fn);
    }
  };

  const page = mountPage(
    {
      documentType: 'pdf',
      document: { title: 'Анкета.pdf', fileType: 'pdf' },
      editorConfig: { mode: 'edit' }
    },
    iframeWindow
  );

  try {
    page.events.onAppReady();
    page.events.onDocumentReady();
    assert.deepEqual(Array.from(fontsLoaded || []), ['Open Sans']);

    ed.GLb([1040]); // 'А' refused while font loads
    ed.GLb([1041]); // 'Б' queued behind 'А'
    assert.equal(fieldText, '');

    await sleep(45);
    ready = true;
    await sleep(50);
    assert.equal(fieldText, 'АБ');

    // Mousedown while still locked drops held letters instead of leaking to another field
    ready = false;
    ed.GLb([1042]); // 'В' held
    for (const fn of listeners.mousedown || []) fn({});
    ready = true;
    await sleep(50);
    assert.equal(fieldText, 'АБ');
  } finally {
    page.cleanup();
  }
});

test('view mode leaves editor input untouched', () => {
  const sim = makeWordIframe();
  const orig = sim.iframeWindow.editor.GLb;
  const page = mountPage(
    {
      documentType: 'word',
      document: { title: 'Чтение.docx', fileType: 'docx' },
      editorConfig: { mode: 'view' }
    },
    sim.iframeWindow
  );
  try {
    page.events.onAppReady();
    page.events.onDocumentReady();
    assert.equal(sim.iframeWindow.editor.GLb, orig);
  } finally {
    page.cleanup();
  }
});
