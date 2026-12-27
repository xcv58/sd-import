const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const pages = {
  'index.html': [
    'guides/import-sd-card-photos-by-date-on-mac/',
    'tools/sd-card-capacity/',
  ],
  'user-guide.html': [
    'tools/check-an-sd-card-import/',
    'guides/how-often-to-back-up-a-camera-sd-card/',
    'tools/check-an-sd-card-import/#reuse-card',
    'guides/how-long-do-camera-sd-cards-last/#warning-signs',
  ],
};

const fallbackLabels = {
  de: '(Englisch)', es: '(en inglés)', fr: '(en anglais)', it: '(in inglese)',
  ja: '（英語）', ko: '(영어)', 'pt-BR': '(em inglês)',
};

for (const locale of ['en', 'zh-Hans', 'zh-Hant', ...Object.keys(fallbackLabels)]) {
  test(locale + ' home and manual link to the correct guide editions and sections', () => {
    const dir = locale === 'en' ? '' : locale;
    const target = { 'zh-Hans': 'zh', 'zh-Hant': 'tw' }[locale] || 'en';
    const language = target === 'en' ? 'en' : locale;
    for (const [page, routes] of Object.entries(pages)) {
      const html = fs.readFileSync(path.join(__dirname, '../docs', dir, page), 'utf8');
      assert.doesNotMatch(html, /data-jenny-guide/);
      const links = [...html.matchAll(/<a [^>]*href="https:\/\/jenny\.media\/([^"]+)"([^>]*)>([\s\S]*?)<\/a>/g)];
      assert.deepEqual(links.map(match => match[1]).sort(), routes.map(route => target + '/apps/' + route).sort());
      for (const [, route, attrs, content] of links) {
        assert.ok(attrs.includes('hreflang="' + language + '"'), route);
        const label = content.replace(/<[^>]+>/g, '').trim();
        assert.ok(label, route);
        if (fallbackLabels[locale]) assert.ok(label.endsWith(fallbackLabels[locale]), label);
        if (target !== 'en') assert.doesNotMatch(label, /英文|English/);
        if (page === 'index.html') assert.match(content, /<svg [^>]*aria-hidden="true"[^>]*>\s*<path /, route);
      }
      if (locale === 'zh-Hans') {
        assert.match(html, /安全弹出存储卡/);
        assert.doesNotMatch(html, /推出|記憶卡/);
      }
      if (locale === 'zh-Hant') {
        assert.match(html, /安全退出記憶卡/);
        assert.doesNotMatch(html, /推出|讀卡器|存储卡/);
      }
    }
  });
}
