import { toList, Ok, Error } from "../../gleam.mjs";

let activeBrowser;

export function withBrowser(run) {
  const cleanup = setupBrowser();
  try {
    return run();
  } finally {
    cleanup();
  }
}

export async function withBrowserAsync(run, domWindow) {
  const cleanup = setupBrowser(domWindow);
  const browser = activeBrowser;
  let timer;
  try {
    const timeout = new Promise((_, reject) => {
      timer = setTimeout(
        () => reject(new Error("Browser test timed out")),
        5000,
      );
    });
    await Promise.race([Promise.resolve().then(run), timeout]);
    if (browser.requests.some(request => request.pending)) {
      throw new Error("Outstanding HTTP requests");
    }
  } finally {
    clearTimeout(timer);
    cleanup();
  }
}

function setupBrowser(domWindow) {
  const previousRandom = Math.random;
  const previousGlobals = [
    "window", "history", "document", "WebSocket", "location", "fetch"
  ].map(
    name => [name, Object.getOwnPropertyDescriptor(globalThis, name)],
  );
  const previousBrowser = activeBrowser;
  const browser = {
    url: new URL("https://rates.test/"),
    historyState: { page: "rates" },
    writes: 0,
    copiedText: "",
    now: 0,
    nextTimerId: 1,
    timers: [],
    messages: [],
    sent: [],
    sockets: [],
    socketConstructorError: null,
    requests: [],
  };
  activeBrowser = browser;

  const window = domWindow ?? {
    get location() { return browser.url; },
    navigator: {
      clipboard: {
        writeText(text) {
          browser.copiedText = text;
          // Keep completion pending so no callback runs after fixture cleanup.
          return new Promise(() => {});
        },
      },
    },
  };
  const previousSetTimeout = window.setTimeout;
  window.setTimeout = (callback, delay) => {
    const id = browser.nextTimerId++;
    browser.timers.push({ id, due: browser.now + delay, callback });
    return id;
  };
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: window,
  });
  Object.defineProperty(globalThis, "document", {
    configurable: true,
    value: domWindow?.document ?? { get URL() { return browser.url.href; } },
  });
  Object.defineProperty(globalThis, "WebSocket", {
    configurable: true,
    value: class {
      constructor(url) {
        if (browser.socketConstructorError) {
          throw browser.socketConstructorError;
        }
        if (url.includes("#")) {
          throw new DOMException("WebSocket URL cannot contain a fragment", "SyntaxError");
        }
        this.url = url;
        browser.sockets.push(this);
      }
      send(message) {
        browser.sent.push(message);
      }
    },
  });
  Object.defineProperty(globalThis, "history", {
    configurable: true,
    value: {
      get state() { return browser.historyState; },
      replaceState(state, _title, url) {
        browser.url = new URL(url);
        browser.historyState = state;
        browser.writes += 1;
        domWindow?.history.replaceState(state, _title, url);
      },
    },
  });

  Object.defineProperty(globalThis, "location", {
    configurable: true,
    get() { return browser.url; },
  });
  Object.defineProperty(globalThis, "fetch", {
    configurable: true,
    value(request) {
      return new Promise((resolve, reject) => {
        browser.requests.push({
          id: browser.requests.length + 1,
          method: request.method,
          url: request.url,
          resolve,
          reject,
          pending: true,
        });
      });
    },
  });

  return () => {
    window.setTimeout = previousSetTimeout;
    Math.random = previousRandom;
    for (const [name, descriptor] of previousGlobals) {
      restoreGlobal(name, descriptor);
    }
    activeBrowser = previousBrowser;
  };
}

export function setRandom(value) {
  Math.random = () => value;
}

function restoreGlobal(name, descriptor) {
  if (descriptor) {
    Object.defineProperty(globalThis, name, descriptor);
  } else {
    delete globalThis[name];
  }
}

export function requests() {
  return toList(
    activeBrowser.requests.map(({ id, method, url }) => [id, method, url]),
  );
}

export function completeRequest(id, status, contentType, body) {
  pendingRequest(id).resolve(new Response(body, {
    status,
    headers: { "content-type": contentType },
  }));
}

export function rejectRequest(id) {
  pendingRequest(id).reject(new Error("Network failure"));
}

function pendingRequest(id) {
  const request = activeBrowser.requests.find(request => request.id === id && request.pending);
  if (!request) {
    throw new Error(`No pending HTTP request ${id}`);
  }
  request.pending = false;
  return request;
}


export function encodedState() {
  return activeBrowser.url.searchParams.get("state") ?? "";
}

export function copiedText() {
  return activeBrowser.copiedText;
}

export function pageUrl() {
  return activeBrowser.url.href;
}

export function urlWriteCount() {
  return activeBrowser.writes;
}

export function historyState() {
  return JSON.stringify(activeBrowser.historyState) ?? "";
}

export function setPageUrl(url) {
  activeBrowser.url = new URL(url);
}

export function socket() {
  const browser = activeBrowser;
  return { send(message) { browser.sent.push(message); } };
}

export function recordMessage(message) {
  activeBrowser.messages.push(message);
}

export function takeMessages() {
  return toList(activeBrowser.messages.splice(0));
}

export function capturePanic(run) {
  try {
    run();
    return new Error();
  } catch (error) {
    if (error.gleam_error !== "panic" && error.gleam_error !== "let_assert") {
      throw error;
    }
    return new Ok(error.message);
  }
}

export function sentMessages() {
  return toList(activeBrowser.sent);
}

export function socketUrls() {
  return toList(activeBrowser.sockets.map(socket => socket.url));
}

export function setSocketConstructorError(name, message) {
  activeBrowser.socketConstructorError = new DOMException(message, name);
}

export function openSocket() {
  activeBrowser.sockets.at(-1).onopen({});
}

export function closeSocket(code) {
  activeBrowser.sockets.at(-1).onclose({ code });
}

export function receiveTextMessage(text) {
  activeBrowser.sockets.at(-1).onmessage({ data: text });
}

export function receiveBinaryMessages() {
  const socket = activeBrowser.sockets.at(-1);
  socket.onmessage({ data: new Blob(["binary"]) });
  socket.onmessage({ data: new ArrayBuffer(4) });
}

export function pendingTimerCount() {
  return activeBrowser.timers.length;
}

export function advanceTime(milliseconds) {
  const browser = activeBrowser;
  const target = browser.now + milliseconds;
  while (true) {
    browser.timers.sort((a, b) => a.due - b.due || a.id - b.id);
    if (!browser.timers.length || browser.timers[0].due > target) break;
    const timer = browser.timers.shift();
    browser.now = timer.due;
    timer.callback();
  }
  browser.now = target;
}
