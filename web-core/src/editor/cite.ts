/**
 * cite.ts — citation picker (⌘⇧K).
 *
 * Searches the paper library (via the native bridge's `zotero.search`, which
 * now reads ~/Nebula Library and asks Zotero only for keys it lacks),
 * and inserts the chosen item's citekey at the cursor (format decided by the
 * caller: `[@key]` for Markdown, `\autocite{key}` for LaTeX).
 */
import { call, notify } from "./bridge.js";
import { t } from "./i18n.js";

interface ZoteroItem { citekey: string; title: string; authors: string; year: string; }

let overlay: HTMLElement | null = null;
let searchTimer: number | undefined;

export function closeCite(): void {
  overlay?.remove();
  overlay = null;
}

export function openCite(onInsert: (citekey: string) => void): void {
  closeCite();

  const panel = document.createElement("div");
  panel.className = "np-cite";
  panel.style.cssText =
    "position:fixed;top:60px;left:50%;transform:translateX(-50%);width:min(680px,92vw);" +
    "background:#21252b;color:#e6e6e6;border:1px solid #3a3f4b;border-radius:10px;" +
    "box-shadow:0 12px 40px rgba(0,0,0,.5);z-index:9998;padding:14px;font-family:-apple-system,sans-serif";

  const title = document.createElement("div");
  title.textContent = t("插入引用 — 搜尋論文庫 (⌘⇧K)");
  title.style.cssText = "font-weight:600;font-size:13px;margin-bottom:10px;opacity:.8";
  panel.appendChild(title);

  const input = document.createElement("input");
  input.type = "text";
  input.placeholder = t("輸入作者 / 標題 / 關鍵字…");
  input.style.cssText =
    "width:100%;box-sizing:border-box;background:#1b1e24;color:#e6e6e6;border:1px solid #3a3f4b;" +
    "border-radius:6px;padding:8px 10px;font-size:13px";
  panel.appendChild(input);

  const status = document.createElement("div");
  status.style.cssText = "font-size:12px;opacity:.7;margin-top:8px;min-height:16px";
  panel.appendChild(status);

  const list = document.createElement("div");
  list.style.cssText = "margin-top:8px;max-height:320px;overflow:auto";
  panel.appendChild(list);

  let results: ZoteroItem[] = [];

  function insert(item: ZoteroItem): void {
    onInsert(item.citekey);
    closeCite();
  }

  /** Open the paper's figure picker. No citation is inserted here — the
   * figure's own source line already carries `[@key]`, so inserting one too
   * would cite the paper twice. Click the row instead when you want a plain
   * citation. */
  function insertWithFigure(item: ZoteroItem): void {
    notify({ type: "pickFigure", citekey: item.citekey, title: item.title });
    closeCite();
  }

  function render(): void {
    list.innerHTML = "";
    results.forEach((it, i) => {
      const row = document.createElement("div");
      row.style.cssText =
        "padding:8px 10px;border-radius:6px;cursor:pointer;display:flex;align-items:center;gap:8px;" +
        (i === 0 ? "background:#2c313a;" : "");
      const meta = [it.authors, it.year].filter(Boolean).join(" · ");
      const text = document.createElement("div");
      text.style.cssText = "flex:1;min-width:0";
      text.innerHTML =
        `<div style="font-size:13px">${escapeHtml(it.title)}</div>` +
        `<div style="font-size:11px;opacity:.6">${escapeHtml(meta)} — <code>@${escapeHtml(it.citekey)}</code></div>`;
      text.onclick = () => insert(it);
      // 圖 = insert the citation, then pick a figure from this paper's PDF.
      const fig = document.createElement("button");
      fig.textContent = t("插圖");
      fig.title = t("從這篇論文挑一張圖插入");
      fig.style.cssText =
        "flex:none;font-size:11px;padding:3px 9px;border-radius:5px;cursor:pointer;" +
        "border:1px solid #4a5060;background:#2f3542;color:#e6e6e6";
      fig.onclick = (e) => { e.stopPropagation(); insertWithFigure(it); };
      row.appendChild(text);
      row.appendChild(fig);
      list.appendChild(row);
    });
  }

  function search(): void {
    const q = input.value.trim();
    window.clearTimeout(searchTimer);
    if (!q) { results = []; render(); status.textContent = ""; return; }
    status.textContent = t("搜尋中…");
    searchTimer = window.setTimeout(() => {
      call("zotero.search", { query: q })
        .then((res) => {
          results = (res as ZoteroItem[]) ?? [];
          status.textContent = results.length ? `${results.length} ${t("筆結果")}` : t("找不到結果");
          render();
        })
        .catch((err: Error) => {
          status.textContent = t("失敗：") + err.message;
        });
    }, 250);
  }

  input.oninput = search;
  input.onkeydown = (e) => {
    if (e.key === "Enter" && results[0]) insert(results[0]);
    else if (e.key === "Escape") closeCite();
  };

  overlay = panel;
  document.body.appendChild(panel);
  input.focus();
}

function escapeHtml(s: string): string {
  return s.replace(/[&<>"]/g, (c) =>
    ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c] ?? c,
  );
}
