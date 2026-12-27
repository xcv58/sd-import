const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const origin = 'https://sd.jenny.media';
const root = path.resolve(__dirname, '../docs');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const loader = read('analytics.js');

function visit(url, canonical, referrer = '', redirecting = false) {
  const scripts = [];
  // An image is still pending. The browser has not fired window.load.
  const window = new EventTarget();
  window.SDWebsite = { redirecting };
  const document = {
    referrer,
    querySelector: selector => selector === 'link[rel="canonical"]' && canonical ? { href: canonical } : null,
    createElement: tag => ({ tag }),
    head: { appendChild: script => scripts.push(script) }
  };
  vm.runInNewContext(loader, { URL, location: new URL(url), document, window });
  return { scripts, queue: window.vaq };
}

test('the production SDK counts only the canonical page, even with late loading and hash navigation', () => {
  const canonical = origin + '/fr/user-guide.html';
  const url = canonical + '?private=value#anchor';
  const { scripts, queue } = visit(url, canonical, 'https://jenny.media/');
  assert.deepEqual(scripts, [{ tag: 'script', src: '/_vercel/insights/script.js', async: true }]);
  assert.equal(queue.length, 1);
  const [command, filter] = queue[0];
  assert.equal(command, 'beforeSend');
  assert.equal(filter({ type: 'event', url }), null);
  assert.equal(filter({ type: 'pageview', url }).url, canonical);
  assert.equal(filter({ type: 'pageview', url: canonical + '#other' }), null);
});

test('start before window.load and accept direct, origin-only and internal referrals', () => {
  for (const referrer of ['', 'https://search.example/', origin + '/support/']) {
    const { scripts, queue } = visit(origin + '/', origin + '/', referrer);
    assert.equal(scripts.length, 1, referrer);
    assert.equal(queue[0][0], 'beforeSend');
  }
});

test('skip previews, unknown routes and referrals containing private details', () => {
  for (const args of [
    [origin + '/', origin + '/', '', true],
    ['http://localhost:3000/', origin + '/'],
    ['https://preview.vercel.app/', 'https://preview.vercel.app/'],
    [origin + '/unknown/', origin + '/'],
    [origin + '/', null],
    [origin + '/', origin + '/', origin + '/?email=private'],
    [origin + '/', origin + '/', origin + '/#private'],
    [origin + '/', origin + '/', 'https://search.example/inbox/123'],
    [origin + '/', origin + '/', 'https://search.example/?private=yes'],
    [origin + '/', origin + '/', origin + '.example/private'],
    [origin + '/', origin + '/', origin + ':8443/private'],
  ]) {
    assert.deepEqual(visit(...args).scripts, []);
  }
});

function checkPage(file, canonical) {
  const html = read(file);
  assert.equal((html.match(/<script[^>]+src="(?:\.\.\/|\/)?analytics\.js"/g) || []).length, 1, file);
  assert.ok(html.includes('name="referrer" content="strict-origin"'), file);
  assert.ok(html.includes('rel="canonical" href="' + canonical + '"'), file);
  assert.equal(visit(canonical, canonical).scripts.length, 1, file);
  return html;
}

test('all localized pages have the right links and the TestFlight invitation stays private', () => {
  const urls = Array.from(read('sitemap.xml').matchAll(/<loc>([^<]+)<\/loc>/g), match => match[1]);
  assert.ok(urls.length >= 70);
  for (const url of urls) {
    const pathname = new URL(url).pathname;
    const html = checkPage(pathname.slice(1) + (pathname.endsWith('/') ? 'index.html' : ''), url);
    if (pathname.endsWith('/')) {
      for (const route of ['guides/import-sd-card-photos-by-date-on-mac', 'tools/sd-card-capacity']) {
        const link = html.split('href="https://jenny.media/en/apps/' + route + '/" hreflang="en"')[1]?.split('</a>')[0];
        assert.ok(link, pathname);
        assert.match(link, /<svg [^>]*aria-hidden="true"[^>]*>\s*<path /, pathname);
      }
      assert.doesNotMatch(read(pathname.slice(1) + 'beta.html'), /analytics\.js|_vercel\/insights/);
    }
    if (pathname.endsWith('/user-guide.html')) assert.ok(html.includes('https://jenny.media/en/apps/tools/check-an-sd-card-import/'));
    if (pathname.endsWith('/privacy.html')) assert.ok(html.includes('Vercel Web Analytics'));
  }
});
