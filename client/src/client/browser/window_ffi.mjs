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
