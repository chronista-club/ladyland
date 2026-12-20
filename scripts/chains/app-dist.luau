-- R-Peek Chains: 署名・公証の資格をビルド前に確かめてから、公証 + staple + 署名付き DMG まで作る。
return {
  id = "app:dist",
  label = "App Dist (Notarize & DMG)",
  description = "Developer ID 署名と公証資格を事前確認し、dist/Ladyland.app のビルド・公証・staple・署名付き DMG 生成まで行う",
  slot = "app-build",
  detached = true,
  phases = {
    { id = "preflight", label = "Preflight", cmd = { "bash", "scripts/build-app.sh", "--phase", "preflight-dist" } },
    { id = "build", label = "Build & Sign", cmd = { "bash", "scripts/build-app.sh", "--phase", "build" } },
    { id = "verify", label = "Verify Bundle", cmd = { "bash", "scripts/build-app.sh", "--phase", "verify" } },
    { id = "notarize-dmg", label = "Notarize & DMG", cmd = { "bash", "scripts/build-app.sh", "--phase", "dist" } },
  },
}
