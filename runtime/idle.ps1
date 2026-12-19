# idle.ps1 — 로그인할 때 VDD 가상 모니터를 대기(분리) 상태로 되돌린다.
#
# 왜: Sunshine 접속이 갑자기 끊기거나 (Moonlight 강제 종료, 네트워크 끊김) 접속 중에
# 재부팅하면 undo.ps1 이 돌지 못해 VDD 모니터가 켜진 채 남는다. VDD 24.12.24 는
# 부팅하면서 모니터를 다시 붙이기도 한다. 그러면 평소에도 보이지 않는 화면이 하나 더
# 생겨 창이 그쪽으로 넘어가고, VDD 를 그리는 GPU 가 계속 깨어 있어 팬이 돈다.
# setup.ps1 이 등록한 로그인 작업이 이 스크립트를 부른다.
#
# 안전장치: VDD 말고 켜진 화면이 없으면 (덮개 닫힘 · 모니터 없음) 아무것도 안 한다.
# 그때 VDD 를 떼면 데스크톱이 통째로 사라진다. 다음 접속의 do.ps1 이 어차피 다시 쓴다.

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

. (Join-Path $PSScriptRoot 'helpers\display-utils.ps1')

Write-RuntimeLog "============================================================"
Write-RuntimeLog "idle.ps1 시작 (PID=$PID)"

$cfg = Read-RuntimeConfig

try {
    $mon = Find-VirtualMonitor -Pattern $cfg.virtual_display_match
    if (-not $mon -or $mon.Active -ne 'Yes') {
        Write-RuntimeLog "VDD 모니터가 이미 대기 상태 — 할 일 없음"
        exit 0
    }
    $others = @(Find-OtherActiveMonitors -VirtualPattern $cfg.virtual_display_match)
    if ($others.Count -eq 0) {
        Write-RuntimeLog "VDD 말고 켜진 화면이 없어 그대로 둠 (덮개 닫힘 · 헤드리스)" 'WARN'
        exit 0
    }
    Write-RuntimeLog "VDD 모니터가 켜진 채 남아 있음 — undo.ps1 로 되돌림"
    & (Join-Path $PSScriptRoot 'undo.ps1')
    exit $LASTEXITCODE
}
catch {
    Write-RuntimeLog "idle.ps1 예외: $($_.Exception.Message)" 'ERROR'
    exit 1
}
