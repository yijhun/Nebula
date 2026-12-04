// Runs in the page when the toolbar button (or ⌥⇧N) is pressed: hands the
// paper to Nebula. The browser asks once whether to open Nebula.
(() => {
  const found = nebulaFind(document, location.href);
  location.href = nebulaLink(found, location.href);
})();
