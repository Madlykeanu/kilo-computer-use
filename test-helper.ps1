$h = "$env:USERPROFILE\.config\kilo\computer-use\helper.ps1"
$out = "$env:TEMP\kilo\cu-test-helper.json"
$shot = "$env:TEMP\kilo\cu-test-helper.png"

function Run-Helper($action, $params) {
  $paramsJson = $params | ConvertTo-Json -Compress
  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $h `
    -Action $action -ParamsJson $paramsJson -OutFile $out -ShotFile $shot | Out-Null
  return (Get-Content $out -Raw | ConvertFrom-Json)
}

Write-Host "=== list_windows ==="
$r = Run-Helper "list_windows" @{}
$r.windows | Format-Table -AutoSize

Write-Host "=== get_window_state by pid:class (first CabinetWClass window) ==="
$target = $r.windows | Where-Object { $_.class -eq "CabinetWClass" } | Select-Object -First 1
if (-not $target) { $target = $r.windows | Select-Object -First 1 }
Write-Host "target id: $($target.id) '$($target.name)'"
$st = Run-Helper "get_window_state" @{ window_id = $target.id; include_text = $true; include_screenshot = $true }
Write-Host "ok=$($st.ok) window='$($st.window.name)' [$($st.window.class)] id=$($st.window.id) elements=$($st.element_count) truncated=$($st.truncated)"
Write-Host "screenshot: $($st.screenshot.width)x$($st.screenshot.height) file=$((Get-Item $shot).Length) bytes"
Write-Host "--- first 6 tree lines ---"
($st.tree -split "`n" | Select-Object -First 6)

Write-Host "=== get_window_state by app name ==="
$st2 = Run-Helper "get_window_state" @{ app = $target.name; include_text = $true; include_screenshot = $false }
Write-Host "ok=$($st2.ok) window='$($st2.window.name)' id=$($st2.window.id) elements=$($st2.element_count)"
