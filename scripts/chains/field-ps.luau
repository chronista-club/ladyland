-- R-Peek Chains: ローカル常駐 Field (#studio @ [::1]:7879) の稼働状態・PID・代 (life) を確認する。
return {
  id = "field:ps",
  label = "Field Status",
  description = "ローカル常駐 club-field (#studio @ [::1]:7879) の稼働状態・PID・代 (life) を表示する",
  slot = "club-field",
  phases = {
    { id = "ps", label = "Status", cmd = { "bash", "scripts/chains/field-ctl.sh", "ps" } },
  },
}
