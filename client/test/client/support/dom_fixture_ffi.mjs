import { isMainThread, parentPort, Worker, workerData } from "node:worker_threads";
import { toList } from "../../gleam.mjs";
import { withBrowserAsync } from "./browser_fixture_ffi.mjs";

let frames;
let focusCalls;
let scrollCalls;
let domErrors;

export async function run(modulePath, exportName) {
  const worker = new Worker(new URL(import.meta.url), { workerData: { modulePath, exportName } });
  let timer;
  try {
    await new Promise((resolve, reject) => {
      timer = setTimeout(() => reject(new Error("DOM scenario timed out")), 10000);
      worker.once("message", message => {
        if (message === null) resolve();
        else reject(Object.assign(new Error(message.message), message));
      });
      worker.once("error", reject);
      worker.once("exit", code => reject(new Error(`DOM worker exited with code ${code}`)));
    });
  } finally {
    clearTimeout(timer);
    await worker.terminate();
  }
}

if (!isMainThread) {
  const reportError = error => {
    // Preserve the assertion location and values attached to Gleam errors.
    // A failing function-call assertion can also include a callback value,
    // which worker messages cannot clone.
    const details = {
      ...error,
      message: error.gleam_error ? error.message : error.stack ?? String(error),
      stack: error.stack,
    };
    try {
      parentPort.postMessage(details);
    } catch {
      parentPort.postMessage(JSON.parse(JSON.stringify(details, (_, value) =>
        typeof value === "function" ? "<function>" : value,
      )));
    }
  };
  process.once("uncaughtException", reportError);
  runScenario(workerData).then(
    () => parentPort.postMessage(null),
    reportError,
  );
}

async function runScenario({ modulePath, exportName }) {
  // Lustre subclasses Event and CustomEvent when its modules are evaluated.
  // Import the Gleam scenario after installing the DOM globals in this worker.
  const { JSDOM, VirtualConsole } = await import("jsdom");
  domErrors = [];
  const virtualConsole = new VirtualConsole();
  virtualConsole.on("jsdomError", error => domErrors.push(error));

  const dom = new JSDOM(
    '<script id="model" type="application/json"></script><div id="app"></div><div id="outside"></div>',
    { url: "https://rates.test/", virtualConsole },
  );
  const { window } = dom;

  for (const name of [
    "Element", "HTMLElement", "ShadowRoot", "MutationObserver",
    "Event", "CustomEvent", "customElements",
  ]) {
    globalThis[name] = window[name];
  }

  frames = new Map();
  let frameId = 0;
  window.requestAnimationFrame = callback => {
    frames.set(++frameId, callback);
    return frameId;
  };
  window.cancelAnimationFrame = id => frames.delete(id);

  focusCalls = [];
  scrollCalls = [];
  const focus = window.HTMLElement.prototype.focus;
  window.HTMLElement.prototype.focus = function (...args) {
    focusCalls.push([selectorId(this), this.matches(".dd-dropdown:not([hidden]) input")]);
    return focus.apply(this, args);
  };
  window.Element.prototype.scrollIntoView = function () {
    scrollCalls.push([
      selectorId(this), this.textContent.trim(),
      this.matches(".dd-dropdown:not([hidden]) .dd-option-focused"),
    ]);
  };

  try {
    await withBrowserAsync(async () => {
      const scenarios = await import(new URL(modulePath, import.meta.url));
      await scenarios[exportName]();
      checkDomErrors();
    }, window);
  } finally {
    frames.clear();
    window.close();
  }
}

function checkDomErrors() {
  if (domErrors.length) throw domErrors[0].cause ?? domErrors[0];
}

export function setPageData(json) {
  element("#model").textContent = json;
}

// Drain queued promise callbacks and microtasks, then deliver each pending
// animation frame as a batch. No time-based sleeps or fake app timers advance.
export async function flush() {
  for (let turn = 0; turn < 30; turn++) {
    await new Promise(resolve => setImmediate(resolve));
    checkDomErrors();
    if (frames.size === 0) return;
    const ids = [...frames.keys()];
    for (const id of ids) {
      const callback = frames.get(id);
      frames.delete(id);
      callback?.(turn);
      await new Promise(resolve => queueMicrotask(resolve));
    }
  }
  throw new Error("DOM did not settle within 30 frames");
}

function element(selector) {
  const found = document.querySelector(selector);
  if (!found) throw new Error(`Missing DOM element: ${selector}`);
  return found;
}

function selectorId(target) {
  return target?.closest("[id^='currency-selector-']")?.id ?? "";
}

export function click(selector) {
  const target = element(selector);
  if (target instanceof window.HTMLElement) target.click();
  else target.dispatchEvent(new window.MouseEvent("click", { bubbles: true }));
  checkDomErrors();
}

export function input(selector, value) {
  const target = element(selector);
  target.value = value;
  target.dispatchEvent(new window.Event("input", { bubbles: true }));
  checkDomErrors();
}

export function keydown(selector, key) {
  element(selector).dispatchEvent(new window.KeyboardEvent("keydown", { key, bubbles: true }));
  checkDomErrors();
}

export function enableTouch() {
  Object.defineProperty(window.navigator, "maxTouchPoints", { value: 5 });
}

export function visibleSelectors() {
  return toList([...document.querySelectorAll(".dd-dropdown:not([hidden])")]
    .map(selectorId));
}

export function activeSelector() {
  const target = document.activeElement;
  return target?.matches(".dd-dropdown input") ? selectorId(target) : "";
}

export function value(selector) {
  return element(selector).value;
}

export function texts(selector) {
  return toList([...document.querySelectorAll(selector)]
    .map(node => node.textContent.trim()));
}

export function focusTargets() {
  return toList(focusCalls);
}

export function scrollTargets() {
  return toList(scrollCalls);
}

export function clearTargets() {
  focusCalls = [];
  scrollCalls = [];
}

export function focus(selector) { element(selector).focus(); }
export function blur(selector) { element(selector).blur(); }
export function checked(selector) { return element(selector).checked; }
export function disabled(selector) { return element(selector).disabled; }
export function attribute(selector, name) { return element(selector).getAttribute(name) ?? ""; }
export function style(selector, name) { return element(selector).style.getPropertyValue(name); }
export function matches(selector, pattern) { return element(selector).matches(pattern); }
export function setScrollTop(selector, top) { element(selector).scrollTop = top; }
export function scrollTop(selector) { return element(selector).scrollTop; }

export function setRect(selector, top, bottom) {
  element(selector).getBoundingClientRect = () => ({ top, bottom });
}

// Each scenario has its own window and starts without a visual viewport.
const listeners = new Set();
export function resizeViewport(offsetTop, height) {
  window.visualViewport ??= {
    addEventListener(type, callback) {
      if (type === "resize") listeners.add(callback);
    },
    removeEventListener(type, callback) {
      if (type === "resize") listeners.delete(callback);
    },
  };
  Object.assign(window.visualViewport, { offsetTop, height });
  for (const callback of listeners) callback();
}

export function resizeListeners() { return listeners.size; }
