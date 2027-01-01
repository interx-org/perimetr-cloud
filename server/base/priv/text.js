(() => {
  const root = document.getElementById('file'), area = document.getElementById('file-source');
  if (!area) return;
  const view = document.getElementById('file-preview'), state = document.getElementById('file-state');
  const problem = document.getElementById('file-problem');
  const {csrf, page, encoding} = root.dataset, write = 'write' in root.dataset;
  let {id, version} = root.dataset;

  // The field knows only \n and no byte order mark. Both are kept beside it, so that
  // everything the person does not touch is sent back byte by byte.
  const bytes = Uint8Array.from(atob(document.getElementById('file-data').textContent.trim()), c => c.charCodeAt(0));
  const decoded = new TextDecoder(encoding, {ignoreBOM: true}).decode(bytes);
  const mark = decoded.startsWith('\ufeff') ? '\ufeff' : '';
  const originEnds = decoded.match(/\r\n|\r|\n/g) || [];
  const usual = ['\r\n', '\n', '\r'].map(end => [originEnds.filter(e => e === end).length, end]).sort((a, b) => b[0] - a[0]);
  const common = usual[0][0] ? usual[0][1] : '\n';
  let ends = originEnds;
  area.value = decoded.slice(mark.length);
  const origin = area.value;
  let last = origin;

  const count = (text, from, to) => {
    let n = 0;
    for (let i = text.indexOf('\n', from); i >= 0 && i < to; i = text.indexOf('\n', i + 1)) n++;
    return n;
  };
  // How much two texts have in common at the start and at the end.
  function same(a, b) {
    const least = Math.min(a.length, b.length);
    let start = 0, tail = 0;
    while (start < least && a.charCodeAt(start) === b.charCodeAt(start)) start++;
    while (tail < least - start && a.charCodeAt(a.length - 1 - tail) === b.charCodeAt(b.length - 1 - tail)) tail++;
    return [start, tail];
  }
  // Only line ends inside of the changed part are new. They are like their neighbour.
  function follow() {
    const next = area.value;
    if (next === origin) ends = originEnds;
    else {
      const [start, tail] = same(last, next);
      const before = count(last, 0, start), gone = count(last, start, last.length - tail);
      const added = count(next, start, next.length - tail), end = ends[before - 1] || ends[before] || common;
      if (gone || added) ends = ends.slice(0, before).concat(Array(added).fill(end), ends.slice(before + gone));
    }
    last = next;
  }
  function text() {
    let i = 0;
    return mark + last.replace(/\n/g, () => ends[i++] ?? common);
  }

  let drawing, slow = 0;
  function draw() {
    if (!view) return;
    const started = performance.now(), {scrollTop} = view;
    view.replaceChildren(renderMarkdown(last));
    view.scrollTop = scrollTop;
    slow = performance.now() - started;
  }
  function show(name) {
    root.dataset.view = name;
    for (const tab of root.querySelectorAll('.file-tabs button')) tab.setAttribute('aria-pressed', String(tab.dataset.view === name));
  }
  for (const tab of root.querySelectorAll('.file-tabs button')) tab.addEventListener('click', () => show(tab.dataset.view));
  show(root.dataset.view);
  draw();
  document.body.dataset.ready = 'yes';
  if (!write) {
    window.perimetrClose = () => { document.body.dataset.close = 'saved'; };
    return;
  }

  // Three seconds after the last key, at the latest 30 after the first one. A page
  // makes no more than one version in 30 seconds, except when it is left.
  const QUIET = 3000, LATEST = 30000, SMALL = 60000;
  let edits = 0, saved = 0, first = 0, latest = 0, stored = -LATEST, failures = 0, retry = 0, lost = false, busy = null, note = '', pass = false, timer;
  const dirty = () => edits !== saved;
  function tell(kind, reason = '') {
    state.textContent = root.dataset[kind];
    state.dataset.kind = kind;
    problem.textContent = reason || note;
    problem.hidden = !problem.textContent;
  }
  function plan() {
    clearTimeout(timer);
    if (!dirty() || busy || lost) return;
    const due = failures ? retry : Math.max(Math.min(latest + QUIET, first + LATEST), stored + LATEST);
    timer = setTimeout(save, Math.max(0, due - performance.now()));
  }
  function save(leaving = false) {
    if (!dirty() || lost) return Promise.resolve();
    return busy ??= send(leaving).finally(() => { busy = null; plan(); });
  }
  async function send(leaving) {
    clearTimeout(timer);
    const mine = edits, sent = last, body = new TextEncoder().encode(text());
    if (!failures) tell('saving');
    let answer, status = 0;
    try {
      const response = await fetch(root.dataset.content, {
        method: 'POST', credentials: 'same-origin', redirect: 'error', body, keepalive: leaving && body.length <= SMALL,
        headers: {'Content-Type': 'application/octet-stream', 'X-CSRF-Token': csrf, 'File-Id': id, 'File-Version': version, 'File-Page': page}
      });
      status = response.status;
      answer = await response.json().catch(() => ({}));
    } catch { answer = {}; }
    if (status === 200 && answer.version) {
      saved = mine;
      failures = 0;
      first = stored = performance.now();
      version = String(answer.version);
      if (answer.copy) move(answer);
      if (answer.kept) return keep(sent);
      tell(dirty() ? 'unsaved' : 'saved');
      return;
    }
    failures++;
    lost = [403, 404, 413, 422].includes(status);
    retry = performance.now() + Math.min(30000, 2500 * 2 ** failures);
    tell('unsaved', [answer.error, lost ? root.dataset.lost : status ? '' : root.dataset.offline].filter(Boolean).join(' '));
  }
  // The text lies in a copy that this person does not see, and the file has another one now.
  // What was typed since it was sent is only here: it is marked, and the page asks.
  function keep(sent) {
    lost = area.readOnly = true;
    if (last === sent) saved = edits;
    note = dirty() ? root.dataset.rest : root.dataset.kept;
    tell(dirty() ? 'unsaved' : 'saved');
    if (!dirty()) return;
    const [start, tail] = same(sent, last);
    area.focus();
    area.setSelectionRange(start, last.length - tail);
  }
  // The person goes on in the copy that now holds their text.
  function move(copy) {
    id = copy.copy;
    note = root.dataset.copied.replace('%{name}', () => copy.name);
    document.getElementById('file-name').textContent = copy.name;
    const {open, download, history: versions} = root.dataset, link = document.getElementById('file-history');
    if (link) link.href = versions + id;
    document.getElementById('file-download').href = download + id;
    const back = document.querySelector('#language-form [name=return_to]');
    if (back) back.value = open + id;
    history.replaceState(history.state, '', open + id);
  }
  async function flush(limit) {
    const end = performance.now() + limit;
    while (dirty() && !lost && performance.now() < end) {
      await Promise.race([save(), new Promise(done => setTimeout(done, Math.max(0, end - performance.now())))]);
      if (dirty() && failures) await new Promise(done => setTimeout(done, 500));
    }
    return !dirty();
  }

  area.addEventListener('input', () => {
    follow();
    const now = performance.now();
    if (!dirty()) first = now;
    latest = now;
    edits++;
    if (!failures) tell('unsaved');
    plan();
    clearTimeout(drawing);
    drawing = setTimeout(draw, Math.max(200, 5 * slow));
  });
  document.addEventListener('visibilitychange', () => { if (document.hidden) save(true); });
  addEventListener('pagehide', () => { save(true); });
  // A small text leaves together with the page. Otherwise the browser asks first.
  addEventListener('beforeunload', event => {
    if (!dirty()) return;
    const alone = !busy && !failures && !lost && navigator.onLine;
    save(true);
    if (!alone || new TextEncoder().encode(last).length + ends.length + 3 > SMALL) event.preventDefault();
  });
  // Back from the browser's memory of pages, the version here may be an old one.
  addEventListener('pageshow', event => { if (event.persisted) location.reload(); });
  document.addEventListener('keydown', event => {
    if (event.code === 'KeyS' && (event.ctrlKey || event.metaKey) && !event.altKey) { event.preventDefault(); save(); }
  });
  document.addEventListener('click', async event => {
    const link = event.target.closest?.('a[href^="/"]');
    if (!link || link.closest('#file-preview') || !dirty() || pass || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    await flush(10000);
    if (link.hasAttribute('download')) { pass = true; link.click(); pass = false; }
    else location.assign(link.href);
  });
  // The windows of the desktop clients close a document this way.
  window.perimetrClose = async limit => {
    document.body.dataset.close = 'wait';
    document.body.dataset.close = await flush(limit) ? 'saved' : 'unsaved';
  };
  window.perimetrStay = () => { delete document.body.dataset.close; };
})();
