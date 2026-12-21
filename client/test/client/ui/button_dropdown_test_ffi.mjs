import { toList } from "../../gleam.mjs";

export function runBeforePaint(effect, matches) {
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
