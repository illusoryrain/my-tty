import { sendInput } from "./terminal-connection.js";
import { activePane, takeCtrlSticky, toggleCtrlSticky } from "./state.js";

const keySequences = {
  esc: "\x1b",
  tab: "\t",
  up: "\x1b[A",
  down: "\x1b[B",
  right: "\x1b[C",
  left: "\x1b[D",
  ctrlc: "\x03",
  ctrld: "\x04",
  ctrll: "\x0c",
};

export function sendKey(name) {
  const pane = activePane;
  if (!pane) return;
  if (name === "ctrl") {
    toggleCtrlSticky();
    pane.term.focus();
    return;
  }
  const seq = keySequences[name];
  if (seq == null) return;
  sendInput(pane, seq);
  takeCtrlSticky();
  pane.term.focus();
}
