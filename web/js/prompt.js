import { t } from "./i18n.js";
// 应用内确认/输入/口令弹窗；独立成模块，避免 file-actions 与 text-editor 等互相依赖。
import {
  promptCancel,
  promptError,
  promptForm,
  promptInput,
  promptMessage,
  promptOk,
  promptOverlay,
  promptTitle,
} from "./app-state.js";

function showPrompt({ title, message = "", value = null, okLabel = t("确定"), danger = false, secret = false }) {
  return new Promise((resolve) => {
    const previous = document.activeElement;
    const isInput = value !== null;
    const cancelValue = isInput ? null : false;

    promptTitle.textContent = title;
    promptMessage.textContent = message;
    promptMessage.hidden = !message;
    promptInput.hidden = !isInput;
    promptOk.textContent = okLabel;
    promptOk.classList.toggle("danger", danger);
    promptInput.type = secret ? "password" : "text";
    promptInput.value = isInput ? value : "";
    promptError.textContent = "";
    promptOverlay.hidden = false;
    (isInput ? promptInput : promptOk).focus();
    if (isInput) promptInput.select();

    const finish = (result) => {
      // 输入值（尤其是密码/口令）不能留在隐藏的 DOM 输入框里。
      promptInput.value = "";
      promptOverlay.hidden = true;
      promptForm.removeEventListener("submit", onSubmit);
      promptForm.removeEventListener("keydown", onKey);
      promptCancel.removeEventListener("click", onCancel);
      if (previous instanceof HTMLElement && previous.isConnected) previous.focus();
      resolve(result);
    };
    const onSubmit = (event) => {
      event.preventDefault();
      if (!isInput) return finish(true);
      if (!promptInput.value) {
        promptError.textContent = secret ? t("不能为空") : t("名字不能为空");
        promptInput.focus();
        return;
      }
      finish(promptInput.value);
    };
    const onCancel = () => finish(cancelValue);
    const onKey = (event) => {
      if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        finish(cancelValue);
      }
    };

    promptForm.addEventListener("submit", onSubmit);
    promptForm.addEventListener("keydown", onKey);
    promptCancel.addEventListener("click", onCancel);
  });
}

export function askText(title, initial = "") {
  return showPrompt({ title, value: initial });
}

export function askConfirm(title, message, okLabel = t("确定"), danger = false) {
  return showPrompt({ title, message, okLabel, danger });
}

export function askSecret(title, message = "") {
  return showPrompt({ title, message, value: "", secret: true });
}

export function askLine(title, message = "", value = "") {
  return showPrompt({ title, message, value, secret: false });
}
