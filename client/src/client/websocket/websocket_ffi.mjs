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
  try {
    ws = new WebSocket(url);
  } catch {
    return new Error();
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

  return new Ok();
}

export function sendOverSocket(ws, msg) {
  ws.send(msg);
}

export function close(ws) {
  ws.close();
}
