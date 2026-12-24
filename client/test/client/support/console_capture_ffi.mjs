export function capture(run, cleanup) {
  const methods = ["debug", "info", "warn", "error"];
  const originals = methods.map(method => console[method]);
  const output = [];
  try {
    methods.forEach(method => {
      console[method] = message => output.push(`${method}:${message}`);
    });
    run();
    return output.join("|");
  } finally {
    methods.forEach((method, index) => {
      console[method] = originals[index];
    });
    cleanup();
  }
}
