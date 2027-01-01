// Large files of employees go to the Drive in parts.
(() => {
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
        window.location.assign(result.location);
      } catch {
        output.textContent = failure || output.dataset.retry;
        input.disabled = button.disabled = false;
      }
    });
  }
})();
