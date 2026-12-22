import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';

const script = readFileSync(new URL('../assets/js/site.js', import.meta.url), 'utf8');

function setup({ dark = false, theme, storageFails = false, clipboard = true, copyFails = false, hash = '', guide = false, existingAnchor = false } = {}) {
  const listeners = {};
  const toggle = { hidden: true, setAttribute(key, value) { this[key] = value; }, addEventListener(name, fn) { listeners[name] = fn; } };
  const preference = { matches: dark, addEventListener(name, fn) { listeners.media = fn; } };
  const root = { dataset: theme ? { theme } : {} };
  const writes = [];
  const copied = [];
  const buttons = [];
  const redirects = [];
  const headingLinks = [];
  const heading = { id: 'quick-start', textContent: 'Quick start', append(anchor) { headingLinks.push(anchor); } };
  const code = { textContent: 'echo "hello"\necho "world"' };
  const block = { querySelector: () => code, closest: () => null, append(button) { buttons.push(button); } };
  const context = {
    document: {
      documentElement: root,
      querySelector: (selector) => selector === '.theme-toggle' ? toggle : guide ? { dataset: { guideUrl: '/claude-plugins/guide.html' } } : null,
      querySelectorAll: (selector) => selector === 'pre' ? [block] : [heading],
      getElementById: () => existingAnchor ? {} : null,
      createElement: () => ({ dataset: {}, setAttribute(key, value) { this[key] = value; }, addEventListener(name, fn) { this[name] = fn; }, querySelector() { return this.status ??= {}; } }),
    },
    window: { location: { hash, replace(url) { redirects.push(url); } }, matchMedia: () => preference, addEventListener(name, fn) { listeners[name] = fn; } },
    localStorage: { setItem(...args) { if (storageFails) throw new Error('Blocked'); writes.push(args); } },
    navigator: { clipboard: clipboard ? { async writeText(text) { if (copyFails) throw new Error('Denied'); copied.push(text); } } : undefined },
    setTimeout: (fn) => { listeners.resetCopy = fn; },
  };
  runInNewContext(script, context);
  return { toggle, root, listeners, preference, writes, copied, buttons, code, redirects, headingLinks };
}

test('follows system preference until a choice is made, then persists the override', () => {
  const app = setup({ dark: true });
  assert.equal(app.toggle.hidden, false);
  assert.equal(app.toggle['aria-label'], 'Switch to light mode');
  app.listeners.click();
  assert.equal(app.root.dataset.theme, 'light');
  assert.deepEqual(app.writes, [['claude-plugins-theme', 'light']]);
  assert.equal(app.toggle['aria-label'], 'Switch to dark mode');
  app.preference.matches = false;
  app.listeners.media();
  assert.equal(app.root.dataset.theme, 'light');
});

test('a saved theme wins over the system, and storage denial does not break toggling', () => {
  const app = setup({ dark: true, theme: 'light', storageFails: true });
  app.listeners.click();
  assert.equal(app.root.dataset.theme, 'dark');
  assert.equal(app.toggle['aria-label'], 'Switch to light mode');
});

test('reacts to system changes when no explicit theme is saved', () => {
  const app = setup();
  assert.equal(app.toggle['aria-label'], 'Switch to dark mode');
  app.preference.matches = true;
  app.listeners.media();
  assert.equal(app.toggle['aria-label'], 'Switch to light mode');
});

test('syncs changes from another tab and restores system behavior when storage is cleared', () => {
  const app = setup();
  app.listeners.storage({ key: 'another-key', newValue: 'dark' });
  assert.equal(app.root.dataset.theme, undefined);
  app.listeners.storage({ key: 'claude-plugins-theme', newValue: 'dark' });
  assert.equal(app.root.dataset.theme, 'dark');
  app.listeners.storage({ key: null, newValue: null });
  assert.equal(app.root.dataset.theme, undefined);
  assert.equal(app.toggle['aria-label'], 'Switch to dark mode');
});

test('copies code exactly and resets its accessible success feedback', async () => {
  const app = setup();
  const button = app.buttons[0];
  await button.click();
  assert.deepEqual(app.copied, [app.code.textContent]);
  assert.equal(button['aria-label'], 'Copied');
  app.listeners.resetCopy();
  assert.equal(button['aria-label'], 'Copy code');
});

test('a denied clipboard reports recovery, and unavailable clipboard adds no unusable button', async () => {
  const app = setup({ copyFails: true });
  await app.buttons[0].click();
  assert.match(app.buttons[0]['aria-label'], /Select and copy/);
  assert.equal(setup({ clipboard: false }).buttons.length, 0);
});

test('old homepage fragments forward to the full guide without intercepting current sections or docs', () => {
  assert.deepEqual(setup({ hash: '#contributing', guide: true }).redirects, ['/claude-plugins/guide.html#contributing']);
  assert.deepEqual(setup({ hash: '#plugins', guide: true, existingAnchor: true }).redirects, []);
  assert.deepEqual(setup({ hash: '#claude-code' }).redirects, []);
  assert.deepEqual(setup({ hash: '#%invalid', guide: true }).redirects, []);
});

test('heading links preserve existing IDs and identify their destination accessibly', () => {
  const anchor = setup().headingLinks[0];
  assert.equal(anchor.href, '#quick-start');
  assert.equal(anchor['aria-label'], 'Permalink to Quick start');
});

test('plugin links on site pages lead to a guide page on the site', () => {
  const repo = new URL('../', import.meta.url);
  const home = [...readFileSync(new URL('index.html', repo), 'utf8').match(/<ul class="plugin-list">[\s\S]*?<\/ul>/)[0].matchAll(/<a href="([^"]+)"/g)]
    .map(([, href]) => href.match(/^\{\{ '\/(plugins\/[^']+\/)' \| relative_url \}\}$/)?.[1] ?? href);
  const matrix = [...readFileSync(new URL('docs/compatibility.md', repo), 'utf8').matchAll(/\]\(\.\.\/(plugins\/[^)#]+)\)/g)].map(([, path]) => path);
  assert.ok(home.length && matrix.length);
  // jekyll-readme-index only gives a directory a page when it has a README.
  const broken = [...home, ...matrix].filter((path) => !path.startsWith('plugins/') || !path.endsWith('.md') && !existsSync(new URL(`${path.replace(/\/$/, '')}/README.md`, repo)));
  assert.deepEqual(broken, []);
});
