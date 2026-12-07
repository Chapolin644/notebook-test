<#
.SYNOPSIS
    Testa um notebook usado (hardware, bateria, disco, memória, CPU, tela, teclado, etc.)
    e gera um relatório HTML + TXT.

.USAGE
    Abra o PowerShell como ADMINISTRADOR e rode:
        Set-ExecutionPolicy -Scope Process Bypass -Force
        .\Testar-Notebook.ps1

    Opções:
        -SegundosStress 120     Duração do teste de estresse da CPU (padrão 60)
        -SemInterativo          Pula testes que exigem interação (tela, teclado, USB, etc.)
        -Saida "C:\Relatorios"  Pasta de saída (padrão: Área de Trabalho)
#>
[CmdletBinding()]
param(
    [int]$SegundosStress = 60,
    [switch]$SemInterativo,
    [string]$Saida = ([Environment]::GetFolderPath('Desktop'))
)

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ------------------------------------------------------------------ Infra
$Resultados = New-Object System.Collections.ArrayList
$Inicio = Get-Date

function Add-Resultado {
    param([string]$Categoria, [string]$Teste, [ValidateSet('OK','ALERTA','FALHA','INFO','PULADO')][string]$Status, [string]$Detalhe = '')
    [void]$Resultados.Add([pscustomobject]@{ Categoria = $Categoria; Teste = $Teste; Status = $Status; Detalhe = $Detalhe })
    $cor = switch ($Status) { 'OK' {'Green'} 'ALERTA' {'Yellow'} 'FALHA' {'Red'} 'PULADO' {'DarkGray'} default {'Cyan'} }
    Write-Host ("  [{0,-6}] {1}: {2}" -f $Status, $Teste, $Detalhe) -ForegroundColor $cor
}

function Titulo([string]$t) {
    Write-Host ""
    Write-Host ("=" * 70) -ForegroundColor DarkCyan
    Write-Host "  $t" -ForegroundColor White
    Write-Host ("=" * 70) -ForegroundColor DarkCyan
}

function Perguntar([string]$pergunta) {
    if ($SemInterativo) { return $null }
    do { $r = (Read-Host "  $pergunta (S/N)").Trim().ToUpper() } while ($r -notin @('S','N'))
    return ($r -eq 'S')
}

function Testar-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Testar-Admin)) {
    Write-Host "ATENÇÃO: execute como Administrador para obter todos os dados (SMART, bateria, eventos)." -ForegroundColor Yellow
    Start-Sleep 2
}

# C# auxiliar: teste de RAM rápido (padrões e verificação)
Add-Type -TypeDefinition @"
using System;
public static class MemTest {
    public static long Run(int mb) {
        long errors = 0;
        byte[] patterns = new byte[] { 0x00, 0xFF, 0xAA, 0x55 };
        byte[][] blocks = new byte[mb][];
        for (int i = 0; i < mb; i++) blocks[i] = new byte[1024 * 1024];
        foreach (byte p in patterns) {
            for (int i = 0; i < mb; i++) { byte[] b = blocks[i]; for (int j = 0; j < b.Length; j++) b[j] = p; }
            for (int i = 0; i < mb; i++) { byte[] b = blocks[i]; for (int j = 0; j < b.Length; j++) if (b[j] != p) errors++; }
        }
        return errors;
    }
}
"@

# ------------------------------------------------------------------ 1. Identificação
Titulo "1. IDENTIFICAÇÃO DO SISTEMA"
$cs   = Get-CimInstance Win32_ComputerSystem
$bios = Get-CimInstance Win32_BIOS
$os   = Get-CimInstance Win32_OperatingSystem
$cpu  = Get-CimInstance Win32_Processor | Select-Object -First 1
$bb   = Get-CimInstance Win32_BaseBoard

Add-Resultado 'Sistema' 'Fabricante/Modelo' 'INFO' "$($cs.Manufacturer) $($cs.Model)"
Add-Resultado 'Sistema' 'Número de série' 'INFO' $bios.SerialNumber
Add-Resultado 'Sistema' 'BIOS' 'INFO' "$($bios.SMBIOSBIOSVersion) ($($bios.ReleaseDate.ToString('yyyy-MM-dd')))"
Add-Resultado 'Sistema' 'Placa-mãe' 'INFO' "$($bb.Manufacturer) $($bb.Product)"
Add-Resultado 'Sistema' 'Sistema operacional' 'INFO' "$($os.Caption) $($os.OSArchitecture) build $($os.BuildNumber)"
Add-Resultado 'Sistema' 'CPU' 'INFO' "$($cpu.Name.Trim()) - $($cpu.NumberOfCores) núcleos / $($cpu.NumberOfLogicalProcessors) threads"
if ($bios.SerialNumber -match '^(0+|To be filled.*|Default string|System Serial Number|None)$' -or [string]::IsNullOrWhiteSpace($bios.SerialNumber)) {
    Add-Resultado 'Sistema' 'Serial válido' 'ALERTA' 'Serial vazio/genérico - placa pode ter sido trocada ou BIOS adulterada'
}

# ------------------------------------------------------------------ 2. Segurança / licença
Titulo "2. LICENÇA, TPM E SEGURANÇA"
try {
    $lic = Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND Name LIKE 'Windows%'" | Select-Object -First 1
    if ($lic.LicenseStatus -eq 1) { Add-Resultado 'Segurança' 'Windows ativado' 'OK' $lic.Name }
    else { Add-Resultado 'Segurança' 'Windows ativado' 'ALERTA' "Status da licença: $($lic.LicenseStatus)" }
} catch { Add-Resultado 'Segurança' 'Windows ativado' 'INFO' 'Não foi possível verificar' }

try {
    $tpm = Get-Tpm
    if ($tpm.TpmPresent) { Add-Resultado 'Segurança' 'TPM' 'OK' "Presente, pronto: $($tpm.TpmReady)" }
    else { Add-Resultado 'Segurança' 'TPM' 'ALERTA' 'TPM não encontrado' }
} catch { Add-Resultado 'Segurança' 'TPM' 'INFO' 'Não foi possível verificar (precisa de admin)' }

try {
    $sb = Confirm-SecureBootUEFI
    Add-Resultado 'Segurança' 'Secure Boot' ($(if ($sb) {'OK'} else {'INFO'})) "Ativo: $sb"
} catch { Add-Resultado 'Segurança' 'Secure Boot' 'INFO' 'Não suportado (BIOS legada) ou sem permissão' }

try {
    $bl = Get-BitLockerVolume -ErrorAction Stop | Where-Object { $_.ProtectionStatus -eq 'On' }
    if ($bl) { Add-Resultado 'Segurança' 'BitLocker' 'ALERTA' "Criptografia ativa em: $($bl.MountPoint -join ', ') - confirme que a chave foi entregue" }
    else { Add-Resultado 'Segurança' 'BitLocker' 'OK' 'Sem unidades criptografadas' }
} catch { }

try {
    $mdm = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Enrollments\*' -ErrorAction Stop | Where-Object { $_.ProviderID }
    if ($mdm) { Add-Resultado 'Segurança' 'Gerenciamento corporativo (MDM)' 'ALERTA' "Dispositivo registrado em: $($mdm.ProviderID -join ', ')" }
} catch { }

$dom = $cs.PartOfDomain
if ($dom) { Add-Resultado 'Segurança' 'Domínio' 'ALERTA' "Ingressado no domínio $($cs.Domain) - pode haver bloqueios corporativos" }
else      { Add-Resultado 'Segurança' 'Domínio' 'OK' 'Não pertence a domínio' }

# ------------------------------------------------------------------ 3. Memória
Titulo "3. MEMÓRIA RAM"
$mods = Get-CimInstance Win32_PhysicalMemory
$totalGB = [math]::Round(($mods | Measure-Object Capacity -Sum).Sum / 1GB, 1)
foreach ($m in $mods) {
    Add-Resultado 'RAM' "Módulo $($m.DeviceLocator)" 'INFO' ("{0} GB {1} MHz - {2} {3}" -f ($m.Capacity/1GB), $m.Speed, $m.Manufacturer, $m.PartNumber.Trim())
}
Add-Resultado 'RAM' 'Total instalado' 'INFO' "$totalGB GB em $(@($mods).Count) módulo(s)"
if (@($mods).Count -eq 1) { Add-Resultado 'RAM' 'Dual-channel' 'ALERTA' 'Apenas 1 módulo - desempenho gráfico/geral menor' }

$freeMB = [int]($os.FreePhysicalMemory / 1024)
$testMB = [math]::Min(1024, [int]($freeMB * 0.5))
if ($testMB -ge 128) {
    Write-Host "  Testando $testMB MB de RAM com 4 padrões (pode levar alguns segundos)..." -ForegroundColor Gray
    $err = [MemTest]::Run($testMB)
    if ($err -eq 0) { Add-Resultado 'RAM' 'Teste de padrões' 'OK' "$testMB MB testados sem erros" }
    else            { Add-Resultado 'RAM' 'Teste de padrões' 'FALHA' "$err erros detectados!" }
}
Add-Resultado 'RAM' 'Teste completo' 'INFO' 'Para teste profundo rode "mdsched.exe" ou MemTest86 (pendrive)'

# ------------------------------------------------------------------ 4. CPU
Titulo "4. PROCESSADOR (ESTRESSE ${SegundosStress}s)"
function Get-TempCPU {
    try {
        $t = Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop
        $max = ($t | ForEach-Object { ($_.CurrentTemperature / 10) - 273.15 } | Measure-Object -Maximum).Maximum
        return [math]::Round($max, 1)
    } catch { return $null }
}
$tempAntes = Get-TempCPU
$jobs = 1..$cpu.NumberOfLogicalProcessors | ForEach-Object {
    Start-Job -ScriptBlock { param($s) $fim = (Get-Date).AddSeconds($s); $x = 1.0; while ((Get-Date) -lt $fim) { for ($i=0;$i -lt 50000;$i++) { $x = [math]::Sqrt($x * 1.0001 + $i) } } } -ArgumentList $SegundosStress
}
$amostras = @(); $clocks = @(); $tempMax = $tempAntes
$fimStress = (Get-Date).AddSeconds($SegundosStress)
while ((Get-Date) -lt $fimStress) {
    Start-Sleep 3
    $p = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'").PercentProcessorTime
    $c = (Get-CimInstance Win32_Processor | Select-Object -First 1).CurrentClockSpeed
    $t = Get-TempCPU
    if ($t -and $t -gt $tempMax) { $tempMax = $t }
    $amostras += $p; $clocks += $c
    Write-Progress -Activity "Estresse de CPU" -Status ("Uso {0}% | {1} MHz | Temp {2}" -f $p, $c, $(if ($t) {"$t °C"} else {"n/d"})) -PercentComplete ([math]::Min(100, 100 - (($fimStress - (Get-Date)).TotalSeconds / $SegundosStress * 100)))
}
$jobs | Wait-Job -Timeout 10 | Out-Null
$jobs | Remove-Job -Force
Write-Progress -Activity "Estresse de CPU" -Completed

$usoMedio = [math]::Round(($amostras | Measure-Object -Average).Average, 0)
Add-Resultado 'CPU' 'Carga durante o teste' 'INFO' "Uso médio $usoMedio%"
if ($clocks.Count -ge 4) {
    $ini = ($clocks | Select-Object -First 2 | Measure-Object -Average).Average
    $fim = ($clocks | Select-Object -Last 2  | Measure-Object -Average).Average
    $queda = [math]::Round((1 - $fim / [math]::Max($ini,1)) * 100, 0)
    $st = if ($queda -gt 30) {'ALERTA'} else {'OK'}
    Add-Resultado 'CPU' 'Throttling (queda de clock)' $st "Clock inicial $([int]$ini) MHz -> final $([int]$fim) MHz ($queda% de queda). Se alto: pasta térmica seca/cooler sujo"
}
if ($tempMax) {
    $st = if ($tempMax -ge 95) {'FALHA'} elseif ($tempMax -ge 85) {'ALERTA'} else {'OK'}
    Add-Resultado 'CPU' 'Temperatura máxima' $st "$tempMax °C (antes: $tempAntes °C)"
} else {
    Add-Resultado 'CPU' 'Temperatura' 'INFO' 'Sensor não exposto pelo Windows - use HWiNFO64 / Core Temp para medir'
}

# ------------------------------------------------------------------ 5. Discos
Titulo "5. ARMAZENAMENTO"
try {
    $discos = Get-PhysicalDisk
    foreach ($d in $discos) {
        $tam = [math]::Round($d.Size / 1GB, 0)
        $st = if ($d.HealthStatus -eq 'Healthy') {'OK'} elseif ($d.HealthStatus -eq 'Warning') {'ALERTA'} else {'FALHA'}
        Add-Resultado 'Disco' "$($d.FriendlyName) ($($d.MediaType), $tam GB)" $st "Saúde: $($d.HealthStatus) | Operacional: $($d.OperationalStatus)"
        try {
            $r = $d | Get-StorageReliabilityCounter -ErrorAction Stop
            if ($null -ne $r.PowerOnHours)  { Add-Resultado 'Disco' '  Horas ligado' ($(if ($r.PowerOnHours -gt 30000) {'ALERTA'} else {'INFO'})) "$($r.PowerOnHours) h (~$([math]::Round($r.PowerOnHours/24)) dias)" }
            if ($null -ne $r.Wear)          { Add-Resultado 'Disco' '  Desgaste SSD' ($(if ($r.Wear -gt 80) {'FALHA'} elseif ($r.Wear -gt 50) {'ALERTA'} else {'OK'})) "$($r.Wear)% usado" }
            if ($null -ne $r.Temperature)   { Add-Resultado 'Disco' '  Temperatura' ($(if ($r.Temperature -gt 60) {'ALERTA'} else {'OK'})) "$($r.Temperature) °C" }
            if ($null -ne $r.ReadErrorsTotal -or $null -ne $r.WriteErrorsTotal) {
                $e = [int64]($r.ReadErrorsTotal) + [int64]($r.WriteErrorsTotal)
                Add-Resultado 'Disco' '  Erros leitura/escrita' ($(if ($e -gt 0) {'ALERTA'} else {'OK'})) "$e"
            }
        } catch { Add-Resultado 'Disco' '  Contadores SMART' 'INFO' 'Indisponíveis para este disco (use CrystalDiskInfo)' }
    }
} catch { Add-Resultado 'Disco' 'Leitura de discos' 'FALHA' $_.Exception.Message }

# Teste de velocidade
$drive = (Split-Path $env:TEMP -Qualifier)
$livre = (Get-PSDrive ($drive.TrimEnd(':'))).Free
if ($livre -gt 1.5GB) {
    $arq = Join-Path $env:TEMP 'speedtest_nb.bin'
    $tamMB = 512; $buf = New-Object byte[] (4MB); (New-Object Random).NextBytes($buf)
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $fs = New-Object IO.FileStream($arq, 'Create', 'Write', 'None', 4MB, [IO.FileOptions]::WriteThrough)
        for ($i=0; $i -lt ($tamMB/4); $i++) { $fs.Write($buf, 0, $buf.Length) }
        $fs.Flush(); $fs.Close(); $sw.Stop()
        $wr = [math]::Round($tamMB / $sw.Elapsed.TotalSeconds, 0)

        $sw.Restart()
        $fs = New-Object IO.FileStream($arq, 'Open', 'Read', 'None', 4MB, [IO.FileOptions]::SequentialScan)
        while ($fs.Read($buf, 0, $buf.Length) -gt 0) { }
        $fs.Close(); $sw.Stop()
        $rd = [math]::Round($tamMB / $sw.Elapsed.TotalSeconds, 0)
        Remove-Item $arq -Force -ErrorAction SilentlyContinue

        $st = if ($wr -lt 60) {'ALERTA'} else {'OK'}
        Add-Resultado 'Disco' 'Velocidade sequencial' $st "Escrita ~$wr MB/s | Leitura ~$rd MB/s (HDD ≈ 80-150, SSD SATA ≈ 400+, NVMe ≈ 1000+; leitura pode vir de cache)"
    } catch { Add-Resultado 'Disco' 'Velocidade sequencial' 'FALHA' $_.Exception.Message }
} else { Add-Resultado 'Disco' 'Velocidade sequencial' 'PULADO' 'Pouco espaço livre' }

# ------------------------------------------------------------------ 6. Bateria
Titulo "6. BATERIA"
try {
    $bat = Get-CimInstance Win32_Battery
    if (-not $bat) {
        Add-Resultado 'Bateria' 'Presença' 'ALERTA' 'Nenhuma bateria detectada (removida ou morta)'
    } else {
        $proj  = Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction SilentlyContinue | Select-Object -First 1
        $cheia = Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction SilentlyContinue | Select-Object -First 1
        $ciclo = Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount -ErrorAction SilentlyContinue | Select-Object -First 1
        Add-Resultado 'Bateria' 'Carga atual' 'INFO' "$($bat.EstimatedChargeRemaining)% (status $($bat.BatteryStatus))"
        if ($proj -and $cheia -and $proj.DesignedCapacity -gt 0) {
            $saude = [math]::Round($cheia.FullChargedCapacity / $proj.DesignedCapacity * 100, 0)
            $st = if ($saude -lt 50) {'FALHA'} elseif ($saude -lt 70) {'ALERTA'} else {'OK'}
            Add-Resultado 'Bateria' 'Saúde (capacidade real/projeto)' $st "$saude% ($($cheia.FullChargedCapacity) / $($proj.DesignedCapacity) mWh)"
        } else { Add-Resultado 'Bateria' 'Saúde' 'INFO' 'Capacidades não expostas - veja o battery-report.html' }
        if ($ciclo) { Add-Resultado 'Bateria' 'Ciclos de carga' ($(if ($ciclo.CycleCount -gt 800) {'ALERTA'} else {'INFO'})) "$($ciclo.CycleCount)" }
    }
    $relBat = Join-Path $Saida 'battery-report.html'
    powercfg /batteryreport /output "$relBat" 2>&1 | Out-Null
    if (Test-Path $relBat) { Add-Resultado 'Bateria' 'Relatório detalhado' 'INFO' $relBat }
} catch { Add-Resultado 'Bateria' 'Leitura' 'FALHA' $_.Exception.Message }

$onAC = (Get-CimInstance Win32_Battery | Select-Object -First 1).BatteryStatus
if (-not $SemInterativo) {
    $r = Perguntar "Desconecte e reconecte o carregador. O notebook reconheceu a troca de energia"
    if ($r -eq $true)  { Add-Resultado 'Bateria' 'Carregador/conector' 'OK' 'Reconhecimento confirmado pelo operador' }
    if ($r -eq $false) { Add-Resultado 'Bateria' 'Carregador/conector' 'FALHA' 'Não reconheceu - conector DC ou carregador defeituoso' }
}

# ------------------------------------------------------------------ 7. Vídeo / Tela
Titulo "7. VÍDEO E TELA"
Get-CimInstance Win32_VideoController | ForEach-Object {
    $vram = if ($_.AdapterRAM) { "$([math]::Round($_.AdapterRAM/1GB,1)) GB (valor pode ser limitado a 4GB)" } else { 'n/d' }
    Add-Resultado 'Vídeo' $_.Name 'INFO' "Driver $($_.DriverVersion) | VRAM $vram | Resolução $($_.CurrentHorizontalResolution)x$($_.CurrentVerticalResolution)"
    if ($_.ConfigManagerErrorCode -ne 0) { Add-Resultado 'Vídeo' "  $($_.Name)" 'FALHA' "Erro de dispositivo código $($_.ConfigManagerErrorCode)" }
}
if (@(Get-CimInstance Win32_VideoController).Count -ge 2) {
    Add-Resultado 'Vídeo' 'GPU dedicada' 'INFO' 'Notebook com 2 GPUs - teste um jogo/benchmark para confirmar a dedicada'
}

if (-not $SemInterativo) {
    Write-Host "`n  Teste de tela: cores sólidas em tela cheia. Clique/qualquer tecla = próxima cor, ESC = sair." -ForegroundColor Gray
    Write-Host "  Procure: pixels mortos/presos, manchas, vazamento de luz, linhas, amarelado." -ForegroundColor Gray
    Read-Host "  Pressione ENTER para iniciar" | Out-Null
    $form = New-Object Windows.Forms.Form
    $form.FormBorderStyle = 'None'; $form.WindowState = 'Maximized'; $form.TopMost = $true; $form.KeyPreview = $true
    $cores = @('Black','White','Red','Lime','Blue','Gray','Yellow','Cyan','Magenta')
    $script:idx = 0; $form.BackColor = [Drawing.Color]::FromName($cores[0])
    $avancar = { $script:idx++; if ($script:idx -ge $cores.Count) { $form.Close() } else { $form.BackColor = [Drawing.Color]::FromName($cores[$script:idx]) } }
    $form.Add_KeyDown({ if ($_.KeyCode -eq 'Escape') { $form.Close() } else { & $avancar } })
    $form.Add_MouseDown({ & $avancar })
    [void]$form.ShowDialog(); $form.Dispose()

    $r = Perguntar "A tela está livre de pixels mortos, manchas e linhas"
    Add-Resultado 'Vídeo' 'Tela (pixels/manchas)' ($(if ($r) {'OK'} else {'FALHA'})) 'Avaliação visual do operador'
    $r = Perguntar "O brilho aumenta/diminui normalmente (teclas Fn)"
    Add-Resultado 'Vídeo' 'Controle de brilho' ($(if ($r) {'OK'} else {'ALERTA'})) 'Avaliação do operador'
    $r = Perguntar "Há imagem em monitor externo (HDMI/DisplayPort/USB-C), se testado"
    Add-Resultado 'Vídeo' 'Saída de vídeo externa' ($(if ($r) {'OK'} else {'ALERTA'})) 'Responda S apenas se testou'
} else { Add-Resultado 'Vídeo' 'Testes visuais' 'PULADO' '-SemInterativo' }

# ------------------------------------------------------------------ 8. Teclado / touchpad
Titulo "8. TECLADO E TOUCHPAD"
if (-not $SemInterativo) {
    Write-Host "  Abrirá uma janela: pressione TODAS as teclas do teclado. Depois clique em 'Concluir'." -ForegroundColor Gray
    Read-Host "  Pressione ENTER para iniciar" | Out-Null
    $kf = New-Object Windows.Forms.Form
    $kf.Text = 'Teste de teclado - pressione todas as teclas'; $kf.Width = 900; $kf.Height = 500; $kf.KeyPreview = $true; $kf.StartPosition = 'CenterScreen'
    $lbl = New-Object Windows.Forms.Label; $lbl.Dock = 'Fill'; $lbl.Font = New-Object Drawing.Font('Consolas', 12); $lbl.Text = 'Teclas detectadas:'
    $btn = New-Object Windows.Forms.Button; $btn.Text = 'Concluir'; $btn.Dock = 'Bottom'; $btn.Height = 40
    $btn.Add_Click({ $kf.Close() })
    $kf.Controls.Add($lbl); $kf.Controls.Add($btn)
    $script:teclas = New-Object System.Collections.Generic.SortedSet[string]
    $kf.Add_KeyDown({ param($s,$e) $e.SuppressKeyPress = $true; $e.Handled = $true; [void]$script:teclas.Add([string]$e.KeyCode); $lbl.Text = "Teclas detectadas ($($script:teclas.Count)):`r`n`r`n" + ($script:teclas -join '  ') })
    [void]$kf.ShowDialog(); $kf.Dispose()
    Add-Resultado 'Entrada' 'Teclado' 'INFO' "$($script:teclas.Count) teclas distintas detectadas"
    $r = Perguntar "Todas as teclas funcionaram (incluindo Fn, setas, espaço, enter, backlight)"
    Add-Resultado 'Entrada' 'Teclado - avaliação' ($(if ($r) {'OK'} else {'FALHA'})) 'Avaliação do operador'

    Write-Host "`n  Teste do touchpad: clique ESQUERDO, DIREITO, role a roda/2 dedos e mova o cursor pelos cantos." -ForegroundColor Gray
    Read-Host "  Pressione ENTER para iniciar" | Out-Null
    $tf = New-Object Windows.Forms.Form
    $tf.Text = 'Teste de touchpad/mouse'; $tf.Width = 700; $tf.Height = 400; $tf.StartPosition = 'CenterScreen'
    $tl = New-Object Windows.Forms.Label; $tl.Dock = 'Fill'; $tl.Font = New-Object Drawing.Font('Segoe UI', 14); $tl.TextAlign = 'MiddleCenter'
    $tb = New-Object Windows.Forms.Button; $tb.Text = 'Concluir'; $tb.Dock = 'Bottom'; $tb.Height = 40; $tb.Add_Click({ $tf.Close() })
    $tf.Controls.Add($tl); $tf.Controls.Add($tb)
    $script:est = @{ Esq = $false; Dir = $false; Meio = $false; Scroll = $false }
    $upd = { $tl.Text = "Esquerdo: $($script:est.Esq)`r`nDireito: $($script:est.Dir)`r`nMeio: $($script:est.Meio)`r`nScroll: $($script:est.Scroll)" }
    & $upd
    $tl.Add_MouseDown({ param($s,$e) switch ($e.Button) { 'Left' {$script:est.Esq=$true} 'Right' {$script:est.Dir=$true} 'Middle' {$script:est.Meio=$true} }; & $upd })
    $tf.Add_MouseWheel({ $script:est.Scroll = $true; & $upd })
    [void]$tf.ShowDialog(); $tf.Dispose()
    $ok = $script:est.Esq -and $script:est.Dir
    Add-Resultado 'Entrada' 'Touchpad/mouse' ($(if ($ok) {'OK'} else {'FALHA'})) "Esq=$($script:est.Esq) Dir=$($script:est.Dir) Scroll=$($script:est.Scroll)"
} else { Add-Resultado 'Entrada' 'Teclado/Touchpad' 'PULADO' '-SemInterativo' }

# ------------------------------------------------------------------ 9. Áudio, câmera, microfone
Titulo "9. ÁUDIO, CÂMERA E MICROFONE"
$audio = Get-PnpDevice -Class AudioEndpoint -PresentOnly -ErrorAction SilentlyContinue
foreach ($a in $audio) { Add-Resultado 'Mídia' 'Endpoint de áudio' ($(if ($a.Status -eq 'OK') {'OK'} else {'ALERTA'})) $a.FriendlyName }
if (-not $audio) { Add-Resultado 'Mídia' 'Áudio' 'FALHA' 'Nenhum dispositivo de áudio encontrado' }

$cam = Get-PnpDevice -Class Camera, Image -PresentOnly -ErrorAction SilentlyContinue
if ($cam) { $cam | ForEach-Object { Add-Resultado 'Mídia' 'Câmera' ($(if ($_.Status -eq 'OK') {'OK'} else {'ALERTA'})) $_.FriendlyName } }
else { Add-Resultado 'Mídia' 'Câmera' 'ALERTA' 'Nenhuma webcam detectada' }

if (-not $SemInterativo) {
    Write-Host "  Tocando sons de teste (alto-falantes esquerdo/direito)..." -ForegroundColor Gray
    1..3 | ForEach-Object { [Console]::Beep(800 * $_, 400) }
    [Media.SystemSounds]::Exclamation.Play(); Start-Sleep 1
    $r = Perguntar "Você ouviu os sons claramente, sem chiado ou distorção"
    Add-Resultado 'Mídia' 'Alto-falantes' ($(if ($r) {'OK'} else {'FALHA'})) 'Avaliação do operador (teste também fone de ouvido)'

    $r = Perguntar "Deseja abrir o app Câmera para testar webcam e microfone agora"
    if ($r) {
        Start-Process 'microsoft.windows.camera:' -ErrorAction SilentlyContinue
        Read-Host "  Teste imagem e áudio (grave um vídeo curto) e pressione ENTER" | Out-Null
        $r2 = Perguntar "Webcam e microfone funcionaram"
        Add-Resultado 'Mídia' 'Webcam/microfone (prático)' ($(if ($r2) {'OK'} else {'FALHA'})) 'Avaliação do operador'
    }
}

# ------------------------------------------------------------------ 10. Rede / Wi-Fi / Bluetooth
Titulo "10. REDE, WI-FI E BLUETOOTH"
$nics = Get-NetAdapter -Physical -ErrorAction SilentlyContinue
foreach ($n in $nics) { Add-Resultado 'Rede' $n.InterfaceDescription ($(if ($n.Status -in 'Up','Disconnected') {'INFO'} else {'ALERTA'})) "Status: $($n.Status) | Velocidade: $($n.LinkSpeed)" }
if (-not ($nics | Where-Object { $_.PhysicalMediaType -match '802.11|Native' -or $_.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN' })) {
    Add-Resultado 'Rede' 'Wi-Fi' 'ALERTA' 'Adaptador Wi-Fi não encontrado (placa removida/defeituosa?)'
}
$bt = Get-PnpDevice -Class Bluetooth -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'Bluetooth' -and $_.FriendlyName -notmatch 'Enumerator|RFCOMM|LE Generic|Avrcp' } | Select-Object -First 1
if ($bt) { Add-Resultado 'Rede' 'Bluetooth' ($(if ($bt.Status -eq 'OK') {'OK'} else {'ALERTA'})) $bt.FriendlyName }
else     { Add-Resultado 'Rede' 'Bluetooth' 'ALERTA' 'Adaptador Bluetooth não encontrado' }

try {
    if (Test-Connection -ComputerName 1.1.1.1 -Count 3 -Quiet) {
        $ping = Test-Connection -ComputerName 1.1.1.1 -Count 4
        $ms = [math]::Round(($ping | Measure-Object -Property ResponseTime -Average -ErrorAction SilentlyContinue).Average, 0)
        Add-Resultado 'Rede' 'Conectividade internet' 'OK' "Ping médio ~$ms ms"
    } else { Add-Resultado 'Rede' 'Conectividade internet' 'INFO' 'Sem internet no momento (conecte ao Wi-Fi e repita para testar antena)' }
} catch { Add-Resultado 'Rede' 'Conectividade internet' 'INFO' 'Não testado' }

$wifi = netsh wlan show interfaces 2>$null | Select-String -Pattern 'Sinal|Signal'
if ($wifi) { Add-Resultado 'Rede' 'Sinal Wi-Fi' 'INFO' (($wifi | Select-Object -First 1).ToString().Trim()) }

# ------------------------------------------------------------------ 11. USB / portas
Titulo "11. PORTAS USB / LEITOR DE CARTÃO"
if (-not $SemInterativo) {
    $qtd = Read-Host "  Quantas portas USB o notebook tem? (0 para pular)"
    if ($qtd -match '^\d+$' -and [int]$qtd -gt 0) {
        for ($p = 1; $p -le [int]$qtd; $p++) {
            $antes = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'USB\*' }).Count
            Read-Host "  Conecte um pendrive/dispositivo na porta $p e pressione ENTER" | Out-Null
            Start-Sleep 2
            $depois = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'USB\*' }).Count
            if ($depois -gt $antes) { Add-Resultado 'USB' "Porta $p" 'OK' 'Dispositivo detectado' }
            else                    { Add-Resultado 'USB' "Porta $p" 'FALHA' 'Nada detectado (porta ou dispositivo com defeito)' }
            Read-Host "  Remova o dispositivo e pressione ENTER" | Out-Null
        }
    }
    $r = Perguntar "Testou leitor de cartão SD / porta de rede RJ45 / HDMI / áudio P2 (se existirem)"
    if ($r -ne $null) { Add-Resultado 'USB' 'Outras portas' ($(if ($r) {'OK'} else {'ALERTA'})) 'Avaliação do operador' }
} else { Add-Resultado 'USB' 'Portas' 'PULADO' '-SemInterativo' }

# ------------------------------------------------------------------ 12. Drivers e eventos
Titulo "12. DRIVERS COM PROBLEMA E LOG DE ERROS"
$ruins = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -in 'Error','Degraded','Unknown' -and $_.Class -ne $null }
if ($ruins) { $ruins | ForEach-Object { Add-Resultado 'Drivers' $_.FriendlyName 'ALERTA' "Status $($_.Status) / classe $($_.Class)" } }
else { Add-Resultado 'Drivers' 'Dispositivos com erro' 'OK' 'Nenhum' }

try {
    $ini30 = (Get-Date).AddDays(-30)
    $crit = Get-WinEvent -FilterHashtable @{ LogName='System'; Level=1,2; StartTime=$ini30 } -ErrorAction Stop
    $disco  = @($crit | Where-Object { $_.ProviderName -match 'disk|Ntfs|stornvme|storahci' -and $_.Id -in 7,11,15,51,55,129,153,157 }).Count
    $whea   = @($crit | Where-Object { $_.ProviderName -match 'WHEA' }).Count
    $kpower = @($crit | Where-Object { $_.Id -eq 41 -and $_.ProviderName -match 'Kernel-Power' }).Count
    $bsod   = @(Get-WinEvent -FilterHashtable @{ LogName='System'; Id=1001; ProviderName='Microsoft-Windows-WER-SystemErrorReporting'; StartTime=$ini30 } -ErrorAction SilentlyContinue).Count
    Add-Resultado 'Eventos' 'Erros de disco (30 dias)' ($(if ($disco -gt 0) {'ALERTA'} else {'OK'})) "$disco"
    Add-Resultado 'Eventos' 'Erros de hardware WHEA (30 dias)' ($(if ($whea -gt 0) {'ALERTA'} else {'OK'})) "$whea (CPU/RAM/PCIe)"
    Add-Resultado 'Eventos' 'Desligamentos inesperados (Kernel-Power 41)' ($(if ($kpower -gt 3) {'ALERTA'} else {'INFO'})) "$kpower"
    Add-Resultado 'Eventos' 'Telas azuis (BSOD)' ($(if ($bsod -gt 0) {'ALERTA'} else {'OK'})) "$bsod"
} catch { Add-Resultado 'Eventos' 'Log do sistema' 'INFO' 'Não foi possível ler (execute como admin)' }

# ------------------------------------------------------------------ 13. Inspeção física
Titulo "13. INSPEÇÃO FÍSICA (CHECKLIST)"
if (-not $SemInterativo) {
    $itens = @(
        'Carcaça sem rachaduras, amassados ou peças soltas',
        'Dobradiças firmes (abre/fecha sem estalos ou folga)',
        'Parafusos todos presentes e sem sinais de abertura recente/forçada',
        'Sem sinais de líquido (manchas, corrosão, cheiro) por baixo do teclado e portas',
        'Saída de ar sem entupimento e ventoinha sem ruído anormal',
        'Sem etiquetas/adesivos de bloqueio (MDM, empresa, "Property of...")',
        'Botão de energia e leds funcionando',
        'Bateria sem estufamento (carcaça/touchpad não levantados)'
    )
    foreach ($i in $itens) {
        $r = Perguntar $i
        Add-Resultado 'Físico' $i ($(if ($r) {'OK'} else {'ALERTA'})) 'Avaliação do operador'
    }
} else { Add-Resultado 'Físico' 'Checklist' 'PULADO' '-SemInterativo' }

# ------------------------------------------------------------------ Relatório
Titulo "RELATÓRIO FINAL"
$ok = @($Resultados | Where-Object Status -eq 'OK').Count
$al = @($Resultados | Where-Object Status -eq 'ALERTA').Count
$fa = @($Resultados | Where-Object Status -eq 'FALHA').Count
Write-Host ("  OK: {0}   ALERTAS: {1}   FALHAS: {2}" -f $ok, $al, $fa) -ForegroundColor White

$veredito = if ($fa -gt 0) { 'REPROVADO - há falhas que precisam ser avaliadas/negociadas' }
            elseif ($al -gt 4) { 'ATENÇÃO - vários alertas, negocie o preço' }
            else { 'APROVADO - sem falhas críticas detectadas' }
Write-Host "  Veredito: $veredito" -ForegroundColor $(if ($fa -gt 0) {'Red'} elseif ($al -gt 4) {'Yellow'} else {'Green'})

if (-not (Test-Path $Saida)) { New-Item -ItemType Directory -Path $Saida -Force | Out-Null }
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$serial = ($bios.SerialNumber -replace '[^\w-]', '')
$base = Join-Path $Saida "Relatorio_Notebook_${serial}_$stamp"

$Resultados | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Set-Content "$base.txt" -Encoding UTF8
Add-Content "$base.txt" "`r`nOK=$ok ALERTAS=$al FALHAS=$fa`r`nVeredito: $veredito" -Encoding UTF8

$linhas = foreach ($r in $Resultados) {
    $cor = switch ($r.Status) { 'OK' {'#d4edda'} 'ALERTA' {'#fff3cd'} 'FALHA' {'#f8d7da'} 'PULADO' {'#e2e3e5'} default {'#d1ecf1'} }
    "<tr style='background:$cor'><td>$($r.Categoria)</td><td>$([Net.WebUtility]::HtmlEncode($r.Teste))</td><td><b>$($r.Status)</b></td><td>$([Net.WebUtility]::HtmlEncode($r.Detalhe))</td></tr>"
}
$html = @"
<!DOCTYPE html><html lang="pt-BR"><head><meta charset="utf-8"><title>Relatório do Notebook</title>
<style>body{font-family:Segoe UI,Arial,sans-serif;margin:30px}table{border-collapse:collapse;width:100%}
td,th{border:1px solid #ccc;padding:6px 10px;font-size:14px;text-align:left}th{background:#333;color:#fff}</style></head><body>
<h1>Relatório de Teste - $($cs.Manufacturer) $($cs.Model)</h1>
<p>Serial: <b>$($bios.SerialNumber)</b> | Data: $($Inicio.ToString('dd/MM/yyyy HH:mm')) | Duração: $([int]((Get-Date)-$Inicio).TotalMinutes) min</p>
<h2>Veredito: $veredito</h2><p>OK: $ok | Alertas: $al | Falhas: $fa</p>
<table><tr><th>Categoria</th><th>Teste</th><th>Status</th><th>Detalhe</th></tr>
$($linhas -join "`n")
</table></body></html>
"@
Set-Content "$base.html" $html -Encoding UTF8
Write-Host "`n  Relatórios salvos em:`n   $base.html`n   $base.txt" -ForegroundColor Cyan
Start-Process "$base.html"
