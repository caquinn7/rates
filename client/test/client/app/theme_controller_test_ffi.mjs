export function storedTheme() {
  return window.localStorage.getItem("rates.theme") ?? "";
}

export function setInitialTheme(palette) {
  document.documentElement.dataset.theme = palette;
}

export function blockStorage() {
  Object.defineProperty(window, "localStorage", {
    get() { throw new DOMException("Storage disabled", "SecurityError"); },
  });
}
