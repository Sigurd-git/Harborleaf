"use strict";

// These bounds apply to an individual textarea paint. AI requests and saves
// use every page. Both a single very long line and many short lines are cheap
// to display without allocating a browser layout object for the entire file.
function textPages(text) {
  const pages = [];
  for (let start = 0; start < text.length;) {
    let end = Math.min(start + 32768, text.length);
    if (end < text.length && (/^[\uDC00-\uDFFF]$/.test(text[end]) || (text[end - 1] === "\r" && text[end] === "\n"))) end--;
    let lastBreak = 0, lines = 0;
    const sample = text.slice(start, end);
    for (const match of sample.matchAll(/\r\n|[\r\n]/g)) {
      lastBreak = match.index + match[0].length;
      if (++lines === 256) break;
    }
    if (lastBreak && (lines === 256 || end < text.length)) end = start + lastBreak;
    pages.push(text.slice(start, end));
    start = end;
  }
  return pages.length ? pages : [""];
}

class PagedText {
  constructor(id) {
    this.area = $(id);
    const label = this.area.closest("label");
    const wrapper = element("div", "text-page-field");
    label.replaceWith(wrapper);
    this.nav = element("div", "text-page-controls");
    this.previous = element("button", "quiet", "‹");
    this.next = element("button", "quiet", "›");
    this.previous.type = this.next.type = "button";
    this.page = element("input");
    this.page.type = "number";
    this.page.min = 1;
    this.total = element("span");
    this.nav.append(this.previous, this.page, this.total, this.next);
    wrapper.append(label, this.nav);
    this.previous.onclick = () => this.show(this.index - 1);
    this.next.onclick = () => this.show(this.index + 1);
    this.page.onchange = () => this.show(Number(this.page.value) - 1);
    this.page.onkeydown = event => {
      if (event.key === "Enter") { event.preventDefault(); this.page.blur(); }
    };
    // Reconcile each browser edit while its affected range is still local.
    // Separate edits on this page must keep the untouched line endings between them.
    this.area.addEventListener("input", () => {
      this.pages[this.index] = this.restoreLineEndings(this.area.value);
    });
    if (!this.area.readOnly) this.area.addEventListener("paste", event => {
      const pasted = event.clipboardData?.getData("text/plain");
      if (!pasted) return;
      const before = this.area.value.slice(0, this.area.selectionStart);
      const after = this.area.value.slice(this.area.selectionEnd);
      const normalized = pasted.replace(/\r\n?/g, "\n");
      const merged = this.restoreLineEndings(before + normalized + after);
      const chunks = textPages(merged);
      if (chunks.length === 1) return; // Keep native selection and undo for ordinary pastes.
      event.preventDefault();
      let remaining = before.length + normalized.length, page = this.index;
      this.pages = this.pages.slice(0, page).concat(chunks, this.pages.slice(page + 1));
      for (const chunk of chunks.slice(0, -1)) {
        const length = chunk.replace(/\r\n/g, "\n").length;
        if (remaining <= length) break;
        remaining -= length;
        page++;
      }
      this.show(page);
      this.area.setSelectionRange(remaining, remaining);
    });
    this.load("");
  }

  load(text) {
    this.pages = textPages(text);
    this.newline = text.match(/\r\n|[\r\n]/)?.[0] || "\n";
    this.show(0);
  }

  restoreLineEndings(text) {
    // A textarea normalizes all line endings. Reconstruct the original
    // bytes outside the edited region, even on pages with mixed endings.
    const original = this.pages[this.index];
    const normalized = original.replace(/\r\n?/g, "\n");
    if (normalized === text) return original;
    const common = Math.min(normalized.length, text.length);
    let prefix = 0, suffix = 0;
    while (prefix < common && normalized[prefix] === text[prefix]) prefix++;
    while (suffix < common - prefix && normalized.at(-suffix - 1) === text.at(-suffix - 1)) suffix++;
    function rawOffset(offset) {
      for (const match of original.matchAll(/\r\n/g)) {
        if (match.index >= offset) break;
        offset++;
      }
      return offset;
    }
    const ending = original.match(/\r\n|[\r\n]/)?.[0] || this.newline;
    return original.slice(0, rawOffset(prefix)) +
      text.slice(prefix, text.length - suffix).replaceAll("\n", ending) +
      original.slice(rawOffset(normalized.length - suffix));
  }

  show(index) {
    this.index = Number.isFinite(index) ? Math.max(0, Math.min(Math.floor(index), this.pages.length - 1)) : 0;
    this.area.value = this.pages[this.index];
    this.area.scrollTop = this.area.scrollLeft = 0;
    this.nav.hidden = this.pages.length === 1;
    this.previous.disabled = this.index === 0;
    this.next.disabled = this.index + 1 === this.pages.length;
    const title = this.area.closest("label").querySelector("span").textContent;
    this.previous.setAttribute("aria-label", title + " · " + t("previousPage"));
    this.next.setAttribute("aria-label", title + " · " + t("nextPage"));
    this.page.setAttribute("aria-label", title + " · " + t("pageNumber"));
    this.page.value = this.index + 1;
    this.page.max = this.pages.length;
    this.total.textContent = "/ " + this.pages.length;
  }

  contents() {
    return this.pages.join("");
  }
}

const textPanes = Object.fromEntries(["server-text", "local-text", "merge-text", "ai-text-draft"].map(id => [id, new PagedText(id)]));
