import { Ok, Error } from "../../gleam.mjs";

export function resolveUrl(path) {
  try {
    const url = new URL(path, document.URL);
    const is_valid_protocol = ["http:", "https:", "ws:", "wss:"].includes(url.protocol);
    const fragment_detected = url.href.includes("#");
    if (!is_valid_protocol) {
      return new Error(`Unsupported WebSocket URL protocol: ${url.protocol}`);
    }
    if (fragment_detected) {
      return new Error("WebSocket URL cannot contain a fragment");
    }
    return new Ok(url.href);
  } catch (err) {
    return new Error(String(err));
  }
}

export function initSocket(url, onOpen, onMessage, onClose) {
  let ws;
  try {
    ws = new WebSocket(url);
  } catch (err) {
    return new Error(String(err));
  }

  ws.onopen = _ => onOpen(ws);
  ws.onmessage = event => onMessage(
    typeof event.data === "string"
      ? new Ok(event.data)
      : new Error(event.data.constructor.name)
  );
  ws.onclose = event => onClose(event.code);

  return new Ok();
}

export function sendOverSocket(ws, msg) {
  ws.send(msg);
}

export function close(ws) {
  ws.close();
}
