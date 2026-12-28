const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const pages = {
  'index.html': [
    'guides/import-sd-card-photos-by-date-on-mac/',
    'tools/sd-card-capacity/',
  ],
  'support.html': [
    'tools/check-an-sd-card-import/',
    'guides/how-long-do-camera-sd-cards-last/#warning-signs',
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

for (const [locale, portable, readOnly] of [
  ['zh-Hans', /开启便携导入记录.*可写的存储卡或源文件夹.*另一份记录/, /已锁定.*只读.*仍可导入.*无法将记录写入来源.*Mac 上的记录不受影响/],
  ['zh-Hant', /開啟可攜式匯入記錄.*可寫入的記憶卡或來源資料夾.*另一份記錄/, /已鎖定.*唯讀.*仍可匯入.*無法將記錄寫入來源.*Mac 上的記錄不受影響/],
]) {
  test(locale + ' manual distinguishes local history from the optional copy on the source', () => {
    const html = fs.readFileSync(path.join(__dirname, '../docs', locale, 'user-guide.html'), 'utf8');
    const note = html.match(/<li data-i18n="m205">([\s\S]*?)<\/li>/)?.[1];
    assert.match(note, /<code>\.sd-import<\/code>/);
    assert.match(note, portable);
    assert.match(note, readOnly);
  });
}

for (const locale of ['en', 'zh-Hans', 'zh-Hant', ...Object.keys(fallbackLabels)]) {
  test(locale + ' home, support and manual link to the correct guide editions and sections', () => {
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
        if (page !== 'support.html') assert.match(html, /安全弹出存储卡/);
        assert.doesNotMatch(html, /推出|記憶卡/);
      }
      if (locale === 'zh-Hant') {
        if (page !== 'support.html') assert.match(html, /安全退出記憶卡/);
        assert.doesNotMatch(html, /推出|讀卡器|存储卡/);
      }
    }
  });
}
