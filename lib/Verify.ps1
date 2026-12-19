# Verify.ps1 — 설치 후 자가 검증.

function Test-WebEndpoint {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Url, [int]$TimeoutSec = 5)
    try {
        # Sunshine 은 자체 서명 인증서를 쓰므로 SkipCertificateCheck 처럼 동작시켜야 함.
        # PowerShell 5.1 호환: ServicePointManager 콜백.
        if (-not ('TrustAllCertsPolicy' -as [type])) {
            Add-Type -TypeDefinition @"
using System.Net;
using System.Security.Cryptography.X509Certificates;
public class TrustAllCertsPolicy : ICertificatePolicy {
    public bool CheckValidationResult(ServicePoint sp, X509Certificate cert, WebRequest req, int prob) { return true; }
}
"@
        }
        [System.Net.ServicePointManager]::CertificatePolicy = New-Object TrustAllCertsPolicy
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
        $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSec
        return $true
    } catch {
        return $false
    }
}

function Invoke-PostInstallVerify {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ctx)

    $checks = @()

    # 1) Sunshine 프로세스/서비스
    $proc = Get-Process -Name 'sunshine' -ErrorAction SilentlyContinue
    $svc  = Get-Service -Name 'SunshineService' -ErrorAction SilentlyContinue
    $checks += @{
        Name = 'Sunshine 실행 중'
        Pass = ([bool]$proc -or ($svc -and $svc.Status -eq 'Running'))
        Hint = '서비스 시작: Start-Service SunshineService  /  수동 실행 시 작업 표시줄 트레이의 Sunshine 아이콘 확인'
    }

    # 2) 웹 UI 접근 — Sunshine 은 재시작 후 인코더를 전부 시험한 뒤에야 웹 UI 를 연다
    #    (RTX 2070S 실측: 재시작 → UI 까지 약 30초). 한 번만 보면 정상 설치도 FAIL 로 나온다.
    $webOk = $false
    if (-not (Test-IsDryRun $Ctx)) {
        $deadline = (Get-Date).AddSeconds(90)
        while (-not $webOk -and (Get-Date) -lt $deadline) {
            $webOk = Test-WebEndpoint -Url 'https://localhost:47990' -TimeoutSec 5
            if (-not $webOk) { Start-Sleep -Seconds 3 }
        }
    }
    $checks += @{
        Name = '웹 UI (https://localhost:47990) 응답'
        Pass = $webOk
        Hint = '서비스 재시작 후 다시 시도. 방화벽이 localhost 를 막지 않는지 확인.'
    }

    # 3) 가상 디스플레이 디바이스
    $checks += @{
        Name = '가상 디스플레이 디바이스 등록'
        Pass = (Test-VddDeviceInstalled)
        Hint = '재부팅 후 자동 인식되는 경우가 많습니다. 안 되면 장치 관리자에서 수동 추가.'
    }

    # 3b) VDD 가 인코더와 같은 GPU 에서 그리는지 (그래픽이 두 개인 노트북의 접속 실패 원인)
    if ($Ctx.Gpu -and -not $Ctx.SkipVdd) {
        $vddXml = Join-Path $Ctx.VddRoot 'vdd_settings.xml'
        $vddGpu = if (Test-Path $vddXml) { Get-VddSettingsGpu -Path $vddXml } else { $null }
        $checks += @{
            Name = "VDD 가 인코더와 같은 GPU 에서 그림 ($($Ctx.Gpu.Name))"
            Pass = ((Test-IsDryRun $Ctx) -or ($vddGpu -eq $Ctx.Gpu.Name))
            Hint = "$vddXml 의 <friendlyname> 이 '$vddGpu' 입니다. setup.ps1 을 다시 돌리거나 직접 '$($Ctx.Gpu.Name)' 로 고친 뒤 VDD 장치를 껐다 켜세요."
        }
    }

    # 4) Prep Command 스크립트 존재
    $do   = Join-Path $Ctx.ToolsRoot 'do.ps1'
    $undo = Join-Path $Ctx.ToolsRoot 'undo.ps1'
    $checks += @{
        Name = 'do.ps1 / undo.ps1 배치 완료'
        Pass = ((Test-Path $do) -and (Test-Path $undo))
        Hint = "$($Ctx.ToolsRoot) 의 do.ps1 / undo.ps1 존재 여부 확인."
    }

    # 4b) 로그인 때 VDD 를 대기 상태로 되돌리는 작업
    if (-not $Ctx.SkipVdd) {
        $checks += @{
            Name = "로그인 시 VDD 대기 작업 등록 (Sunshine VDD Idle At Logon)"
            Pass = ((Test-IsDryRun $Ctx) -or [bool](Get-ScheduledTask -TaskName 'Sunshine VDD Idle At Logon' -ErrorAction SilentlyContinue))
            Hint = '작업 스케줄러에서 확인하거나 setup.ps1 을 다시 실행.'
        }
    }

    # 5) 방화벽 규칙
    $rules = Get-SunshineFirewallRules
    $checks += @{
        Name = '방화벽 규칙 존재'
        Pass = ([bool]$rules)
        Hint = 'New-NetFirewallRule 로 직접 추가하거나 Sunshine 재설치 시도.'
    }

    # 6) MultiMonitorTool
    $mmt = Join-Path $Ctx.ToolsRoot 'MultiMonitorTool.exe'
    $checks += @{
        Name = 'MultiMonitorTool 배치 완료'
        Pass = (Test-Path $mmt)
        Hint = "$mmt 다운로드/배치 재시도."
    }

    Write-Host ""
    Write-Host "[검증]" -ForegroundColor Cyan
    $allPass = $true
    foreach ($c in $checks) {
        if ($c.Pass) {
            Write-Host ("  [PASS] " + $c.Name) -ForegroundColor Green
            Write-Log  ("VERIFY PASS: " + $c.Name)
        } else {
            $allPass = $false
            Write-Host ("  [FAIL] " + $c.Name) -ForegroundColor Yellow
            Write-Host ("         힌트: " + $c.Hint) -ForegroundColor DarkYellow
            Write-Log  ("VERIFY FAIL: " + $c.Name + " | hint: " + $c.Hint) 'WARN'
        }
    }

    if (-not $allPass) {
        Write-Log "일부 검증 항목이 실패했지만 설치 자체는 계속 사용 가능할 수 있습니다." 'WARN'
    }
}
