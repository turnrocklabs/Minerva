import { describe, test, expect } from "bun:test";
import { join } from "path";
import { assetsDirFor } from "../src/icons";

describe("icon assets location", () => {
  test("resolves to the plugin folder's assets beside bin/", () => {
    const plugin = join("/plugins", "com.minerva.streamdeck.sdPlugin");
    expect(assetsDirFor(join(plugin, "bin", "minerva-plugin-mac"))).toBe(join(plugin, "assets"));
  });
});
