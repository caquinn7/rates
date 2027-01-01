import { Ok, Error } from "../../gleam.mjs";

export function cast(raw) {
  if (raw instanceof Element) {
    return new Ok(raw);
  }
  return new Error();
}

export function contains(elem1, elem2) {
  return elem1.contains(elem2);
}

export function textContent(element) {
  return element.textContent;
}

export function focus(elem) {
  elem.focus();
}

export function setSelectionRange(elem, expectedValue, start, end) {
  if (elem.getRootNode().activeElement === elem
    && elem.value === expectedValue
    && !elem.disabled) {
    elem.setSelectionRange(start, end);
  }
}

export function scrollIntoView(element) {
  element.scrollIntoView({ behavior: "instant", block: "center" });
}

export function getAttribute(elem, name) {
  const value = elem.getAttribute(name);
  return value === null ? new Error() : new Ok(value);
}

// Some mobile browsers require focus during a user gesture to show the software keyboard.
export function revealAndFocusFilter(input) {
  input.closest(".dd-dropdown").hidden = false;
  fitAndFocus(input);
}

// Fit the list on the roomier side of its trigger, including when a
// mobile keyboard resizes the visual viewport after focus.
export function focusFilter(input) {
  const menu = input.closest(".dd-dropdown");
  // An open and close in one frame leaves Lustre's hidden attribute
  // unchanged in the virtual DOM. Undo the early reveal in that case.
  if (menu.previousElementSibling?.getAttribute("aria-expanded") === "false") {
    menu.hidden = true;
    return;
  }
  if (input.ownerDocument.activeElement !== input) {
    fitAndFocus(input);
  }
}

function fitAndFocus(input) {
  const menu = input.closest(".dd-dropdown");
  const view = input.ownerDocument.defaultView;
  const viewport = view.visualViewport;
  const fit = () => {
    const rect = menu.parentElement.getBoundingClientRect();
    const top = viewport?.offsetTop ?? 0;
    const above = rect.top - top;
    const below = top + (viewport?.height ?? view.innerHeight) - rect.bottom;
    menu.toggleAttribute("data-above", below < 328 && above > below);
    menu.style.maxHeight = Math.min(320, Math.max(96, Math.max(above, below) - 8)) + "px";
  };
  fit();
  menu.scrollTop = 0;
  viewport?.addEventListener("resize", fit);
  input.addEventListener("blur", () => viewport?.removeEventListener("resize", fit), { once: true });
  input.focus();
}
