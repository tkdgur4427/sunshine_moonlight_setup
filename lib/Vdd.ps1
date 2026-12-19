# Vdd.ps1 — Virtual Display Driver 다운로드, 인증서 등록, 드라이버 설치.
#
# 참고: itsmikethetech/Virtual-Display-Driver 의 릴리스 구조는 버전마다 조금씩
# 다르므로 이 모듈은 가능한 여러 패턴(MttVDD / IddSampleDriver)을 모두 시도한다.

$Script:VddRepo       = 'itsmikethetech/Virtual-Display-Driver'
# 자동화 친화 마지막 버전 — 디바이스 생성 즉시 UMDF 가 시작되어 가상 모니터가 뜸.
# 25.x 부터는 VDD Control GUI 가 백그라운드에서 동작해야 하므로 헤드리스 자동화 불가.
$Script:VddDefaultTag = '24.12.24'

function Get-VddLatestRelease {
    [CmdletBinding()]
    param([string]$Tag)

    $headers = @{ 'User-Agent' = 'sunshine-setup/1.0' }
    if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "token $($env:GITHUB_TOKEN)" }

    if ($Tag) {
        $url = "https://api.github.com/repos/$Script:VddRepo/releases/tags/$Tag"
    } else {
        $url = "https://api.github.com/repos/$Script:VddRepo/releases/latest"
    }
    Write-Log "GitHub API 조회: $url"
    return Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 60
}

function Select-VddAsset {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Release)

    $assets = @($Release.assets | Where-Object { $_.name -match '\.zip$' })
    if (-not $assets -or $assets.Count -eq 0) {
        throw "VDD 릴리스 $($Release.tag_name) 에서 zip 자산을 찾을 수 없습니다."
    }

    # 1. ARM64 자산 제외 (이 머신이 ARM64 인 경우만 ARM64 선택)
    $archTokens = Get-MachineArchTokens
    $isArm64 = $archTokens[0] -eq 'ARM64'
    $archFilter = if ($isArm64) {
        { param($n) $n -match 'ARM64|arm64|Aarch64' }
    } else {
        { param($n) $n -notmatch 'ARM64|arm64|Aarch64' }
    }
    $candidates = $assets | Where-Object { & $archFilter $_.name }
    if ($candidates.Count -eq 0) { $candidates = $assets }

    # 2. HDR/debug/src/audio 변형보다 일반 버전 우선
    $preferred = $candidates | Where-Object { $_.name -notmatch 'HDR|debug|src|Audio|VAD' }
    if (-not $preferred) { $preferred = $candidates }

    # 3. 'signed' 또는 'Driver' 가 있는 것을 우선 (드라이버 본체)
    $signed = $preferred | Where-Object { $_.name -match 'Signed|Driver' }
    if ($signed) { $preferred = $signed }

    return $preferred | Select-Object -First 1
}

function Test-VddDeviceInstalled {
    # MttVDD / IddSampleDriver HardwareID 만 신뢰 — FriendlyName 'Virtual Display' 는
    # Parsec 등 다른 가상 디스플레이도 매칭되므로 사용 안 함.
    $devs = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
        $_.HardwareID -match 'MttVDD|IddSampleDriver'
    }
    return [bool]$devs
}

function Install-VddCertificates {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$ExtractedDir,
        [Parameter(Mandatory)] $Ctx
    )
    $cers = Get-ChildItem -Path $ExtractedDir -Recurse -Filter *.cer -ErrorAction SilentlyContinue
    if (-not $cers) {
        Write-Log "릴리스 내 .cer 파일이 없습니다. (이미 정식 서명된 드라이버일 가능성)" 'WARN'
        return
    }
    foreach ($cer in $cers) {
        if (Test-IsDryRun $Ctx) {
            Write-Log "[DryRun] Import-Certificate $($cer.FullName) -> TrustedPublisher, Root"
            continue
        }
        foreach ($store in @('TrustedPublisher','Root')) {
            try {
                Import-Certificate -FilePath $cer.FullName -CertStoreLocation "Cert:\LocalMachine\$store" | Out-Null
                Write-Log "인증서 등록: $($cer.Name) -> LocalMachine\$store"
            } catch {
                Write-Log "인증서 등록 실패 ($($cer.Name) -> $store): $($_.Exception.Message)" 'WARN'
            }
        }
    }
}

function Get-MachineArchTokens {
    <#
    .SYNOPSIS
        현재 머신 아키텍처에 대응하는 폴더명 토큰 (우선순위 순).
        VDD 릴리스는 SignedDrivers/{ARM64,x86,x64}/ 식으로 분기되어 있고
        x86 폴더가 사실상 x64 INF 인 경우가 있어 둘 다 후보로 둔다.
    #>
    $arch = $env:PROCESSOR_ARCHITECTURE
    switch -Regex ($arch) {
        'ARM64' { return @('ARM64','arm64','Aarch64') }
        'AMD64' { return @('x64','amd64','x86') }       # x86 도 fallback (실제 x64 INF 인 경우)
        'x86'   { return @('x86','win32') }
        default { return @('x64','x86','ARM64') }
    }
}

function Find-VddInfFile {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$ExtractedDir)

    $infs = @(Get-ChildItem -Path $ExtractedDir -Recurse -Filter *.inf -ErrorAction SilentlyContinue)
    if ($infs.Count -eq 0) { return $null }

    # 1. 디스플레이 드라이버 INF 만 (오디오 등 다른 동봉 INF 제외)
    $displayInfs = $infs | Where-Object { $_.Name -match 'MttVDD|IddSampleDriver' }
    if ($displayInfs.Count -eq 0) { $displayInfs = $infs }

    # 2. 머신 아키텍처에 맞는 폴더의 INF 우선 선택
    $archTokens = Get-MachineArchTokens
    foreach ($tok in $archTokens) {
        $hit = $displayInfs | Where-Object {
            $parts = $_.FullName -split '[\\/]'
            $tok -in $parts
        } | Select-Object -First 1
        if ($hit) { return $hit }
    }

    # 3. 매칭 실패 시 첫 번째 디스플레이 INF
    return ($displayInfs | Select-Object -First 1)
}

function Find-Nefconw {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$ExtractedDir)
    # 신 VDD 릴리스는 nefcon 미동봉 — 구 릴리스에는 있을 수 있음.
    return Get-ChildItem -Path $ExtractedDir -Recurse -Include 'nefconw.exe','nefconc.exe' -ErrorAction SilentlyContinue |
        Select-Object -First 1
}

function Get-NefconAsset {
    <#
    .SYNOPSIS
        nefarius/nefcon 의 최신 릴리스에서 현재 머신용 nefconw.exe 다운로드.
    .OUTPUTS
        다운로드된 nefconw.exe 의 경로
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$DestDir)

    $exePath = Join-Path $DestDir 'nefconw.exe'
    if (Test-Path $exePath) { return $exePath }

    $headers = @{ 'User-Agent' = 'sunshine-setup/1.0' }
    if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "token $($env:GITHUB_TOKEN)" }
    $url = 'https://api.github.com/repos/nefarius/nefcon/releases/latest'
    Write-Log "nefcon 릴리스 조회: $url"
    $rel = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 60

    # nefcon 릴리스는 보통 nefcon_v*.zip 단일 자산. 안에 nefconw.exe + nefconc.exe + dll 들.
    $asset = $rel.assets | Where-Object { $_.name -match '^nefcon.*\.zip$' } | Select-Object -First 1
    if (-not $asset) {
        $asset = $rel.assets | Where-Object { $_.name -match 'nefcon' } | Select-Object -First 1
    }
    if (-not $asset) {
        throw "nefcon 릴리스에서 zip 자산을 찾지 못했습니다 (assets: $(($rel.assets.name) -join ', '))."
    }
    Write-Log "nefcon 자산 선택: $($asset.name)"

    if (-not (Test-Path $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
    $tmp = Join-Path $env:TEMP $asset.name
    if (Test-Path $tmp) { Remove-Item $tmp -Force }
    Invoke-Download -Url $asset.browser_download_url -Destination $tmp

    if ($asset.name -match '\.zip$') {
        $extract = Join-Path $env:TEMP "nefcon-extract-$PID"
        if (Test-Path $extract) { Remove-Item $extract -Recurse -Force }
        Expand-Archive -Path $tmp -DestinationPath $extract -Force

        # 머신 아키텍처에 맞는 nefconw 선택 (nefcon zip 은 ARM64/x64/x86 폴더 분기)
        $archTokens = Get-MachineArchTokens
        $candidates = Get-ChildItem -Path $extract -Recurse -Filter 'nefconw.exe' -ErrorAction SilentlyContinue
        $picked = $null
        foreach ($tok in $archTokens) {
            $picked = $candidates | Where-Object {
                ($_.FullName -split '[\\/]') -contains $tok
            } | Select-Object -First 1
            if ($picked) { break }
        }
        if (-not $picked) { $picked = $candidates | Select-Object -First 1 }
        if (-not $picked) {
            throw "nefcon zip 에서 nefconw.exe 를 찾지 못함 ($extract)"
        }
        # 의존 dll 도 같은 경로에 있을 수 있으니 nefconw 가 있는 폴더 통째로 복사
        $srcDir = Split-Path -Parent $picked.FullName
        Get-ChildItem -Path $srcDir -File | ForEach-Object {
            Copy-Item $_.FullName -Destination (Join-Path $DestDir $_.Name) -Force
        }
        Remove-Item $extract -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    } else {
        Copy-Item $tmp -Destination $exePath -Force
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }

    if (-not (Test-Path $exePath)) {
        throw "nefconw.exe 가 $DestDir 에 배치되지 않았습니다."
    }
    return $exePath
}

function Install-VddDriverPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$InfPath,
        [Parameter(Mandatory)] $Ctx
    )
    if (Test-IsDryRun $Ctx) {
        Write-Log "[DryRun] pnputil /add-driver `"$InfPath`" /install"
        return
    }
    Write-Log "드라이버 패키지 등록: $InfPath"
    # pnputil 은 변경 없음=259, 성공=0
    $code = Invoke-Native -FilePath 'pnputil.exe' `
        -ArgumentList @('/add-driver', "`"$InfPath`"", '/install') `
        -AllowedExitCodes @(0, 259, 3010) `
        -NoThrow
    Write-Log "pnputil 종료 코드: $code"
}

function Install-VddRootDevice {
    <#
    .SYNOPSIS
        nefconw 를 사용해 root-enumerated 가상 디바이스 노드 생성.
        이미 디바이스가 존재하면 스킵.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$NefconwPath,
        [Parameter(Mandatory)] $Ctx
    )
    if (Test-VddDeviceInstalled) {
        Write-Log "VDD 디바이스가 이미 등록되어 있어 root device 생성을 생략합니다."
        return
    }
    if (Test-IsDryRun $Ctx) {
        Write-Log "[DryRun] nefconw --create-device-node ..."
        return
    }

    # MttVDD 와 IddSampleDriver 두 패턴을 순차 시도
    $attempts = @(
        @('--create-device-node','--class-name','Display','--class-guid','{4d36e968-e325-11ce-bfc1-08002be10318}','--hardware-id','Root\MttVDD'),
        @('--create-device-node','--class-name','Display','--class-guid','{4d36e968-e325-11ce-bfc1-08002be10318}','--hardware-id','Root\IddSampleDriver')
    )
    foreach ($a in $attempts) {
        $code = Invoke-Native -FilePath $NefconwPath -ArgumentList $a -AllowedExitCodes @(0,1,2,3) -NoThrow
        if (Test-VddDeviceInstalled) {
            Write-Log "VDD 디바이스 등록 확인 (HardwareID: $($a[-1]))"
            return
        }
        Write-Log "nefconw 시도 ($($a[-1])) 실패 또는 디바이스 미감지 (exit=$code)" 'WARN'
    }
    Write-Log "모든 HardwareID 시도가 실패했습니다. 드라이버는 등록되었으나 디바이스가 자동 추가되지 않았습니다." 'WARN'
    Write-Log "수동 추가: 장치 관리자 -> 동작 -> 레거시 하드웨어 추가 -> 'MttVDD' 또는 'IddSampleDriver' 선택" 'WARN'
}

function Set-VddMonitorIdle {
    <#
    .SYNOPSIS
        VDD 모니터를 데스크톱에서 분리(비활성)해 "대기 상태" 로 만든다.
    .DESCRIPTION
        VDD 24.12.24 는 install 직후 자동으로 가상 모니터를 데스크톱에 부착한다.
        이 상태로 setup 을 끝내면 이미 띄워져 있던 다른 IDD (예: Parsec VDA) 의
        모니터가 분리되거나 데스크톱 구성이 흐트러지는 부작용이 생긴다.

        의도한 런타임 흐름은 do.ps1 가 Sunshine 접속 시점에 모니터를 활성화하고
        undo.ps1 가 종료 시 비활성화하는 것이므로, setup 종료 시점에는 VDD 모니터가
        비활성 상태여야 한다. 본 함수는 MultiMonitorTool /disable 로 어댑터는 켜둔
        채 모니터만 분리한다 (do.ps1 의 Find-VirtualMonitor 는 비활성 모니터도
        목록에서 찾을 수 있어야 하므로 어댑터 자체를 disable 하지 않는다).

        안전장치: VDD 외 활성 디스플레이가 하나도 없으면 (헤드리스 환경) 비활성화를
        건너뛴다. 그렇지 않으면 데스크톱이 완전히 사라진다.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ctx)

    if (Test-IsDryRun $Ctx) {
        Write-Log "[DryRun] VDD 모니터를 비활성(대기) 상태로 전환"
        return
    }

    $mmt = Join-Path $Ctx.ToolsRoot 'MultiMonitorTool.exe'
    if (-not (Test-Path $mmt)) {
        Write-Log "MultiMonitorTool 미배치 — VDD 대기 상태 전환 건너뜀" 'WARN'
        return
    }

    # 모니터 enumerate
    $tmp = Join-Path $env:TEMP "vdd-idle-$PID.csv"
    if (Test-Path $tmp) { Remove-Item $tmp -Force }
    Start-Process -FilePath $mmt -ArgumentList @('/scomma', "`"$tmp`"") -Wait -WindowStyle Hidden | Out-Null
    Start-Sleep -Milliseconds 500
    if (-not (Test-Path $tmp)) {
        Write-Log "MultiMonitorTool /scomma 출력 실패 — VDD 대기 전환 건너뜀" 'WARN'
        return
    }
    $rows = Import-Csv $tmp
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue

    $isVdd = {
        param($m)
        ($m.'Monitor Name' -and $m.'Monitor Name' -match 'VDD by MTT|Virtual Display') -or
        ($m.'Monitor ID'   -and $m.'Monitor ID'   -match '^MONITOR\\(MTT|IDD)')
    }
    $vddMon = $rows | Where-Object { & $isVdd $_ } | Select-Object -First 1
    if (-not $vddMon) {
        Write-Log "VDD 모니터가 MMT 목록에 없음 — 이미 분리된 상태로 간주" 'INFO'
        return
    }
    if ($vddMon.Active -ne 'Yes') {
        Write-Log "VDD 모니터 이미 비활성 상태"
        return
    }

    $otherActive = $rows | Where-Object { $_.Active -eq 'Yes' -and -not (& $isVdd $_) }
    if (-not $otherActive) {
        Write-Log "VDD 외 활성 디스플레이가 없어 대기 상태 전환 건너뜀 (헤드리스 환경 가정 — do.ps1 이 첫 접속 시 활성화)" 'WARN'
        return
    }

    $key = if ($vddMon.'Monitor ID') { $vddMon.'Monitor ID' } else { $vddMon.Name }
    Write-Log "VDD 모니터 비활성(대기) 전환: $($vddMon.'Monitor Name') ($key)"
    Start-Process -FilePath $mmt -ArgumentList @('/disable', "`"$key`"") -Wait -WindowStyle Hidden | Out-Null
    Start-Sleep -Milliseconds 500
}

function Get-VddSettingsGpu {
    <#
    .SYNOPSIS
        vdd_settings.xml 의 <friendlyname> 값. 없으면 $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    $m = [regex]::Match([System.IO.File]::ReadAllText($Path), '<friendlyname>([^<]*)</friendlyname>')
    if (-not $m.Success) { return $null }
    return [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value)
}

function Update-VddSettingsGpu {
    <#
    .SYNOPSIS
        vdd_settings.xml 의 <friendlyname> (VDD 가 가상 화면을 그릴 GPU) 을 바꾼다.
        바뀌었으면 $true, 이미 그 값이면 $false. 파일의 BOM 유무는 그대로 둔다.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$GpuName
    )
    $bytes  = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text   = [System.IO.File]::ReadAllText($Path)
    $m = [regex]::Match($text, '<friendlyname>[^<]*</friendlyname>')
    if (-not $m.Success) {
        throw "vdd_settings.xml 에 <friendlyname> 항목이 없습니다: $Path"
    }
    $want = '<friendlyname>' + [System.Security.SecurityElement]::Escape($GpuName) + '</friendlyname>'
    if ($m.Value -eq $want) { return $false }
    $new = $text.Substring(0, $m.Index) + $want + $text.Substring($m.Index + $m.Length)
    [System.IO.File]::WriteAllText($Path, $new, (New-Object System.Text.UTF8Encoding($hasBom)))
    return $true
}

function Restart-VddDevice {
    <#
    .SYNOPSIS
        VDD 장치를 껐다 켜서 vdd_settings.xml 을 다시 읽게 한다.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ctx)
    $devs = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -match 'MttVDD|IddSampleDriver' })
    if ($devs.Count -eq 0) {
        Write-Log "VDD 장치가 없어 다시 켜기를 건너뜀 (재부팅하면 새 설정으로 뜹니다)" 'WARN'
        return
    }
    foreach ($d in $devs) {
        Write-Log "VDD 장치 다시 켜기: $($d.InstanceId)"
        Disable-PnpDevice -InstanceId $d.InstanceId -Confirm:$false -ErrorAction Stop
        Start-Sleep -Seconds 2
        Enable-PnpDevice -InstanceId $d.InstanceId -Confirm:$false -ErrorAction Stop
    }
    Start-Sleep -Seconds 3
}

function Set-VddRenderGpu {
    <#
    .SYNOPSIS
        VDD 가 가상 화면을 그릴 GPU 를 Sunshine 인코더와 같은 GPU 로 고정한다.
    .DESCRIPTION
        그래픽이 두 개인 노트북 (예: AMD 내장 + NVIDIA) 에서 vdd_settings.xml 의 기본값
        'default' 는 VDD 를 NVIDIA 에 붙인다. Sunshine 이 다른 GPU 의 인코더를 쓰면
        (예: 내장 화면이 붙은 AMD 의 hevc_amf) 접속하자마자 "mode not supported" 로
        인코더가 실패하고, Moonlight 는 이것을 "UDP 포트가 막혔다" 는 오류로 보여 준다.
        VDD 가 NVIDIA 에 붙으면 스트리밍 중 NVIDIA 가 계속 깨어 있어 팬도 커진다.
        이 함수는 VDD 를 $Ctx.Gpu (인코더를 고른 그 GPU) 에 붙인다.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ctx)

    if (-not $Ctx.Gpu) {
        Write-Log "고른 GPU 가 없어 VDD 의 GPU 는 기본값으로 둡니다." 'WARN'
        return
    }
    $gpuName = $Ctx.Gpu.Name

    # 드라이버는 VDD 폴더 맨 위의 vdd_settings.xml 을 읽는다. 없으면 압축 안쪽 것을 쓴다.
    $settings = Join-Path $Ctx.VddRoot 'vdd_settings.xml'
    if (-not (Test-Path $settings)) {
        $found = Get-ChildItem -Path $Ctx.VddRoot -Recurse -Filter 'vdd_settings.xml' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $settings = $found.FullName }
    }
    if (Test-IsDryRun $Ctx) {
        Write-Log "[DryRun] $settings 의 <friendlyname> 을 '$gpuName' 으로 · VDD 장치 다시 켜기"
        return
    }
    if (-not (Test-Path $settings)) {
        Write-Log "vdd_settings.xml 을 찾지 못해 VDD 의 GPU 를 고정하지 못했습니다: $($Ctx.VddRoot)" 'WARN'
        return
    }

    $current = Get-VddSettingsGpu -Path $settings
    if ($current -eq $gpuName) {
        Write-Log "VDD 는 이미 '$gpuName' 에서 그립니다: $settings"
        return
    }
    New-BackupCopy -Path $settings | Out-Null
    [void](Update-VddSettingsGpu -Path $settings -GpuName $gpuName)
    Write-Log "VDD 가 그릴 GPU: '$current' -> '$gpuName'"
    Restart-VddDevice -Ctx $Ctx
}

function Register-VddLogonIdleTask {
    <#
    .SYNOPSIS
        로그인할 때 idle.ps1 을 돌리는 예약 작업을 등록한다.
    .DESCRIPTION
        접속이 갑자기 끊기거나 접속 중에 재부팅하면 undo.ps1 이 돌지 못해 VDD 모니터가
        켜진 채 남는다. 그러면 보이지 않는 화면으로 창이 넘어가고 GPU 가 계속 깨어 있다.
        MultiMonitorTool 은 로그인한 사용자의 화면에서만 동작하므로 부팅이 아니라
        로그인 시점에, 데스크톱에 로그인한 그 사용자로 돌린다.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ctx)

    $taskName = 'Sunshine VDD Idle At Logon'
    $idle = Join-Path $Ctx.ToolsRoot 'idle.ps1'
    $user = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName
    if (-not $user) { $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name }

    if (Test-IsDryRun $Ctx) {
        Write-Log "[DryRun] 예약 작업 '$taskName' 등록: $user 로그인 20초 뒤 $idle"
        return
    }

    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$idle`""
    $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user
    $trigger.Delay = 'PT20S'
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
        -Description 'Sunshine 접속이 비정상으로 끝나 켜진 채 남은 VDD 가상 모니터를 로그인할 때 대기 상태로 되돌린다.' -Force | Out-Null
    Write-Log "예약 작업 등록: '$taskName' ($user 로그인 20초 뒤 idle.ps1)"
}

function Invoke-VddInstall {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Ctx)

    if (Test-VddDeviceInstalled) {
        Write-Log "VDD 디바이스가 이미 설치되어 있습니다. 다운로드 단계만 갱신 검사합니다."
    }

    # 1) 릴리스 메타 조회 — 사용자 $env:VDD_TAG 우선, 없으면 자동화 친화 기본 태그.
    $tag = if ($env:VDD_TAG) { $env:VDD_TAG } else { $Script:VddDefaultTag }
    $release = Get-VddLatestRelease -Tag $tag
    Write-Log "VDD 릴리스: $($release.tag_name) ($($release.name))"

    # 2) 자산 다운로드
    $asset = Select-VddAsset -Release $release
    Write-Log "선택된 자산: $($asset.name) ($([int]($asset.size/1KB)) KB)"

    if (-not (Test-Path $Ctx.VddRoot) -and -not (Test-IsDryRun $Ctx)) {
        New-Item -ItemType Directory -Path $Ctx.VddRoot -Force | Out-Null
    }
    $stamp = Join-Path $Ctx.VddRoot ".release-$($release.tag_name)"
    $extractRoot = $Ctx.VddRoot

    if (Test-Path $stamp -PathType Leaf) {
        Write-Log "이미 동일 버전($($release.tag_name)) 추출됨: $extractRoot"
    } elseif (Test-IsDryRun $Ctx) {
        # DryRun 은 받지도 풀지도 않는다 — 풀린 파일이 없으니 이후 INF/nefcon 단계도 계획만 남긴다.
        Write-Log "[DryRun] 다운로드 $($asset.browser_download_url) -> $extractRoot 압축 해제"
        Write-Log "[DryRun] 인증서 등록(.cer 가 있으면) · pnputil /add-driver MttVDD.inf /install · nefconw --create-device-node Root\MttVDD"
        return
    } else {
        $dlPath = Join-Path $env:TEMP "vdd-$($release.tag_name).zip"
        Invoke-Download -Url $asset.browser_download_url -Destination $dlPath
        Write-Log "압축 해제: $dlPath -> $extractRoot"
        # 안전을 위해 전체 비우지 않고 덮어쓰기. 핵심 파일들만 새 버전으로 교체.
        Expand-Archive -Path $dlPath -DestinationPath $extractRoot -Force
        New-Item -ItemType File -Path $stamp -Force | Out-Null
    }

    # 3) 인증서 등록
    Install-VddCertificates -ExtractedDir $extractRoot -Ctx $Ctx

    # 4) INF 식별 후 드라이버 패키지 등록
    $inf = Find-VddInfFile -ExtractedDir $extractRoot
    if (-not $inf) {
        throw "추출된 디렉토리에서 INF 파일을 찾지 못했습니다: $extractRoot"
    }
    Write-Log "INF 식별: $($inf.FullName)"
    Install-VddDriverPackage -InfPath $inf.FullName -Ctx $Ctx

    # 5) Root device 생성 — nefconw 우선 사용, 없으면 nefcon 릴리스에서 다운로드
    $nef = Find-Nefconw -ExtractedDir $extractRoot
    if (-not $nef) {
        Write-Log "VDD 릴리스에 nefconw 미동봉 — nefarius/nefcon 에서 별도 다운로드"
        try {
            $nefPath = Get-NefconAsset -DestDir (Join-Path $Ctx.VddRoot 'tools')
            $nef = Get-Item $nefPath -ErrorAction SilentlyContinue
        } catch {
            Write-Log "nefconw 다운로드 실패: $($_.Exception.Message)" 'WARN'
        }
    }
    if ($nef) {
        Write-Log "nefconw 사용: $($nef.FullName)"
        Install-VddRootDevice -NefconwPath $nef.FullName -Ctx $Ctx
    } else {
        Write-Log "nefconw 사용 불가 — VDD 디바이스 자동 추가 건너뜀." 'WARN'
        Write-Log "수동: 'C:\VirtualDisplayDriver\VDD Control.exe' 를 실행해 한 번 디바이스 추가 후 재실행" 'WARN'
    }

    # 5b) 디바이스 생성 후 드라이버 install 재호출.
    # 첫 pnputil /add-driver /install 시점엔 매칭할 디바이스가 없어 setupapi 가
    # "Unable to find any matching devices" 로 끝나며 UMDF dll 복사 + 서비스 바인딩이 누락된다.
    # 이 경우 디바이스 enum 키의 Service 값이 비어 있고 모니터 자식 노드가 생성되지 않아
    # 디스플레이 설정에 가상 모니터가 보이지 않는다. nefconw 가 디바이스를 만든 후
    # 같은 명령을 다시 호출하면 매칭되어 install 이 완료된다.
    # (이미 install 완료된 시스템에서는 no-op)
    if (Test-VddDeviceInstalled) {
        Write-Log "디바이스 등록 후 드라이버 install 재시도 (UMDF 바인딩 완료 목적)"
        Install-VddDriverPackage -InfPath $inf.FullName -Ctx $Ctx
    }

    # 6) vdd_settings.xml 위치 안내 (사용자가 수동 편집할 수 있도록)
    $settings = Get-ChildItem -Path $extractRoot -Recurse -Filter 'vdd_settings.xml' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($settings) {
        Write-Log "VDD 설정 파일: $($settings.FullName) (해상도 프리셋 편집 가능)"
    }

    # 7) 최종 확인
    if (Test-VddDeviceInstalled) {
        Write-Log "VDD 설치 검증 통과"
    } else {
        Write-Log "VDD 디바이스가 아직 감지되지 않습니다. 재부팅 후 자동 인식될 수 있습니다." 'WARN'
    }
}
