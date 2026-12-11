// Google Analytics 4. No personal data is sent with events.
export function initAnalytics(measurementId) {
  if (!measurementId) return;
  const script = document.createElement("script");
  script.async = true;
  script.src = `https://www.googletagmanager.com/gtag/js?id=${encodeURIComponent(measurementId)}`;
  document.head.append(script);
  window.dataLayer = window.dataLayer || [];
  window.gtag = function () {
    window.dataLayer.push(arguments);
  };
  window.gtag("js", new Date());
  window.gtag("config", measurementId);
}

export function track(name, params) {
  window.gtag?.("event", name, params);
}
