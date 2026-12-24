import { toList } from "../../gleam.mjs";

const input = () => document.getElementById("amount");
let calls = [];
export function describe() {
  const el = input();
  return [el.tagName === "INPUT", el.value, el.style.getPropertyValue("--auto-resize-input-min-width"),
    el.style.fontFamily, el.classList.contains("animate-glow"), el.style.getPropertyValue("--glow-color"),
    el.hasAttribute("data-selection-revision")];
}
export function focusWithSelection(start, end) {
  input().setSelectionRange(start, end);
  input().focus();
}
export function inputWithSelection(value, start, end) {
  input().value = value;
  input().setSelectionRange(start, end);
  input().dispatchEvent(new Event("input", { bubbles: true }));
}
export function resetAndRecordSelection() {
  const el = input();
  el.value = "1234";
  calls = [];
  const original = el.setSelectionRange.bind(el);
  el.setSelectionRange = (start, end) => { calls.push([start, end]); original(start, end); };
}
export function recordedSelections() { return toList(calls); }
export function selectionRevision() { return input().getAttribute("data-selection-revision") ?? ""; }
export function observedEvent() { return document.getElementById("observed-event").textContent; }
export function blur() { input().blur(); }
export function disabledAndDimmed() { return input().disabled && input().classList.contains("opacity-75"); }
