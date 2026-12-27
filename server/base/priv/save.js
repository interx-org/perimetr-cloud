(() => {
  const notice = document.querySelector('.notice');
  const text = notice.querySelector('[role=status]');
  const close = notice.querySelector('button');
  let timer;
  function dismiss() {
    clearTimeout(timer);
    notice.hidden = true;
    text.textContent = '';
  }
  function show(message, kind = 'success') {
    clearTimeout(timer);
    notice.dataset.kind = kind;
    notice.hidden = false;
    text.textContent = message;
    timer = setTimeout(dismiss, kind === 'success' ? 3500 : 8000);
  }
  close.hidden = false;
  close.addEventListener('click', dismiss);
  if (!notice.hidden) show(text.textContent, notice.dataset.kind);

  const catalog = document.querySelector('.catalogs');
  const language = document.getElementById('language-form');
  // Keep only form identifiers. A creation draft may be temporarily hidden
  // behind another record, and a successful save clears just that form.
  const dirty = new Set();
  let pending;
  const formKey = form => form.getAttribute('id') || form.getAttribute('action');
  function markChanged({target}) {
    const form = target.form;
    if (!form || form === language || form.method !== 'post') return;
    const key = formKey(form);
    dirty.add(key);
    if (pending === key) pending = null;
  }
  document.addEventListener('input', markChanged, true);
  document.addEventListener('change', markChanged, true);
  document.addEventListener('submit', ({target}) => {
    if (target.matches('form[phx-submit]')) pending = formKey(target);
  }, true);
  language.addEventListener('submit', event => {
    const device = document.getElementById('device-password');
    const filled = Array.from(document.querySelectorAll('main input[type=password]')).some(field => field.value);
    if ((device || dirty.size || filled || language.dataset.retry === 'true') &&
        !window.confirm(device ? language.dataset.device : language.dataset.confirm)) {
      event.preventDefault();
      return;
    }
    const destination = language.elements.namedItem('return_to');
    const employee = document.getElementById('profile')?.dataset.employee;
    if (employee && /^[1-9]\d{0,17}$/.test(employee)) destination.value = '/employees/' + employee;
    const tab = catalog?.querySelector('.catalog-switch:checked')?.value;
    if (tab) {
      const record = document.getElementById(tab)?.querySelector('.catalog-form [name=record]')?.value;
      const filter = tab === 'staff' && document.getElementById('staff-department')?.value;
      const query = new URLSearchParams({catalog: tab});
      if (record) query.set('edit', record);
      if (filter) query.set('department_id', filter);
      destination.value = window.location.pathname + '?' + query;
    }
  });
  if (catalog) {
    const tabs = Array.from(catalog.querySelectorAll('[role=tab]'));
    const step = document.dir === 'rtl' ? -1 : 1;
    function select(tab) {
      document.getElementById(tab.htmlFor).checked = true;
      for (const t of tabs) {
        t.setAttribute('aria-selected', String(t === tab));
        t.tabIndex = t === tab ? 0 : -1;
      }
    }
    const current = () => tabs.find(t => document.getElementById(t.htmlFor).checked) || tabs[0];
    select(tabs.find(t => '#' + t.getAttribute('aria-controls') === location.hash) || current());
    for (const radio of catalog.querySelectorAll('.catalog-switch')) {
      radio.hidden = true;
      radio.addEventListener('change', () => select(current()));
    }
    window.addEventListener('pageshow', () => select(current()));
    tabs.forEach((tab, i) => {
      tab.addEventListener('click', event => { event.preventDefault(); select(tab); });
      tab.addEventListener('keydown', event => {
        const next = {Home: 0, End: tabs.length - 1, ArrowRight: (i+tabs.length+step)%tabs.length,
          ArrowLeft: (i+tabs.length-step)%tabs.length, ' ': i, Enter: i}[event.key];
        if (!Number.isInteger(next)) return;
        event.preventDefault();
        select(tabs[next]);
        tabs[next].focus({preventScroll: true});
      });
    });
  }

  // The server owns resume state. Prove that a reselected file has the
  // same prefix before sending the remainder, even when name and size match.
  async function samePrefix(file, upload, output) {
    if (!upload.offset) return true;
    if (!window.crypto?.subtle) return false;
    let digest = new Uint8Array();
    for (let pos = 0; pos < upload.offset; pos += upload.block) {
      output.textContent = output.dataset.check + ' ' + Math.floor(100 * pos / upload.offset) + '%';
      const bytes = await file.slice(pos, Math.min(pos + upload.block, upload.offset)).arrayBuffer();
      const input = new Uint8Array(digest.length + bytes.byteLength);
      input.set(digest);
      input.set(new Uint8Array(bytes), digest.length);
      digest = new Uint8Array(await crypto.subtle.digest('SHA-256', input));
    }
    return Array.from(digest, b => b.toString(16).padStart(2, '0')).join('') === upload.digest;
  }

  for (const form of document.querySelectorAll('form[action="/drive/upload"],form[action="/drive/version"]')) {
    const input = form.elements.namedItem('file');
    const button = form.querySelector('button');
    const output = form.querySelector('output');
    form.addEventListener('submit', async event => {
      const file = input.files[0];
      if (!file || file.size <= 1048576) return;
      event.preventDefault();
      if (button.disabled) return;
      const fields = new FormData(form);
      fields.delete('file');
      fields.set('name', file.name);
      fields.set('size', String(file.size));
      input.disabled = button.disabled = true;
      output.textContent = '0%';
      let failure;
      const post = async (path, body, headers = {}) => {
        const response = await fetch('/drive/' + path, {
          method: 'POST', credentials: 'same-origin', redirect: 'error', headers, body
        });
        const data = await response.json();
        if (!response.ok) {
          failure = data.error;
          throw new Error();
        }
        return data;
      };
      const transfer = op => {
        fields.set('op', op);
        return post('transfer', new URLSearchParams(fields));
      };
      try {
        let upload = await transfer('start');
        if (!await samePrefix(file, upload, output)) upload = await transfer('fresh');
        let pos = upload.offset;
        while (pos < file.size) {
          const end = Math.min(pos + upload.block, file.size);
          const result = await post('chunk', file.slice(pos, end), {
            'Content-Type': 'application/octet-stream',
            'X-CSRF-Token': fields.get('_csrf_token'),
            'Upload-Id': upload.id,
            'Upload-Offset': String(pos)
          });
          if (result.offset !== end) throw new Error();
          pos = end;
          output.textContent = Math.floor(100 * pos / file.size) + '%';
        }
        fields.set('upload', upload.id);
        const result = await transfer('finish');
        dirty.delete(formKey(form));
        window.location.assign(result.location);
      } catch {
        output.textContent = failure || output.dataset.retry;
        input.disabled = button.disabled = false;
      }
    });
  }

  const token = document.querySelector('meta[name=csrf-token]').content;
  if (!token) return;
  window.addEventListener('phx:notice', e => {
    if (e.detail.kind === 'success') dirty.delete(pending);
    pending = null;
    if (e.detail.kind === 'error') {
      for (const field of document.querySelectorAll('#profile input[type=password]')) field.value = '';
      const structure = document.getElementById('structure-details');
      if (structure && e.detail.structure) structure.open = true;
    }
    show(e.detail.message, e.detail.kind);
  });
  const hooks = {Confirm: {mounted() { this.el.showModal(); }}};
  // Leave conflicting selections visible and submitted for explicit correction.
  // Never check an office or discard a saved link as a side effect.
  hooks.Structure = {
    mounted() {
      this.form = this.el.closest('form');
      this.refresh = () => this.filterChoices();
      this.form.addEventListener('change', this.refresh);
      this.filterChoices();
    },
    updated() { this.filterChoices(); },
    destroyed() { this.form.removeEventListener('change', this.refresh); },
    filterChoices() {
      const offices = new Set(Array.from(this.form.querySelectorAll('[name="office_ids[]"]:checked'), box => box.value));
      const primary = this.el.querySelector('[name="structure[primary_office_id]"]');
      for (const option of primary.options) {
        option.disabled = option.value !== '' && !option.selected && !offices.has(option.value);
      }
      const department = this.form.elements.namedItem('department_id').value;
      for (const box of this.el.querySelectorAll('input[type=checkbox]')) {
        box.disabled = !box.checked && box.value === department;
      }
    }
  };
  // Without scripts each active position has a labeled review. With LiveView
  // show only the selected one and never carry an acknowledgement across choices.
  hooks.Position = {
    mounted() {
      const select = this.el.querySelector('select');
      select.addEventListener('input', () => this.preview());
      select.addEventListener('change', () => this.preview());
      this.preview();
    },
    updated() { this.preview(); },
    preview() {
      const selected = this.el.querySelector('select').value;
      for (const review of this.el.querySelectorAll('.position-review')) {
        const box = review.querySelector('input');
        review.hidden = review.dataset.id !== selected;
        box.disabled = review.hidden;
        if (review.hidden) box.checked = false;
      }
    }
  };
  // Only view joins need the visible record IDs. Never put form data in the socket URL.
  const params = root => {
    const values = {_csrf_token: token};
    if (root) {
      values.employee = root.querySelector('#profile')?.dataset.employee;
      values.tab = root.querySelector('.catalog-switch:checked')?.id.slice(7);
      for (const form of root.querySelectorAll('.catalog-form')) {
        values[form.elements.namedItem('kind').value] = form.elements.namedItem('record').value;
      }
    }
    return values;
  };
  window.addEventListener('phx:employee-created', ({detail}) => {
    if (/^[1-9]\d*$/.test(detail.id)) history.replaceState(history.state, '', `/employees/${detail.id}`);
  });
  const dom = {
    onBeforeElUpdated(from, to) {
      if (from.matches('details.catalog-details') && from.id === to.id) to.open = from.open;
    }
  };
  const socket = new LiveView.LiveSocket('/live', Phoenix.Socket, {params, hooks, dom});
  document.addEventListener('click', event => {
    if (!event.target.closest('.phx-connected a[phx-click]')) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) event.stopPropagation();
    else event.preventDefault();
  });
  socket.connect();
})();
