export function run(effect, id, value, revision, focused, disabled) {
  const previous = Object.getOwnPropertyDescriptor(globalThis, "document");
  let called = false;
  const root = {};
  const input = {
    value, disabled,
    getAttribute(name) { return name === "data-selection-revision" ? revision : null; },
    getRootNode() { return root; },
    setSelectionRange(start, end) { called = start === 1 && end === 3; },
  };
  root.activeElement = focused ? input : null;
  Object.defineProperty(globalThis, "document", {
    configurable: true,
    value: { getElementById(key) { return key === id ? input : null; } },
  });
  try {
    for (const callback of effect.before_paint) callback({ root: () => undefined });
    return called;
  } finally {
    if (previous) Object.defineProperty(globalThis, "document", previous);
    else delete globalThis.document;
  }
}
