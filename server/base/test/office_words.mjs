// The words that Page.render puts into page.html, in Russian.
import { readFileSync } from 'node:fs';

const texts = JSON.parse(readFileSync(new URL('../priv/i18n/ru.json', import.meta.url), 'utf8'));
export const words = { saving: texts['file.saving'], ended: texts['docs.client_full'], warnings: {} };
for (const [key, text] of Object.entries(texts)) {
  if (!key.startsWith('editor.')) continue;
  words[key.slice(7)] = words.warnings[key.slice(7)] = text;
}
export default JSON.stringify(words);
