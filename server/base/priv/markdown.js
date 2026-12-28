// Turns Markdown into page nodes for the preview. Every node is made here from a fixed
// set of tags and gets text only as text, so nothing in a file can become markup, a
// script or a request: raw HTML stays visible, a picture is only named.
// The searches are bounded, so that no file can stop the page for long.
function renderMarkdown(source) {
  const DEEP = 12, NEAR = 2000;
  const make = (tag, children = [], set = {}) => {
    const node = document.createElement(tag);
    for (const [name, value] of Object.entries(set)) node.setAttribute(name, value);
    node.append(...children);
    return node;
  };
  const lines = source.replace(/\r\n?/g, '\n').split('\n').map(line =>
    line.replace(/^[ \t]+/, space => space.replace(/\t/g, '    ')));

  // Only these addresses become links. The browser's own parser decides what an
  // address is, so no spelling of another scheme gets through.
  function address(raw) {
    if (!/^(https?|mailto):/i.test(raw)) return null;
    try {
      const url = new URL(raw);
      return ['http:', 'https:', 'mailto:'].includes(url.protocol) ? url.href : null;
    } catch { return null; }
  }
  function link(children, raw, title) {
    const href = address(raw);
    if (!href) return make('span', children, {class: 'no-link', title: raw});
    return make('a', children, {href, title: title || href, target: '_blank', rel: 'noopener noreferrer'});
  }

  const names = new Map();
  const label = text => text.trim().replace(/\s+/g, ' ').toLowerCase();
  const definition = /^ {0,3}\[([^\[\]]{1,200})\]:[ \t]*<?([^\s<>]{1,2000})>?(?:[ \t]+["'(](.{0,500})["')])?[ \t]*$/;

  const entities = {amp: '&', lt: '<', gt: '>', quot: '"', nbsp: '\u00a0', '#39': "'", copy: '©', mdash: '—', ndash: '–'};
  const special = /[\\`*_~\[!<&\n]|https?:\/\//g;
  const wordy = /[\p{L}\p{N}]/u;

  // Where each `[` of the text closes, found in one pass.
  function brackets(text) {
    const open = [], pairs = new Map();
    for (let i = 0; i < text.length; i++) {
      if (text[i] === '\\') i++;
      else if (text[i] === '[') open.push(i);
      else if (text[i] === ']' && open.length) pairs.set(open.pop(), i + 1);
    }
    return pairs;
  }

  function inline(text, depth = 0) {
    if (depth > DEEP) return [text];
    const out = [], missing = new Set(), pairs = brackets(text);
    let plain = '', at = 0;
    const put = node => { if (plain) out.push(plain); plain = ''; out.push(node); };
    // Whether `mark` closes at `i`; a mark that once was not found is not sought again.
    function closing(mark, from) {
      if (missing.has(mark)) return -1;
      const c = mark[0];
      for (let i = text.indexOf(mark, from); i >= 0; i = text.indexOf(mark, i + 1)) {
        if (i === from || /\s/.test(text[i - 1]) || text[i - 1] === '\\') continue;
        if (mark.length === 1 && (text[i + 1] === c || text[i - 1] === c)) continue;
        if (mark.length === 2 && text[i + 2] === c) continue;
        if (c === '_' && wordy.test(text[i + mark.length] || ' ')) continue;
        return i;
      }
      missing.add(mark);
      return -1;
    }
    while (at < text.length) {
      special.lastIndex = at;
      const found = special.exec(text);
      if (!found) { plain += text.slice(at); break; }
      plain += text.slice(at, found.index);
      at = found.index;
      const c = text[at], rest = text.slice(at, at + NEAR);
      let m;
      if (c === '\\') {
        if (text[at + 1] === '\n') { put(make('br')); at += 2; }
        else if (/[!-\/:-@\[-`{-~]/.test(text[at + 1] || '')) { plain += text[at + 1]; at += 2; }
        else { plain += c; at++; }
      } else if (c === '\n') {
        if (/ {2}$/.test(plain)) { plain = plain.trimEnd(); put(make('br')); }
        else plain += '\n';
        at++;
      } else if (c === '`') {
        let n = at; while (text[n] === '`') n++;
        const mark = text.slice(at, n);
        let end = missing.has(mark) ? -1 : text.indexOf(mark, n);
        while (end >= 0 && text[end + mark.length] === '`') {
          let next = end; while (text[next] === '`') next++;
          end = text.indexOf(mark, next);
        }
        if (end < 0) { missing.add(mark); plain += mark; at = n; }
        else {
          let code = text.slice(n, end).replace(/\n/g, ' ');
          if (/^ .*[^ ].* $/.test(code.slice(0, NEAR))) code = code.slice(1, -1);
          put(make('code', [code])); at = end + mark.length;
        }
      } else if (c === '[' || c === '!' && text[at + 1] === '[') {
        const picture = c === '!', start = at + (picture ? 1 : 0), end = pairs.get(start) ?? -1;
        let target = null, after = end;
        if (end > 0) {
          const inside = text.slice(start + 1, end - 1);
          if (text[end] === '(' && (m = /^\(\s*(?:<([^<>\n]*)>|((?:[^\s()\\]|\\.|\([^\s()]*\))*))(?:\s+["'(]([^\n]{0,500}?)["')])?\s*\)/.exec(text.slice(end, end + NEAR))))
            { target = [m[1] ?? m[2], m[3]]; after = end + m[0].length; }
          else {
            m = /^\[([^\[\]]{0,200})\]/.exec(text.slice(end, end + 210));
            target = names.get(label(m && m[1] || inside));
            if (m) after = end + m[0].length;
          }
          if (target) {
            put(link(picture ? ['🖼 ' + inside] : inline(inside, depth + 1), target[0], target[1]));
            at = after;
          }
        }
        if (!target) { plain += picture ? '![' : '['; at = start + 1; }
      } else if (c === '<' && (m = /^<(https?:\/\/[^\s<>]+|mailto:[^\s<>]+)>/i.exec(rest))) {
        put(link([m[1]], m[1])); at += m[0].length;
      } else if (c === 'h') {
        const url = /^https?:\/\/[^\s<>"`]*[^\s<>"`.,:;!?)\]*_~']/.exec(rest);
        if (url && !wordy.test(text[at - 1] || ' ')) { put(link([url[0]], url[0])); at += url[0].length; }
        else { plain += c; at++; }
      } else if (c === '&') {
        m = /^&(#39|[a-z]{2,5});/.exec(rest);
        if (m && entities[m[1]]) { plain += entities[m[1]]; at += m[0].length; }
        else { plain += c; at++; }
      } else if (c === '*' || c === '_' || c === '~') {
        let n = at; while (text[n] === c) n++;
        const size = n - at, mark = c.repeat(Math.min(size, 2));
        const usable = !/\s/.test(text[n] || ' ') && !(c === '_' && wordy.test(text[at - 1] || ' ')) && !(c === '~' && size !== 2);
        const end = usable && size <= 3 ? closing(size === 3 ? c.repeat(3) : mark, n) : -1;
        if (end < 0) { plain += text.slice(at, n); at = n; }
        else {
          const inner = inline(text.slice(n, end), depth + 1);
          put(size === 3 ? make('em', [make('strong', inner)]) : make(c === '~' ? 'del' : size === 2 ? 'strong' : 'em', inner));
          at = end + size;
        }
      } else { plain += c; at++; }
    }
    if (plain) out.push(plain);
    return out;
  }

  const rule = /^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$/;
  const fence = /^( {0,3})(`{3,}|~{3,})([^`]*)$/;
  const heading = /^ {0,3}(#{1,6})(?=[ \t]|$)/;
  const bullet = /^( {0,3})([-+*]|\d{1,9}[.)])(?: +|$)/;
  const quote = /^ {0,3}> ?/;
  const blank = line => line.trim() === '';
  const starts = line => fence.test(line) || heading.test(line) || rule.test(line) || quote.test(line) || bullet.test(line);
  const indent = line => line.length - line.trimStart().length;

  function cells(line) {
    const out = [];
    let cell = '', code = false;
    const row = line.trim().replace(/^\|/, '');
    for (let i = 0; i < row.length; i++) {
      if (row[i] === '\\' && row[i + 1] === '|') { cell += '|'; i++; }
      else if (row[i] === '|' && !code) { out.push(cell); cell = ''; }
      else { if (row[i] === '`') code = !code; cell += row[i]; }
    }
    if (cell.trim()) out.push(cell);
    return out.map(text => text.trim());
  }
  const divider = line => line !== undefined && line.includes('-') && line.length < NEAR &&
    /^[ |:-]+$/.test(line) && cells(line).every(cell => /^:?-+:?$/.test(cell));

  function blocks(lines, depth = 0) {
    if (depth > DEEP) return [make('p', [lines.join('\n')])];
    const out = [];
    let i = 0;
    while (i < lines.length) {
      const line = lines[i];
      let m;
      if (blank(line)) i++;
      else if ((m = fence.exec(line))) {
        const code = [], size = m[2].length, c = m[2][0], left = m[1].length;
        for (i++; i < lines.length; i++) {
          const end = lines[i].trim();
          if (end.length >= size && indent(lines[i]) < 4 && end === c.repeat(end.length)) break;
          code.push(lines[i].slice(Math.min(left, indent(lines[i]))));
        }
        i++;
        out.push(make('pre', [make('code', [code.join('\n')])]));
      } else if (indent(line) >= 4) {
        const code = [];
        while (i < lines.length && (indent(lines[i]) >= 4 || blank(lines[i]))) code.push(lines[i++].slice(4));
        while (code.length && blank(code[code.length - 1])) code.pop();
        out.push(make('pre', [make('code', [code.join('\n')])]));
      } else if ((m = heading.exec(line))) {
        let text = line.slice(m[0].length).trim();
        const end = text.length - text.replace(/#+$/, '').length;
        if (end && (end === text.length || /[ \t]/.test(text[text.length - end - 1]))) text = text.slice(0, -end).trim();
        out.push(make('h' + m[1].length, inline(text)));
        i++;
      } else if (rule.test(line)) { out.push(make('hr')); i++; }
      else if (quote.test(line)) {
        const inner = [];
        while (i < lines.length && !blank(lines[i]) && (quote.test(lines[i]) || !starts(lines[i]))) inner.push(lines[i++].replace(quote, ''));
        out.push(make('blockquote', blocks(inner, depth + 1)));
      } else if ((m = bullet.exec(line))) {
        const kind = m[2].slice(-1), ordered = /\d/.test(m[2]), items = [];
        const first = parseInt(m[2], 10);
        let loose = false;
        while (i < lines.length && (m = bullet.exec(lines[i])) && m[2].slice(-1) === kind && !rule.test(lines[i])) {
          const width = m[0].length > m[1].length + m[2].length + 4 ? m[1].length + m[2].length + 1 : Math.max(m[0].length, m[1].length + m[2].length + 1);
          const item = [lines[i++].slice(width)];
          let gap = false;
          while (i < lines.length) {
            if (blank(lines[i])) { gap = true; item.push(''); i++; }
            else if (indent(lines[i]) >= width) { if (gap && indent(lines[i]) === width) loose = true; gap = false; item.push(lines[i++].slice(width)); }
            else if (!gap && !starts(lines[i])) item.push(lines[i++].trimStart());
            else break;
          }
          if (gap && i < lines.length && bullet.test(lines[i])) loose = true;
          items.push(item);
        }
        out.push(make(ordered ? 'ol' : 'ul', items.map(item => {
          const task = /^\[([ xX])\] /.exec(item[0]);
          if (task) item[0] = item[0].slice(4);
          let children = blocks(item, depth + 1);
          if (!loose) children = children.flatMap(node => node.tagName === 'P' ? [...node.childNodes] : [node]);
          if (task) children.unshift(task[1] === ' ' ? '☐ ' : '☑ ');
          return make('li', children, task ? {class: 'task'} : {});
        }), ordered && first !== 1 ? {start: String(first)} : {}));
      } else if (line.includes('|') && divider(lines[i + 1]) && cells(line).length === cells(lines[i + 1]).length) {
        const align = cells(lines[i + 1]).map(cell => cell.endsWith(':') ? (cell.startsWith(':') ? 'center' : 'end') : '');
        const row = (tag, text) => {
          const values = cells(text);
          return make('tr', align.map((side, n) => make(tag, inline(values[n] || ''), side ? {class: side} : {})));
        };
        const head = row('th', line), body = [];
        for (i += 2; i < lines.length && !blank(lines[i]) && !starts(lines[i]); i++) body.push(row('td', lines[i]));
        out.push(make('div', [make('table', [make('thead', [head]), make('tbody', body)])], {class: 'table'}));
      } else {
        const text = [line.trimStart()];
        let level = 0;
        for (i++; i < lines.length && !blank(lines[i]); i++) {
          if (/^ {0,3}(=+|-+)[ \t]*$/.test(lines[i])) { level = lines[i].includes('=') ? 1 : 2; i++; break; }
          if (starts(lines[i])) break;
          text.push(lines[i].trimStart());
        }
        out.push(make(level ? 'h' + level : 'p', inline(text.join('\n').trimEnd())));
      }
    }
    return out;
  }

  // Definitions of links are taken out first, except inside of code.
  const kept = [];
  let code = null;
  for (const line of lines) {
    const mark = fence.exec(line);
    if (mark && !code) code = mark[2];
    else if (code && line.trim().startsWith(code) && !line.trim().slice(code.length).replaceAll(code[0], '')) code = null;
    const m = code || mark ? null : definition.exec(line);
    if (!m) kept.push(line);
    else if (!names.has(label(m[1]))) names.set(label(m[1]), [m[2], m[3]]);
  }
  const page = document.createDocumentFragment();
  page.append(...blocks(kept));
  return page;
}
