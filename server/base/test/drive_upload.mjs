// Run with node --test test/drive_upload.mjs. The requests stay in memory.
import test from 'node:test';
import assert from 'node:assert/strict';
import {createHash, webcrypto} from 'node:crypto';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const source = readFileSync(new URL('../priv/upload.js', import.meta.url), 'utf8');
const block = 1048576;

function browser(file, fetch) {
  const controls = {dataset: {}, hidden: true, addEventListener() {}};
  const notice = {...controls, querySelector: () => controls};
  const input = {files: [file]};
  let submit, location;
  const form = {
    elements: {namedItem: () => input},
    addEventListener(name, fn) { if (name === 'submit') submit = fn; },
    getAttribute: () => null,
    querySelector: () => controls
  };
  const document = {
    querySelector: key => key === '.notice' ? notice : key === '.catalogs' ? null : {content: ''},
    querySelectorAll: () => [form],
    addEventListener() {},
    getElementById: () => controls
  };
  const window = {crypto: webcrypto, location: {assign(url) { location = url; }}};
  class Fields extends URLSearchParams {
    constructor() { super({_csrf_token: 'test', parent: 'folder'}); }
  }
  vm.runInNewContext(source, {document, window, crypto: webcrypto, fetch,
    FormData: Fields, URLSearchParams});
  return async () => {
    let prevented = false;
    await submit({preventDefault() { prevented = true; }});
    return {location, prevented, disabled: input.disabled};
  };
}

test('small file stays on the bounded multipart route', async () => {
  const result = await browser(new Blob(['small']), () => assert.fail())();
  assert.equal(result.prevented, false);
});

for (const changed of [true, false]) {
  test(changed ? 'different prefix starts fresh' : 'resume from server offset after lost acknowledgement', async () => {
    const bytes = Buffer.alloc(block * 2 + 3, 7);
    const file = () => Object.assign(new Blob([bytes]), {name: 'example.bin'});
    let offset = 0, digest = Buffer.alloc(0), stopped = false, fresh = false;
    const offsets = [];
    const ok = data => ({ok: true, json: () => data});
    const fetch = async (path, {headers, body}) => {
      if (path === '/drive/transfer') {
        assert.equal(body.get('_csrf_token'), 'test');
        assert.equal(body.get('size'), String(bytes.length));
        if (body.get('op') === 'finish') {
          assert.equal(offset, bytes.length);
          return ok({location: '/drive'});
        }
        if (body.get('op') === 'fresh') {
          fresh = true;
          offset = 0;
          digest = Buffer.alloc(0);
        }
        return ok({offset, block, id: 'upload', digest: digest.toString('hex')});
      }
      assert.equal(path, '/drive/chunk');
      assert.equal(headers['X-CSRF-Token'], 'test');
      assert.equal(headers['Upload-Offset'], String(offset));
      assert.equal(headers['Upload-Id'], 'upload');
      assert.ok(body.size > 0 && body.size <= block);
      offsets.push(offset);
      digest = createHash('sha256').update(digest).update(new Uint8Array(await body.arrayBuffer())).digest();
      offset += body.size;
      if (offset === block * 2 && !stopped) {
        stopped = true;
        throw new Error();
      }
      return ok({offset});
    };
    const interrupted = await browser(file(), fetch)();
    assert.equal(interrupted.disabled, false);
    assert.equal(interrupted.location, undefined);
    if (changed) bytes[0]++;
    const resumed = await browser(file(), fetch)();
    assert.equal(resumed.location, '/drive');
    assert.equal(fresh, changed);
    assert.deepEqual(offsets, changed ? [0, block, 0, block, block * 2] : [0, block, block * 2]);
  });
}
