(() => {
  const root = document.getElementById('file'), picture = document.getElementById('file-picture');
  if (!picture) return;
  const canvas = document.getElementById('file-canvas'), frame = document.getElementById('file-frame');
  const stage = document.getElementById('file-stage'), sheet = document.getElementById('file-sheet');
  const state = document.getElementById('file-state'), problem = document.getElementById('file-problem');
  const {csrf, page, type} = root.dataset, write = 'write' in root.dataset;
  const tool = name => root.querySelector(`[data-tool=${name}]`), group = name => root.querySelector('.file-' + name);
  let {id, version} = root.dataset, scale = 0, busy = false, note = '', kept = false;
  // The edit: quarter turns to the right, then the part that stays, as fractions of
  // the turned picture. Nothing is computed twice from an already reduced picture.
  const WHOLE = {x: 0, y: 0, w: 1, h: 1};
  let turns = 0, part = WHOLE, cut = null;

  const changed = () => turns !== 0 || part !== WHOLE;
  // The browser has already turned the picture as its EXIF data says.
  const turned = () => turns % 2 ? [picture.naturalHeight, picture.naturalWidth] : [picture.naturalWidth, picture.naturalHeight];
  function area() {
    const [w, h] = turned();
    const x = Math.round(part.x * w), y = Math.round(part.y * h);
    return {x, y, w: Math.max(1, Math.round((part.x + part.w) * w) - x), h: Math.max(1, Math.round((part.y + part.h) * h) - y)};
  }
  function tell(kind, reason = '') {
    state.textContent = kind ? root.dataset[kind] : '';
    state.dataset.kind = kind;
    problem.textContent = reason || note;
    problem.hidden = !problem.textContent;
  }

  function paint(target, most) {
    const {x, y, w, h} = area(), [tw, th] = turned(), k = Math.min(1, most / Math.max(w, h));
    target.width = Math.max(1, Math.round(w * k));
    target.height = Math.max(1, Math.round(h * k));
    const context = target.getContext('2d');
    if (!context) return false;
    context.imageSmoothingQuality = 'high';
    context.scale(target.width / w, target.height / h);
    context.translate(tw / 2 - x, th / 2 - y);
    context.rotate(turns * Math.PI / 2);
    context.drawImage(picture, -picture.naturalWidth / 2, -picture.naturalHeight / 2);
    return true;
  }
  const fitting = () => {
    const {w, h} = area();
    // With the scroll bars, which a fitting picture does not have.
    return Math.min(1, (stage.offsetWidth - 4) / w, (stage.offsetHeight - 4) / h);
  };
  function layout() {
    const {w, h} = area(), k = scale || fitting(), shown = changed() ? canvas : picture;
    shown.style.width = Math.max(1, w * k) + 'px';
    shown.style.height = Math.max(1, h * k) + 'px';
  }
  function draw() {
    const edited = changed();
    if (edited && !paint(canvas, 3000)) return tell('unsaved', root.dataset.failed);
    canvas.hidden = !edited;
    picture.hidden = edited;
    if (write) {
      group('pending').hidden = !edited || !!cut;
      group('edit').hidden = !!cut;
      group('crop').hidden = !cut;
    }
    frame.hidden = !cut;
    if (edited) tell('unsaved');
    layout();
  }
  // Keeps the middle of the visible part where it is.
  function zoom(to) {
    const before = [stage.scrollWidth, stage.scrollHeight], x = stage.scrollLeft + stage.clientWidth / 2, y = stage.scrollTop + stage.clientHeight / 2;
    scale = to && Math.min(8, Math.max(Math.min(fitting(), .05), to));
    layout();
    stage.scrollLeft = x * stage.scrollWidth / before[0] - stage.clientWidth / 2;
    stage.scrollTop = y * stage.scrollHeight / before[1] - stage.clientHeight / 2;
  }

  function rotate(by) {
    // The part turns together with the picture.
    if (part !== WHOLE) part = by > 0 ? {x: 1 - part.y - part.h, y: part.x, w: part.h, h: part.w} : {x: part.y, y: 1 - part.x - part.w, w: part.h, h: part.w};
    turns = (turns + by + 4) % 4;
    if (!changed()) tell('');
    draw();
  }

  // The frame in fractions of what is shown.
  function place() {
    for (const [name, value] of Object.entries({left: cut.x, top: cut.y, width: cut.w, height: cut.h})) frame.style[name] = value * 100 + '%';
  }
  function reshape(corner, start, dx, dy) {
    const {w, h} = area(), least = [Math.min(1, 16 / w), Math.min(1, 16 / h)];
    const clamp = (value, low, high) => Math.min(high, Math.max(low, value));
    let {x, y, w: cw, h: ch} = start;
    if (!corner) { x = clamp(x + dx, 0, 1 - cw); y = clamp(y + dy, 0, 1 - ch); }
    else {
      const right = x + cw, bottom = y + ch;
      if (corner.includes('w')) { x = clamp(x + dx, 0, right - least[0]); cw = right - x; } else cw = clamp(cw + dx, least[0], 1 - x);
      if (corner.includes('n')) { y = clamp(y + dy, 0, bottom - least[1]); ch = bottom - y; } else ch = clamp(ch + dy, least[1], 1 - y);
    }
    cut = {x, y, w: cw, h: ch};
    place();
  }
  // The whole picture stays in sight, not only the frame.
  function focus() {
    frame.focus({preventScroll: true});
    stage.scrollIntoView({block: 'nearest'});
  }
  frame.addEventListener('pointerdown', event => {
    if (!cut || event.button) return;
    event.preventDefault();
    focus();
    const corner = event.target.dataset.corner, start = cut, box = sheet.getBoundingClientRect(), {clientX, clientY} = event;
    const move = e => reshape(corner, start, (e.clientX - clientX) / box.width, (e.clientY - clientY) / box.height);
    const end = () => { frame.removeEventListener('pointermove', move); };
    frame.setPointerCapture(event.pointerId);
    frame.addEventListener('pointermove', move);
    frame.addEventListener('lostpointercapture', end, {once: true});
  });

  const actions = {
    in: () => zoom((scale || fitting()) * 1.25),
    out: () => zoom((scale || fitting()) / 1.25),
    fit: () => zoom(0),
    left: () => rotate(-1),
    right: () => rotate(1),
    crop() { cut = {x: .1, y: .1, w: .8, h: .8}; scale = 0; place(); draw(); focus(); },
    apply() {
      const whole = cut.x < 1e-6 && cut.y < 1e-6 && cut.w > 1 - 1e-6 && cut.h > 1 - 1e-6;
      if (!whole) part = {x: part.x + cut.x * part.w, y: part.y + cut.y * part.h, w: cut.w * part.w, h: cut.h * part.h};
      cut = null;
      draw();
    },
    cancel() { cut = null; draw(); },
    revert() { turns = 0; part = WHOLE; cut = null; scale = 0; tell(''); draw(); },
    save
  };
  for (const button of root.querySelectorAll('[data-tool]')) button.addEventListener('click', () => { if (!busy) actions[button.dataset.tool](); });

  const post = async (path, options) => {
    const response = await fetch(path, {method: 'POST', credentials: 'same-origin', redirect: 'error', ...options});
    const answer = await response.json().catch(() => ({}));
    return response.ok ? answer : {error: root.dataset.silent, ...answer, version: 0};
  };
  const whole = blob => post(root.dataset.content, {
    body: blob,
    headers: {'Content-Type': 'application/octet-stream', 'X-CSRF-Token': csrf, 'File-Id': id, 'File-Version': version, 'File-Page': page}
  });
  // A site that takes only small pieces. If the file has changed, the picture goes beside it.
  async function parts(blob, beside = '') {
    const step = (name, query, body) => post(`${root.dataset.upload}${name}?${new URLSearchParams(query)}`, {body});
    const file = {file: id, version, beside, size: blob.size}, upload = await step('', {...file, fresh: 1});
    let answer = upload;
    for (let at = 0; !answer.error && at < blob.size; at = answer.offset) answer = await step('/chunk', {id: upload.id, offset: at}, blob.slice(at, at + upload.block));
    if (!answer.error) answer = await step('/finish', {...file, id: upload.id});
    return answer.reason === 'conflict' && !beside ? parts(blob, '1') : answer;
  }

  async function save() {
    if (!changed() || cut || busy || kept) return;
    busy = true;
    for (const button of root.querySelectorAll('button[data-tool]')) button.disabled = true;
    tell('saving');
    let reason = root.dataset.failed, shown = true;
    try {
      const full = document.createElement('canvas');
      // A photo is saved once with little loss, a PNG with none.
      const blob = paint(full, Infinity) && await new Promise(done => full.toBlob(done, type, .92));
      full.width = full.height = 0;
      if (blob?.type === type) {
        reason = root.dataset.silent;
        const answer = await (root.dataset.upload ? parts(blob) : whole(blob));
        reason = answer.error || reason;
        if (answer.version) {
          reason = '';
          version = String(answer.version);
          if (answer.copy) move(answer);
          // It lies in a copy that this person does not see.
          if (answer.kept) kept = true;
          else shown = await load();
        }
      }
    } catch {}
    busy = false;
    if (kept) { note = root.dataset.kept; tell('saved'); return; }
    for (const button of root.querySelectorAll('button[data-tool]')) button.disabled = false;
    if (reason) tell('unsaved', reason);
    else { turns = 0; part = WHOLE; draw(); tell('saved', shown ? '' : root.dataset.failed); }
  }
  // What is shown from now on is what the Drive has.
  function load() {
    return new Promise(done => {
      picture.onload = () => done(true);
      picture.onerror = () => done(false);
      picture.src = `${root.dataset.content}?id=${id}&version=${version}`;
    });
  }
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

  document.addEventListener('keydown', event => {
    if (event.ctrlKey || event.metaKey) {
      if (event.code === 'KeyS' && write) { event.preventDefault(); save(); }
      return;
    }
    if (event.altKey || event.target.closest?.('select,input,button,a')) return;
    const step = {ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1]}[event.key];
    if (cut) {
      if (event.key === 'Enter') actions.apply();
      else if (event.key === 'Escape') actions.cancel();
      // The arrows move the frame, with Shift its far corner.
      else if (step) reshape(event.shiftKey ? 'se' : '', cut, step[0] / 100, step[1] / 100);
      else return;
      event.preventDefault();
    } else if (event.key === '+' || event.key === '=') actions.in();
    else if (event.key === '-') actions.out();
    else if (event.key === '0') actions.fit();
    else if (step?.[0] && stage.scrollWidth <= stage.clientWidth) {
      const forward = step[0] > 0 !== (document.dir === 'rtl');
      root.querySelector(forward ? '[rel=next]' : '[rel=prev]')?.click();
    }
  });
  stage.addEventListener('wheel', event => {
    if (!event.ctrlKey || cut) return;
    event.preventDefault();
    zoom((scale || fitting()) * (event.deltaY < 0 ? 1.15 : 1 / 1.15));
  }, {passive: false});
  sheet.addEventListener('dblclick', () => { if (!cut) zoom(scale ? 0 : 1); });
  addEventListener('resize', layout);
  const unsaved = () => busy || changed() && !kept;
  addEventListener('beforeunload', event => { if (unsaved()) event.preventDefault(); });

  // The windows of the desktop clients close a document this way. A picture is only
  // saved by its button, so a change that is not saved stays the person's decision.
  window.perimetrClose = () => { document.body.dataset.close = unsaved() ? 'unsaved' : 'saved'; };
  window.perimetrStay = () => { delete document.body.dataset.close; };

  picture.decode().then(() => { draw(); document.body.dataset.ready = 'yes'; }, () => {
    for (const button of root.querySelectorAll('button[data-tool]')) button.disabled = true;
    tell('', root.dataset.failed);
    document.body.dataset.ready = 'failed';
  });
})();
