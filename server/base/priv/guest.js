// Uploads of people outside: several files, each with its own progress. What a lost connection
// cut goes on where it stopped, also after the page was loaded again.
(() => {
  const root = document.getElementById('uploads');
  if (!root) return;
  const words = JSON.parse(root.dataset.words), {folder} = root.dataset;
  const form = document.getElementById('upload'), rows = root.querySelector('ul');
  const state = document.getElementById('uploads-state'), show = document.getElementById('uploads-show');
  // So many files at once, and so many tries in a row before the person has to decide.
  const AT_ONCE = 3, TRIES = 8;
  // How long something else waits for the answer to a cancel.
  const PATIENCE = 10000;
  const items = [];
  let running = 0, left = false;

  async function post(step, query, body, signal) {
    const response = await fetch('/upload' + step + '?' + new URLSearchParams(query), {
      method: 'POST', credentials: 'same-origin', redirect: 'error', body, signal
    });
    const answer = await response.json();
    if (response.ok) return answer;
    // Too much at once is no refusal: it is tried again like a lost connection.
    if (answer.reason === 'busy') throw new Error();
    throw answer;
  }

  // The server tells what it has already. Prove that it is the beginning of this very file.
  async function same(item, upload) {
    if (!window.crypto?.subtle) return false;
    let digest = new Uint8Array();
    for (let at = 0; at < upload.offset; at += upload.block) {
      say(item, words.check);
      const bytes = await item.file.slice(at, Math.min(at + upload.block, upload.offset)).arrayBuffer();
      if (item.stop.signal.aborted) throw new Error();
      const both = new Uint8Array(digest.length + bytes.byteLength);
      both.set(digest);
      both.set(new Uint8Array(bytes), digest.length);
      digest = new Uint8Array(await crypto.subtle.digest('SHA-256', both));
    }
    return Array.from(digest, b => b.toString(16).padStart(2, '0')).join('') === upload.digest;
  }

  async function send(item) {
    const {file, stop} = item, query = {...item.target, size: file.size};
    if (item.old) {
      await Promise.race([item.old, pause(PATIENCE, stop.signal)]);
      item.old = null;
      if (stop.signal.aborted) throw new Error();
    }
    // The file may be there already, and only the answer was lost.
    if (item.ending) return post('/finish', {...query, id: item.id}, null, stop.signal);
    let upload = await post('', query, null, stop.signal);
    const mine = upload.id === item.id && upload.offset <= item.sent;
    if (upload.offset && !mine && !await same(item, upload)) upload = await post('', {...query, fresh: 1}, null, stop.signal);
    item.id = upload.id;
    // Something has arrived since, even if no answer came back.
    if (upload.offset > item.here) item.fails = 0;
    item.here = upload.offset;
    for (let at = upload.offset; ; ) {
      const part = file.size ? Math.floor(100 * at / file.size) : 100;
      item.bar.value = part;
      say(item, part + ' %');
      if (at >= file.size) break;
      item.sent = Math.min(at + upload.block, file.size);
      at = (await post('/chunk', {id: upload.id, offset: at}, file.slice(at, item.sent), stop.signal)).offset;
      item.fails = 0;
    }
    item.ending = true;
    return post('/finish', {...query, id: upload.id}, null, stop.signal);
  }

  async function run(item) {
    const {signal} = item.stop = new AbortController();
    item.fails = 0;
    choices(item, [[words.cancel, () => cancel(item)]]);
    for (;;) {
      try {
        await send(item);
        item.bar.value = 100;
        return end(item, 'done', words.done);
      } catch (answer) {
        if (signal.aborted) return;
        if (answer?.reason) { item.ending = false; return ask(item, answer); }
        if (++item.fails > TRIES) return lost(item);
        say(item, words.retrying);
        await pause(Math.min(30000, 500 * 2 ** item.fails), signal);
        if (signal.aborted) return;
      }
    }
  }
  function pause(time, signal) {
    return new Promise(done => {
      const over = () => { clearTimeout(timer); removeEventListener('online', over); signal.removeEventListener('abort', over); done(); };
      const timer = setTimeout(over, time);
      addEventListener('online', over);
      signal.addEventListener('abort', over);
    });
  }

  // The server has refused. The person decides, nothing is replaced without a word.
  function ask(item, {reason, error, taken}) {
    const skip = [words.skip, () => { drop(item); end(item, 'skipped', words.cancelled); }];
    const over = [words.over, () => move(item, {file: taken.id, version: taken.version})];
    const other = {rename: true}, again = [words.retry, () => queue(item)];
    if (reason === 'signed_out') return end(item, 'asks', words.signed_out, [skip]);
    if (reason === 'already_exists' && taken?.kind === 'folder') return end(item, 'asks', words.taken_folder, [other, skip]);
    if (reason === 'already_exists' && taken) return end(item, 'asks', words.taken, [over, other, skip]);
    if (reason === 'conflict' && taken) return end(item, 'asks', words.changed, [over, skip]);
    if (reason === 'invalid_name' && item.target.folder) return end(item, 'asks', words.wrong_name, [other, skip]);
    end(item, 'asks', error || words.refused, [again, skip]);
  }
  // A free name is only a proposal, the server looks again.
  function proposal(name) {
    const clean = name.replace(/[<>:"/\\|?*\p{C}]/gu, '_').trim().replace(/\.+$/, '') || 'file';
    if (clean !== name) return clean;
    const dot = name.lastIndexOf('.'), base = dot > 0 ? name.slice(0, dot) : name, end = dot > 0 ? name.slice(dot) : '';
    const number = base.match(/^(.*) \((\d+)\)$/);
    return number ? `${number[1]} (${+number[2] + 1})${end}` : `${base} (2)${end}`;
  }
  function renaming(item) {
    const form = document.createElement('form'), label = document.createElement('label');
    const input = document.createElement('input'), button = document.createElement('button');
    form.className = 'row';
    label.textContent = words.other_name;
    input.required = true;
    input.maxLength = 255;
    input.dir = 'auto';
    input.value = proposal(item.target.name);
    label.append(input);
    button.className = 'secondary';
    button.textContent = words.rename;
    form.append(label, button);
    form.addEventListener('submit', event => {
      event.preventDefault();
      item.title.textContent = input.value.trim();
      move(item, {folder, name: item.title.textContent});
    });
    return form;
  }

  async function drop(item) {
    if (item.id) await post('/cancel', {...item.target, size: item.file.size, id: item.id}).catch(() => {});
  }
  // What was sent for the old place would take the space of the same bytes for the new one.
  // If the server does not hear of it, it still ends by itself.
  function move(item, target) {
    Object.assign(item, {old: drop(item), id: null, sent: 0, here: 0, target});
    queue(item);
  }
  function cancel(item) {
    item.stop?.abort();
    if (item.ending) return late(item);
    drop(item);
    end(item, 'skipped', words.cancelled);
  }
  // The last step was asked for, so the file may be there. Only the server knows.
  async function late(item) {
    const query = {...item.target, size: item.file.size, id: item.id}, stop = new AbortController(), {signal} = stop;
    const timer = setTimeout(() => stop.abort(), PATIENCE);
    if (item.kind === 'waits') item.kind = 'asks';
    say(item, words.check);
    choices(item, []);
    try {
      const gone = await post('/cancel', query, null, signal).then(() => true, answer => { if (!answer.reason) throw answer; });
      if (!gone) { await post('/finish', query, null, signal); return end(item, 'done', words.done); }
    } catch (answer) {
      if (!answer.reason) return lost(item);
      if (answer.reason === 'signed_out') return ask(item, answer);
    } finally { clearTimeout(timer); }
    end(item, 'skipped', words.cancelled);
  }
  function lost(item) { end(item, 'asks', words.lost, [[words.resume, () => queue(item)], [words.cancel, () => cancel(item)]]); }

  function say(item, text) { item.state.textContent = text; }
  function choices(item, list) {
    const focused = item.actions.contains(document.activeElement);
    item.actions.replaceChildren(...list.map(choice => {
      if (choice.rename) return renaming(item);
      const button = document.createElement('button');
      button.type = 'button';
      button.className = 'secondary';
      button.textContent = choice[0];
      button.setAttribute('aria-label', choice[0] + ' · ' + item.title.textContent);
      button.addEventListener('click', choice[1]);
      return button;
    }));
    if (focused) item.actions.querySelector('button')?.focus();
  }
  function end(item, kind, text, list = []) {
    if (item.kind === 'runs') running--;
    item.kind = kind;
    item.row.dataset.kind = kind;
    say(item, text);
    choices(item, list);
    next();
  }
  function queue(item) {
    item.kind = 'waits';
    item.row.dataset.kind = 'waits';
    say(item, words.waits);
    choices(item, [[words.cancel, () => cancel(item)]]);
    next();
  }
  function next() {
    for (const item of items) {
      if (running >= AT_ONCE) break;
      if (item.kind !== 'waits') continue;
      running++;
      item.kind = item.row.dataset.kind = 'runs';
      run(item);
    }
    const done = items.filter(item => item.kind === 'done').length, open = items.filter(item => ['waits', 'runs', 'asks'].includes(item.kind)).length;
    const all = items.filter(item => item.kind !== 'skipped').length;
    state.hidden = !all;
    state.textContent = words.progress.replace('%{done}', done).replace('%{all}', all);
    if (!done) return;
    const here = new URL(location.href);
    here.searchParams.set('uploaded', done);
    // A new file can stand anywhere in the folder.
    if (items.some(item => item.kind === 'done' && item.target.folder)) here.searchParams.delete('after');
    show.href = here.pathname + here.search;
    show.hidden = open === 0;
    if (!open) { left = true; location.assign(show.href); }
  }
  function add(file, target, name) {
    const row = document.createElement('li'), line = document.createElement('div'), title = document.createElement('bdi');
    const bar = document.createElement('progress'), state = document.createElement('span'), actions = document.createElement('div');
    line.className = 'contact';
    actions.className = 'actions';
    title.textContent = name;
    bar.max = 100;
    bar.value = 0;
    bar.setAttribute('aria-label', name);
    line.append(title, bar, state);
    row.append(line, actions);
    rows.append(row);
    root.hidden = false;
    const item = {file, target, row, title, bar, state, actions, sent: 0, here: 0};
    items.push(item);
    queue(item);
  }

  if (form) {
    form.hidden = false;
    form.addEventListener('submit', event => {
      event.preventDefault();
      const input = form.querySelector('input');
      for (const file of input.files) add(file, {folder, name: file.name}, file.name);
      form.reset();
    });
  }
  // One field for the new versions of all files that are listed.
  const field = document.createElement('input');
  field.type = 'file';
  let wanted;
  field.addEventListener('change', () => {
    const file = field.files[0];
    if (file) { add(file, {file: wanted.file, version: wanted.version}, wanted.name); root.scrollIntoView({block: 'nearest'}); }
    field.value = '';
  });
  for (const button of document.querySelectorAll('button[data-file]')) {
    button.hidden = false;
    button.setAttribute('aria-label', button.textContent + ' · ' + button.dataset.name);
    button.addEventListener('click', () => { wanted = button.dataset; field.click(); });
  }
  addEventListener('beforeunload', event => {
    if (!left && items.some(item => ['waits', 'runs', 'asks'].includes(item.kind))) event.preventDefault();
  });
  // The message was read once, a reload does not need it.
  const here = new URL(location.href);
  if (here.searchParams.has('uploaded')) { here.searchParams.delete('uploaded'); history.replaceState(history.state, '', here); }
})();
