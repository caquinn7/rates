let threshold = 2;

export function setThreshold(level) {
  threshold = level;
}

export function debug(message) {
  if (threshold <= 0) console.debug(message);
}

export function info(message) {
  if (threshold <= 1) console.info(message);
}

export function warning(message) {
  if (threshold <= 2) console.warn(message);
}

export function error(message) {
  if (threshold <= 3) console.error(message);
}
