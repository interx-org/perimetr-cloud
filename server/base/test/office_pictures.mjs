// Run with: node --test test/office_pictures.mjs
// A picture from the clipboard is one message of the editor. Outside it has a limit, and
// beyond it the page has to refuse: the editor would wait for an answer for ever.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { words } from './office_words.mjs';

const html = readFileSync(new URL('../lib/perimetr_cloud/office/page.html', import.meta.url), 'utf8');
const source = html.match(/^function pictures\([\s\S]*?^\}$/m);
assert.ok(source, 'function pictures found in page.html');

// The editor as it is after its build: the name is any, the text inside is known.
function editor(limit) {
  const sent = [], shown = [];
  // It waits for one answer at a time, and forgets who waits after the answer.
  let waiting = null;
  const answered = () => { waiting?.(); waiting = null; };
  const w = { AscCommon: { other() { return 'other'; }, uO(api, images, done, quiet, token) {
    const message = {c:"imgurls", data: images};
    sent.push({ images, api, quiet, token, size: JSON.stringify(message).length });
    waiting = () => done(images.map(x => ({ url: 'https://docs.test/' + x.length, path: 'media/' + x[0] })));
    setTimeout(answered, 5);
  } } };
  const page = new Function('w', 'editor', 'words', `${source[0]};return pictures`)(w, { showMessage: x => shown.push(x) }, words);
  page(w, limit);
  const paste = (images, ...rest) => new Promise(done => w.AscCommon.uO('api', images, done, ...rest));
  return { sent, shown, paste, w };
}
const picture = (name, size) => name + 'x'.repeat(size - 1);
const paths = answer => answer.map(x => x.path);

test('pictures within the limit go out as before, in one message', async () => {
  const e = editor(1000);
  const images = [picture('a', 300), picture('b', 300)];
  assert.deepEqual(paths(await e.paste(images, true, 'token')), ['media/a', 'media/b']);
  assert.equal(e.sent.length, 1);
  assert.deepEqual([e.sent[0].images, e.sent[0].quiet, e.sent[0].token], [images, true, 'token']);
  assert.deepEqual(await e.paste([]), []);
  assert.deepEqual(e.shown, []);
  assert.equal(e.w.AscCommon.other(), 'other');
});

test('a picture beyond the limit is not sent, the editor gets its answer and the person a word', async () => {
  const e = editor(1000);
  assert.deepEqual(await e.paste([picture('a', 1001)]), [{ url: 'error', path: 'error' }]);
  assert.equal(e.sent.length, 0);
  assert.equal(e.shown.length, 1);
  assert.match(e.shown[0], /Картинка слишком большая/);
});

test('many pictures go out in parts and come back in their order', { timeout: 3000 }, async () => {
  const e = editor(1000);
  const names = ['a', 'b', 'c', 'd', 'e'];
  const sizes = [600, 600, 2000, 300, 300];
  assert.deepEqual(paths(await e.paste(names.map((n, i) => picture(n, sizes[i])))),
    ['media/a', 'media/b', 'error', 'media/d', 'media/e']);
  assert.deepEqual(e.sent.map(x => x.images.length), [1, 2, 1]);
  for (const x of e.sent) assert.ok(x.size <= 1000 + 200, `${x.size}`);
  assert.equal(e.shown.length, 1);
});

test('an editor of another build is left alone', () => {
  const page = new Function('w', 'editor', 'words', `${source[0]};return pictures`)();
  for (const w of [{}, { AscCommon: null }, { AscCommon: { a: 1, b: null, c() {} } }]) page(w, 10);
});
