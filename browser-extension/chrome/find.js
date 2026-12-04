// Finds what identifies the paper on this page, for Nebula's Add sheet:
// a DOI, arXiv id or ADS bibcode from the page's citation metadata or URL,
// else the page URL and title (Nebula then searches by title).
// Shared by the extension (send.js) and the bookmarklet, and tested by
// test/find.test.mjs.
function nebulaFind(doc, href) {
  const meta = (names) => {
    for (const n of names) {
      const el = doc.querySelector(`meta[name="${n}" i], meta[property="${n}" i]`);
      const v = el && (el.getAttribute("content") || "").trim();
      if (v) return v;
    }
    return "";
  };
  const doiIn = (s) => {
    const m = /10\.\d{4,9}\/[^\s"'<>?#]+/.exec(s || "");
    return m ? m[0].replace(/[.,;)\]]+$/, "").replace(/\/(abstract|full|pdf|meta)$/i, "") : "";
  };
  let u;
  try { u = new URL(href); } catch (e) { u = null; }
  const host = u ? u.hostname : "";
  // arXiv pages: the id is in the path (abs/, pdf/, html/).
  if (/(^|\.)arxiv\.org$/.test(host)) {
    const m = /(\d{4}\.\d{4,5}|[a-z\-]+(?:\.[A-Z]{2})?\/\d{7})(v\d+)?/.exec(u.pathname);
    if (m) return { id: "arXiv:" + m[1] };
  }
  // ADS abstract pages: the bibcode is in the path.
  if (/adsabs\.harvard\.edu$/.test(host)) {
    const m = /\/abs\/([^/?#]+)/.exec(u.pathname);
    if (m) return { id: decodeURIComponent(m[1]) };
  }
  const doi = doiIn(meta(["citation_doi", "dc.identifier", "prism.doi", "bepress_citation_doi", "eprints.id_number"]))
    || doiIn(u && /(^|\.)doi\.org$/.test(host) ? u.pathname : "")
    || doiIn(href);
  if (doi) return { id: doi };
  const arxiv = meta(["citation_arxiv_id"]);
  if (arxiv) return { id: "arXiv:" + arxiv };
  // A journal page without metadata: the first DOI link on it.
  const a = doc.querySelector('a[href*="doi.org/10."]');
  if (a) { const d = doiIn(a.getAttribute("href")); if (d) return { id: d }; }
  const title = meta(["citation_title", "dc.title", "og:title"]) || (doc.title || "").trim();
  return { url: href, title };
}

// The nebula:// link that opens Nebula's Add sheet for what was found.
function nebulaLink(found, href) {
  // encodeURIComponent, not URLSearchParams: a "+" for a space would reach
  // Nebula as a plus sign.
  const parts = [];
  if (found.id) parts.push("id=" + encodeURIComponent(found.id));
  parts.push("url=" + encodeURIComponent(href));
  if (found.title) parts.push("title=" + encodeURIComponent(found.title.slice(0, 300)));
  return "nebula://add?" + parts.join("&");
}

if (typeof module !== "undefined") module.exports = { nebulaFind, nebulaLink };
