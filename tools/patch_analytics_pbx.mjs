import crypto from "crypto";
import fs from "fs";

const PBX = "ScreenRecPro.xcodeproj/project.pbxproj";
let text = fs.readFileSync(PBX, "utf8");
const oid = (...parts) =>
  crypto.createHash("md5").update(parts.join("/")).digest("hex").slice(0, 24).toUpperCase();

const file = "ScreenRecPro/Analytics/AppAnalytics.swift";
const ref = oid("ref", file);
const bf = oid("bf-src", "ScreenRecPro", file);
const analyticsGroup = "A4E2C31C27BA3F3DA7BEEFB4";

if (!text.includes(ref)) {
  text = text.replace(
    "/* End PBXFileReference section */",
    `\t\t${ref} = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = AppAnalytics.swift; sourceTree = "<group>"; };\n/* End PBXFileReference section */`,
  );
}
if (!text.includes(bf)) {
  text = text.replace(
    "/* End PBXBuildFile section */",
    `\t\t${bf} = {isa = PBXBuildFile; fileRef = ${ref}; };\n/* End PBXBuildFile section */`,
  );
}
text = text.replace(
  new RegExp(`(${analyticsGroup} = \\{isa = PBXGroup; children = \\()([^)]*)(\\); path = Analytics;)`),
  (full, a, mid, c) => (mid.includes(ref) ? full : `${a}${ref}, ${mid}${c}`),
);
text = text.replace(
  /(38D5C74DA8AC564663DE3B3C = \{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = \()([^)]+)(\); runOnlyForDeploymentPostprocessing = 0; \};)/,
  (full, a, mid, c) => (mid.includes(bf) ? full : `${a}${mid}${bf}, ${c}`),
);

fs.writeFileSync(PBX, text);
console.log("patched AppAnalytics", { ref, bf });
