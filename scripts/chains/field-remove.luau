-- R-Peek Chains: ローカル常駐 Field (#studio) を停止し、LaunchAgent・退避バイナリ・ログを完全撤去する。
return {
  id = "field:remove",
  label = "Field Remove",
  description = "ローカル常駐 club-field を停止し、LaunchAgent plist・退避バイナリ・ログを完全撤去する",
  slot = "club-field",
  phases = {
    { id = "remove", label = "Remove", cmd = { "bash", "scripts/chains/field-ctl.sh", "remove" } },
  },
}
