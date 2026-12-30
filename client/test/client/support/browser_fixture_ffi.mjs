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
    clipboardWrites: [],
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
    navigator: {},
  };
  const previousClipboard = Object.getOwnPropertyDescriptor(window.navigator, "clipboard");
  Object.defineProperty(window.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText(text) {
        return new Promise((resolve, reject) => {
          const id = browser.clipboardWrites.length + 1;
          browser.clipboardWrites.push({ id, text, resolve, reject, pending: true });
        });
      },
    },
  });

  const previousNow = Date.now;
  Date.now = () => browser.now;
  const timerApis = ["setTimeout", "setInterval", "clearInterval"];
  const previousTimers = timerApis.map(name => [
    name, Object.getOwnPropertyDescriptor(window, name),
  ]);
  function schedule(callback, delay, interval = 0) {
    const id = browser.nextTimerId++;
    browser.timers.push({ id, due: browser.now + delay, callback, interval });
    return id;
  }
  window.setTimeout = (callback, delay = 0) => schedule(callback, delay);
  window.setInterval = (callback, delay = 0) => {
    const period = Math.max(1, delay);
    return schedule(callback, period, period);
  };
  window.clearInterval = id => {
    browser.timers = browser.timers.filter(timer => timer.id !== id);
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
    Date.now = previousNow;
    restoreProperty(window.navigator, "clipboard", previousClipboard);
    for (const [name, descriptor] of previousTimers) {
      restoreProperty(window, name, descriptor);
    }
    Math.random = previousRandom;
    for (const [name, descriptor] of previousGlobals) {
      restoreProperty(globalThis, name, descriptor);
    }
    activeBrowser = previousBrowser;
  };
}

export function setRandom(value) {
  Math.random = () => value;
}

function restoreProperty(target, name, descriptor) {
  if (descriptor) {
    Object.defineProperty(target, name, descriptor);
  } else {
    delete target[name];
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
  return activeBrowser.clipboardWrites.at(-1)?.text ?? "";
}

export function clipboardWrites() {
  return toList(activeBrowser.clipboardWrites.map(({ id, text }) => [id, text]));
}

export function finishCopy(id, success) {
  const write = activeBrowser.clipboardWrites.find(write => write.id === id && write.pending);
  if (!write) throw new globalThis.Error(`No pending clipboard write ${id}`);
  write.pending = false;
  if (success) write.resolve();
  else write.reject(new DOMException("Clipboard denied", "NotAllowedError"));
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
  return activeBrowser.timers.filter(timer => !timer.interval).length;
}

export function advanceTime(milliseconds) {
  const browser = activeBrowser;
  const target = browser.now + milliseconds;
  while (true) {
    browser.timers.sort((a, b) => a.due - b.due || a.id - b.id);
    if (!browser.timers.length || browser.timers[0].due > target) break;
    const timer = browser.timers.shift();
    browser.now = timer.due;
    // Requeue first so the callback can cancel its own interval.
    if (timer.interval) {
      timer.due += timer.interval;
      browser.timers.push(timer);
    }
    timer.callback();
  }
  browser.now = target;
}
