-- R-Peek Chains: ローカル常駐 Field (#studio) を一時停止する（退避バイナリは残すため次回 field:up が即復帰）。
return {
  id = "field:down",
  label = "Field Down",
  description = "ローカル常駐 club-field (#studio) を停止する（退避バイナリとログは温存）",
  slot = "club-field",
  phases = {
    { id = "down", label = "Down", cmd = { "bash", "scripts/chains/field-ctl.sh", "down" } },
  },
}
