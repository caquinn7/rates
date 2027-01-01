export function setTimeout(func, delayMs) {
  return window.setTimeout(func, delayMs);
}

export function getUrlWithUpdatedQueryParam(key, value) {
  const url = new URL(window.location);
  url.searchParams.set(key, value);
  return url.href;
}

export function now() {
  return Date.now();
}

export function startClock(tick) {
  window.setInterval(() => tick(Date.now()), 1000);
}

export async function copy(text, onComplete) {
  try {
    await window.navigator.clipboard.writeText(text);
  } catch {
    onComplete(false);
    return;
  }
  onComplete(true);
}

export function readTheme() {
  const theme = globalThis.document?.documentElement?.dataset.theme;
  return theme === "business" ? "dark" : theme === "light" ? "light" : "system";
}

export function applyTheme(preference) {
  const root = document.documentElement;
  if (preference === "system") root.removeAttribute("data-theme");
  else root.dataset.theme = preference === "dark" ? "business" : "light";

  try {
    if (preference === "system") window.localStorage.removeItem("rates.theme");
    else window.localStorage.setItem("rates.theme", preference);
  } catch {
    // The current page can still use the selected theme without storage.
  }
}

export function supportsTouch() {
  return window.navigator.maxTouchPoints > 0;
}
