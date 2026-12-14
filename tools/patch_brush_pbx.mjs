import crypto from "crypto";
import fs from "fs";

const PBX = "ScreenRecPro.xcodeproj/project.pbxproj";
let text = fs.readFileSync(PBX, "utf8");
const oid = (...parts) =>
  crypto.createHash("md5").update(parts.join("/")).digest("hex").slice(0, 24).toUpperCase();

const file = "ScreenRecPro/Brush/BrushCanvasView.swift";
const ref = oid("ref", file);
const bf = oid("bf-src", "ScreenRecPro", file);
const group = oid("group", "ScreenRecPro/Brush");

if (!text.includes(ref)) {
  text = text.replace(
    "/* End PBXFileReference section */",
    `\t\t${ref} = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = BrushCanvasView.swift; sourceTree = "<group>"; };\n/* End PBXFileReference section */`,
  );
}
if (!text.includes(bf)) {
  text = text.replace(
    "/* End PBXBuildFile section */",
    `\t\t${bf} = {isa = PBXBuildFile; fileRef = ${ref}; };\n/* End PBXBuildFile section */`,
  );
}
if (!text.includes(group)) {
  text = text.replace(
    "/* End PBXGroup section */",
    `\t\t${group} = {isa = PBXGroup; children = (${ref}, ); path = Brush; sourceTree = "<group>"; };\n/* End PBXGroup section */`,
  );
}
text = text.replace(
  /(242C64E87529E9048A1EF9B2 = \{isa = PBXGroup; children = \()/,
  (full, a) => (full.includes(group) ? full : `${a}${group}, `),
);
text = text.replace(
  /(38D5C74DA8AC564663DE3B3C = \{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = \()([^)]+)(\); runOnlyForDeploymentPostprocessing = 0; \};)/,
  (full, a, mid, c) => (mid.includes(bf) ? full : `${a}${mid}${bf}, ${c}`),
);

fs.writeFileSync(PBX, text);
console.log("patched brush", { ref, bf, group });
