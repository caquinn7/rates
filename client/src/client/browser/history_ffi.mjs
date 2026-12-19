export function replaceUrl(url) {
  history.replaceState(history.state, '', url);
}
