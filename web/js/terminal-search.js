import { positionPaneBar } from "./terminal-pane.js";
import { currentSearchDecorations } from "./theme.js";

let searchingPane = null;

export function openPaneSearch(pane) {
  if (searchingPane === pane) return;
  if (searchingPane) closePaneSearch(searchingPane);
  searchingPane = pane;
  pane.bar.classList.add("searching");
  pane.searchBox.hidden = false;
  pane.searchToggle.setAttribute("aria-expanded", "true");
  positionPaneBar(pane);
  pane.searchInput.focus();
  pane.searchInput.select();
}

export function closePaneSearch(pane) {
  if (searchingPane === pane) searchingPane = null;
  pane.search.clearDecorations();
  pane.term.clearSelection();
  pane.searchStatus.textContent = "";
  pane.searchBox.hidden = true;
  pane.bar.classList.remove("searching");
  pane.searchToggle.setAttribute("aria-expanded", "false");
  positionPaneBar(pane);
}

export function runPaneSearch(pane, backwards, incremental) {
  const query = pane.searchInput.value;
  if (!query) {
    pane.search.clearDecorations();
    pane.term.clearSelection();
    pane.searchStatus.textContent = "";
    return;
  }
  const options = {
    caseSensitive: false,
    incremental,
    decorations: currentSearchDecorations(),
  };
  const found = backwards
    ? pane.search.findPrevious(query, options)
    : pane.search.findNext(query, options);
  pane.searchStatus.textContent = found ? "" : "无结果";
}
