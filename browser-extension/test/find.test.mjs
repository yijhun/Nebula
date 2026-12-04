// node browser-extension/test/find.test.mjs — checks what the extension
// finds on typical pages (fake documents, no browser needed).
import { createRequire } from "module";
const require = createRequire(import.meta.url);
const { nebulaFind, nebulaLink } = require("../chrome/find.js");

function page({ metas = {}, links = [], title = "" } = {}) {
  return {
    title,
    querySelector(sel) {
      let m = /^meta\[name="([^"]+)" i\]/.exec(sel);
      if (m) {
        const k = Object.keys(metas).find((n) => n.toLowerCase() === m[1].toLowerCase());
        return k ? { getAttribute: () => metas[k] } : null;
      }
      if (sel.startsWith('a[href*="doi.org/10."]')) {
        const h = links.find((l) => l.includes("doi.org/10."));
        return h ? { getAttribute: () => h } : null;
      }
      return null;
    },
  };
}

let failed = 0;
function check(got, want, what) {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  console.log(`  ${ok ? "PASS" : "FAIL"}  ${what}${ok ? "" : ` (got ${JSON.stringify(got)})`}`);
  if (!ok) failed++;
}

check(nebulaFind(page(), "https://arxiv.org/abs/2101.01234v2"), { id: "arXiv:2101.01234" }, "arXiv abstract page");
check(nebulaFind(page(), "https://arxiv.org/pdf/astro-ph/0108022"), { id: "arXiv:astro-ph/0108022" }, "old-style arXiv PDF");
check(nebulaFind(page(), "https://ui.adsabs.harvard.edu/abs/2030ApJ...999....1Q/abstract"), { id: "2030ApJ...999....1Q" }, "ADS abstract page");
check(nebulaFind(page({ metas: { citation_doi: "10.3847/1538-4357/abc123" } }), "https://iopscience.iop.org/article/x"),
      { id: "10.3847/1538-4357/abc123" }, "journal page with citation_doi");
check(nebulaFind(page({ metas: { "DC.Identifier": "doi:10.1051/0004-6361/202000001" } }), "https://www.aanda.org/articles/x"),
      { id: "10.1051/0004-6361/202000001" }, "Dublin Core identifier");
check(nebulaFind(page(), "https://academic.oup.com/mnras/article/doi/10.1093/mnras/stab123/6000000"),
      { id: "10.1093/mnras/stab123/6000000" }, "DOI in the page URL");
check(nebulaFind(page({ links: ["https://doi.org/10.1111/j.1365-2966.2010.16753.x"] }), "https://example.org/paper"),
      { id: "10.1111/j.1365-2966.2010.16753.x" }, "first DOI link on a page without metadata");
check(nebulaFind(page({ title: "A paper about disks" }), "https://example.org/blog"),
      { url: "https://example.org/blog", title: "A paper about disks" }, "no identifier: URL and title");
check(nebulaLink({ id: "10.1/x y" }, "https://e.org/a?b=1"), "nebula://add?id=10.1%2Fx%20y&url=https%3A%2F%2Fe.org%2Fa%3Fb%3D1",
      "the link encodes the identifier and page");
// Nebula's copy of the bookmarklet must be the one generated from find.js.
import { execFileSync } from "child_process";
import { readFileSync } from "fs";
const made = execFileSync("node", [new URL("../make-bookmarklet.mjs", import.meta.url).pathname]).toString();
const swift = readFileSync(new URL("../../apple/Notepro/Reader/Bookmarklet.swift", import.meta.url), "utf8");
check(swift.includes(`#"${made}"#`), true, "Nebula's bookmarklet matches find.js (run make-bookmarklet.mjs if not)");
console.log(failed ? `\n${failed} FAILED` : "\nfind.js tests passed.");
process.exit(failed ? 1 : 0);
