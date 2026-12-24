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
