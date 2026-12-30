import { toList } from "../../gleam.mjs";

function createMenu(above) {
  return {
    parentElement: { getBoundingClientRect: () => ({ top: above, bottom: above + 40 }) },
    toggleAttribute(name, enabled) { this[name] = enabled; },
    style: {},
  };
}

export function fitMenu(effect, above, below) {
  const menu = createMenu(above);
  const matches = toList([["#picker .dd-dropdown:not([hidden]) input", "filter"]]);
  runBeforePaint(effect, matches, menu, above + 40 + below);
  return [menu["data-above"], menu.style.maxHeight];
}

export function runBeforePaint(effect, matches, menu = createMenu(0), innerHeight = 800) {
  const previousDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
  const elements = new Map(matches.toArray());
  const calls = [];

  Object.defineProperty(globalThis, "document", {
    configurable: true,
    value: {
      querySelector(selector) {
        const name = elements.get(selector);
        if (name === undefined) return null;
        return {
          ownerDocument: { defaultView: { innerHeight } },
          closest() { return menu; },
          addEventListener() {},
          focus() { calls.push(["focus", name]); },
          scrollIntoView() { calls.push(["scroll", name]); },
        };
      },
    },
  });

  try {
    // effect.perform only runs synchronous effects. Invoke the deferred callbacks
    // the browser runtime would run after rendering.
    for (const callback of effect.before_paint) {
      callback({ root: () => undefined });
    }
    return toList(calls);
  } finally {
    if (previousDocument) {
      Object.defineProperty(globalThis, "document", previousDocument);
    } else {
      delete globalThis.document;
    }
  }
}
