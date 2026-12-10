import { describe, it, expect } from "vitest";
import { imgSrc, refFromImgSrc, setBasePaths, bumpImageVersion } from "../preview.js";

describe("image refs for the crop / rotate sheet", () => {
  it("round-trips a vault ref through the npimg:// URL", () => {
    setBasePaths("/v/notes", "/v");
    for (const ref of ["fig.png", "Assets/圖 1 (a).png", "a&b=c.jpg"]) {
      expect(refFromImgSrc(imgSrc(ref))).toBe(ref);
    }
  });

  it("ignores web and data images", () => {
    expect(refFromImgSrc("https://example.com/x.png")).toBeNull();
    expect(refFromImgSrc("data:image/png;base64,AAAA")).toBeNull();
  });

  it("changes every image URL after an edit, so the preview re-fetches", () => {
    setBasePaths("/v/notes", "/v");
    const before = imgSrc("fig.png");
    bumpImageVersion();
    const after = imgSrc("fig.png");
    expect(after).not.toBe(before);
    expect(refFromImgSrc(after)).toBe("fig.png");
  });
});
