// node browser-extension/make-bookmarklet.mjs — prints the bookmarklet
// (find.js + the send step) as one javascript: URL. Nebula's Add sheet
// carries the same text (LibraryAddSheet.swift, `bookmarklet`).
import { readFileSync } from "fs";
const find = readFileSync(new URL("./chrome/find.js", import.meta.url), "utf8")
  .replace(/^\s*\/\/.*$/gm, "")
  .replace(/if \(typeof module[^\n]*\n/, "");
const code = `(()=>{${find}\nlocation.href=nebulaLink(nebulaFind(document,location.href),location.href);})()`;
process.stdout.write("javascript:" + encodeURIComponent(code.replace(/\n\s*/g, "\n").trim()));
