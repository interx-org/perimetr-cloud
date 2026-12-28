// Runs priv/markdown.js on a page model that can hold nothing but nodes and text.
import fs from 'node:fs';
import assert from 'node:assert/strict';
const escape = text => String(text).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;');
class Node {
  constructor(tag) { this.tagName = tag.toUpperCase(); this.set = {}; this.childNodes = []; }
  setAttribute(name, value) { this.set[name] = String(value); }
  append(...nodes) { this.childNodes.push(...nodes); }
  get html() {
    const inner = this.childNodes.map(n => n instanceof Node ? n.html : escape(n)).join('');
    if (this.tagName === '#') return inner;
    const tag = this.tagName.toLowerCase(), set = Object.entries(this.set).map(([k, v]) => ` ${k}="${escape(v)}"`).join('');
    return tag === 'br' || tag === 'hr' ? `<${tag}>` : `<${tag}${set}>${inner}</${tag}>`;
  }
  *all() { yield this; for (const n of this.childNodes) if (n instanceof Node) yield* n.all(); }
}
const document = {createElement: tag => new Node(tag), createDocumentFragment: () => new Node('#')};
const code = fs.readFileSync(new URL('../../priv/markdown.js', import.meta.url), 'utf8');
const render = new Function('document', code + ';return renderMarkdown')(document);
const is = (source, html) => assert.equal(render(source).html, html, JSON.stringify(source));

is('# Привет #\n\nabc\ndef  \nghi', '<h1>Привет</h1><p>abc\ndef<br>ghi</p>');
is('Title\n===\nSub\n---\n\n---', '<h1>Title</h1><h2>Sub</h2><hr>');
is('**a** _b_ ***c*** ~~d~~ `e < f` snake_case_name 2 * 3 * 4', '<p><strong>a</strong> <em>b</em> <em><strong>c</strong></em> <del>d</del> <code>e &lt; f</code> snake_case_name 2 * 3 * 4</p>');
is('**a *b* c**', '<p><strong>a <em>b</em> c</strong></p>');
is('\\*a\\* `` ` `` &amp; &copy; &bad;', '<p>*a* <code>`</code> &amp; © &amp;bad;</p>');
is('- a\n- b\n  - c\n    1. d\n- [x] e', '<ul><li>a</li><li>b<ul><li>c<ol><li>d</li></ol></li></ul></li><li class="task">☑ e</li></ul>');
is('3. a\n4. b', '<ol start="3"><li>a</li><li>b</li></ol>');
is('- a\n\n- b', '<ul><li><p>a</p></li><li><p>b</p></li></ul>');
is('> a\nb\n> > c', '<blockquote><p>a\nb</p><blockquote><p>c</p></blockquote></blockquote>');
is('```js\n<b>\n  x\n```\nafter', '<pre><code>&lt;b>\n  x</code></pre><p>after</p>');
is('    x\n\n    y\nz', '<pre><code>x\n\ny</code></pre><p>z</p>');
is('|a|b|\n|-|:-:|\n|1|`x|y`|\n|\\||', '<div class="table"><table><thead><tr><th>a</th><th class="center">b</th></tr></thead><tbody><tr><td>1</td><td class="center"><code>x|y</code></td></tr><tr><td>|</td><td class="center"></td></tr></tbody></table></div>');
const a = (href, text, title = href) => `<a href="${href}" title="${title}" target="_blank" rel="noopener noreferrer">${text}</a>`;
is('[x](https://e.org/a_(b) "T") <https://e.org/> https://e.org/q.', `<p>${a('https://e.org/a_(b)', 'x', 'T')} ${a('https://e.org/', 'https://e.org/')} ${a('https://e.org/q', 'https://e.org/q')}.</p>`);
is('[x][R] [r]\n\n[r]: https://e.org/ "T"', `<p>${a('https://e.org/', 'x', 'T')} ${a('https://e.org/', 'r', 'T')}</p>`);
is('```\n[r]: https://e.org/\n```', '<pre><code>[r]: https://e.org/</code></pre>');

// Nothing of the file becomes markup, a script or a request.
is('<script>alert(1)</script>\n<img src=x onerror=alert(1)>', '<p>&lt;script>alert(1)&lt;/script>\n&lt;img src=x onerror=alert(1)></p>');
is('![p](https://e.org/p.png)', `<p>${a('https://e.org/p.png', '🖼 p')}</p>`);
for (const bad of ['javascript:alert(1)', 'JaVaScRiPt:alert(1)', 'java\tscript:alert(1)', '&#106;avascript:alert(1)', 'data:text/html,<b>', 'vbscript:x', 'file:///etc/passwd', '//e.org/x', '/drive/trash', '#x', '\u0001javascript:alert(1)', 'https:'])
  for (const source of [`[x](${bad})`, `[x](<${bad}>)`, `![x](${bad})`, `<${bad}>`, `[x]\n\n[x]: ${bad}`])
    for (const node of render(source).all()) assert(node.tagName !== 'A', source);
const allowed = new Set('# P H1 H2 H3 H4 H5 H6 BR HR EM STRONG DEL CODE PRE UL OL LI BLOCKQUOTE DIV TABLE THEAD TBODY TR TH TD A SPAN'.split(' '));
const names = new Set(['href', 'title', 'target', 'rel', 'class', 'start']);
// Pieces in every order: whatever comes out, it is on the list.
const pieces = ['<a href="javascript:x">', '[', ']', '(', ')', '!', '`', '```', '*', '**', '_', '~~', '>', '- ', '1. ', '    ', '\n', '\n\n', '|', '|-|', '# ', '\\', 'https://e.org/"onclick="x', 'javascript:x', '"', '&lt;', 'я'];
let seed = 7;
const random = n => (seed = seed * 48271 % 2147483647) % n;
for (let i = 0; i < 20000; i++) {
  const source = Array.from({length: 1 + random(14)}, () => pieces[random(pieces.length)]).join('');
  for (const node of render(source).all()) {
    assert(allowed.has(node.tagName), source);
    for (const name of Object.keys(node.set)) assert(names.has(name), source);
    if (node.tagName === 'A') assert(/^(https?|mailto):/.test(node.set.href), source);
  }
}

// No small file stops the page.
for (const piece of ['[', '![', '[a](', '*a ', '**a ', '_a', '`', '`a``', '<', '> ', '- ', '|', '&', '\\', '#', ' ', '\t', '~~a ', '*', '- a\n', '> a\n', '|a|\n|-|\n', '[a]: b\n', '    a\n\n', 'https://']) {
  // Time of the processor, so that a busy machine does not count.
  const started = process.cpuUsage().user;
  render(piece.repeat(200000 / piece.length));
  const ms = (process.cpuUsage().user - started) / 1000;
  assert(ms < 4000, `${JSON.stringify(piece)} took ${ms} ms`);
}
console.log('ok');
