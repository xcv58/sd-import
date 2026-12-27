// Record one public page per document. Never report query strings or hash changes.
(() => {
  if (window.SDWebsite?.redirecting) return;
  const canonical = document.querySelector('link[rel="canonical"]')?.href;
  const path = location.pathname.replace(/\/index\.html$/, '/');
  if (location.origin !== 'https://sd.jenny.media' || canonical !== location.origin + path) return;

  // The SDK can copy document.referrer separately from the page URL.
  if (/[?#]/.test(document.referrer)) return;
  window.addEventListener('load', () => {
    window.va = window.va || function () { (window.vaq = window.vaq || []).push(arguments); };
    let sent = false;
    window.va('beforeSend', event => {
      if (sent || event.type !== 'pageview') return null;
      sent = true;
      return { ...event, url: canonical };
    });
    const script = document.createElement('script');
    script.src = '/_vercel/insights/script.js';
    script.async = true;
    document.head.appendChild(script);
  }, { once: true });
})();
