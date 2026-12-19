import { Ok, Error } from "../../gleam.mjs";

export function resolveUrl(path) {
  try {
    const url = new URL(path, document.URL);
    return ["http:", "https:", "ws:", "wss:"].includes(url.protocol)
      ? new Ok(url.href)
      : new Error();
  } catch {
    return new Error();
  }
}

export function initSocket(url, onOpen, onMessage, onClose) {
  let ws;
  if (typeof WebSocket === "function") {
    ws = new WebSocket(url);
  } else {
    // we're NOT in the browser, prolly running tests
    ws = {};
  }

  // Event
  ws.onopen = _ => onOpen(ws);
  // MessageEvent
  ws.onmessage = event => onMessage(
    typeof event.data === "string"
      ? new Ok(event.data)
      : new Error()
  );
  // CloseEvent
  ws.onclose = event => onClose(event.code);
}

export function sendOverSocket(ws, msg) {
  ws.send(msg);
}

export function close(ws) {
  ws.close();
}
