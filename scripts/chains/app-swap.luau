-- R-Peek Chains: 裏で dist を組んで検証し終えてから、最後の数秒だけ止めて /Applications を差し替える。
-- 稼働中アプリの quit は swap phase まで送らない（build 中も演奏を止めない）。
return {
  id = "app:swap",
  label = "App Swap (/Applications)",
  description = "裏で dist/Ladyland.app を Release ビルド・署名・検証してから、稼働中アプリを安全終了（終了時保存）→ /Applications 差し替え → 再起動",
  slot = "app-build",
  detached = true,
  phases = {
    { id = "build", label = "Build & Sign", cmd = { "bash", "scripts/build-app.sh", "--phase", "build" } },
    { id = "verify", label = "Verify Bundle", cmd = { "bash", "scripts/build-app.sh", "--phase", "verify" } },
    { id = "swap", label = "Stop & Swap", cmd = { "bash", "scripts/build-app.sh", "--phase", "swap" } },
    { id = "launch", label = "Launch", cmd = { "bash", "scripts/build-app.sh", "--phase", "launch" } },
  },
}
