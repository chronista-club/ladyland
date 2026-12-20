-- R-Peek Chains: 稼働中の Ladyland に触れず dist/Ladyland.app を組んで検証する。
return {
  id = "app:build",
  label = "App Build (dist/)",
  description = "稼働中の Ladyland を止めずに dist/Ladyland.app を Release ビルド・署名・バンドル検証する",
  slot = "app-build",
  phases = {
    { id = "build", label = "Build & Sign", cmd = { "bash", "scripts/build-app.sh", "--phase", "build" } },
    { id = "verify", label = "Verify Bundle", cmd = { "bash", "scripts/build-app.sh", "--phase", "verify" } },
  },
}
