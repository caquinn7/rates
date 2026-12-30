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
          ownerDocument: { defaultView: { innerHeight: 800 } },
          closest() {
            return {
              parentElement: { getBoundingClientRect: () => ({ top: 0, bottom: 40 }) },
              toggleAttribute() {},
              style: {},
            };
          },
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
