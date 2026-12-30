<#
.SYNOPSIS
    Switch-Gateway.ps1 - автоматическое переключение активного шлюза по умолчанию
    при недоступности основного канала.

.DESCRIPTION
    Схема "двух постоянных маршрутов с метриками": оба шлюза прописаны в таблице
    маршрутов постоянно (route -p add), активный определяется метрикой
    (PrimaryMetric - активный канал, BackupMetric - резерв). Переключение - это
    только смена метрик: адаптер и IP-настройки не затрагиваются, трафик внутри
    локальной подсети идёт по on-link-маршруту мимо шлюза и при переключении
    не обрывается. TCP-сессии серверного приложения живут.

    Внешняя проверка: канал считается живым, если ответил хотя бы один из двух
    внешних хостов ($ExternalHost или $ExternalHost2). Проверка честная:
    временный host-маршрут к внешнему хосту через проверяемый шлюз, после
    проверки маршрут удаляется. Если временный маршрут поставить не удалось,
    проверка этого хоста пропускается: пинг мог бы уйти через текущий дефолт
    и дать ложное "канал жив".

    Смена метрик выполняется через Set-NetRoute с ключом по паре
    DestinationPrefix + NextHop - при двух дефолтных маршрутах через один
    интерфейс это гарантирует изменение именно нужного маршрута
    (route change в такой ситуации ненадёжен).

    Шлюз в настройках TCP/IP адаптера допускается и даже желателен как
    страховка: после перезагрузки адаптер сам поднимет дефолтный маршрут
    через основной канал ещё до запуска этого скрипта. Скрипт при старте
    выровняет метрики и предупреждённым оставит запись в логе, если шлюз
    задан в адаптере.

    Остановка скрипта:
    - в консоли: Ctrl+C (мьютекс освобождается штатно через finally);
    - как задача планировщика/службы: создать стоп-файл
      C:\Switch_Gateway_Script\stop.flag - скрипт завершится корректно.

.NOTES
    Требуются права администратора.
    Таймаут пинга (-TimeoutSeconds) доступен в PowerShell 7 (pwsh);
    на Windows PowerShell 5.1 используется ping.exe с таймаутом.
#>

param(
    [string]$PrimaryGW    = "192.168.0.100",
    [string]$BackupGW     = "192.168.0.120",
    [string]$ExternalHost = "77.88.8.8",
    [string]$ExternalHost2 = "8.8.8.8",
    [int]$CheckInterval   = 30,
    [int]$PingAttempts    = 3,
    [int]$PingDelay       = 2,
    [int]$TimeoutSeconds  = 2,
    # Метрики дефолтных маршрутов: у активного канала - PrimaryMetric, у резерва - BackupMetric
    [int]$PrimaryMetric   = 1,
    [int]$BackupMetric    = 50,
    [string]$LogFile      = "c:\Switch_Gateway_Script\logs\GatewaySwitch.log",
    # Как часто писать в лог "всё ещё работаю", минут (0 - никогда)
    [int]$HeartbeatMinutes = 60,
    # Файл-флаг для штатной остановки (создать - скрипт завершится)
    [string]$StopFile     = "c:\Switch_Gateway_Script\stop.flag"
)

# ---------- Проверка прав администратора ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "ОШИБКА: скрипт запущен без прав администратора. Изменение маршрутов невозможно." -ForegroundColor Red
    exit 1
}

# ---------- Проверка параметров ----------
if ($PrimaryGW -eq $BackupGW) {
    Write-Host "ОШИБКА: основной и запасной шлюзы совпадают ($PrimaryGW)." -ForegroundColor Red
    exit 1
}
if ($ExternalHost -eq $ExternalHost2) {
    Write-Host "ОШИБКА: внешний хост $ExternalHost указан дважды - резервный хост бесполезен." -ForegroundColor Red
    exit 1
}
foreach ($gw in @($PrimaryGW, $BackupGW)) {
    if ($ExternalHost -eq $gw -or $ExternalHost2 -eq $gw) {
        Write-Host "ОШИБКА: внешний ресурс совпадает с адресом шлюза $gw - проверка бессмысленна." -ForegroundColor Red
        exit 1
    }
}

# ---------- Подготовка лога ----------
try {
    $logDir = Split-Path -Path $LogFile -Parent
    if (-not (Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }
} catch {
    Write-Host "Предупреждение: не удалось создать папку лога, сообщения будут выводиться в консоль."
}

function Write-Log {
    param([string]$Message)
    $line = "{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    try   { Add-Content -Path $LogFile -Value $line -Encoding UTF8 }
    catch { Write-Host $line }
}

# ---------- Защита от повторного запуска ----------
$mutexName = "Global\GatewaySwitchMutex"
$mutexCreated = $false
$mutex = $null
try {
    $mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$mutexCreated)
} catch {
    # Если мьютекс недоступен, продолжаем без него
}
if ($mutexCreated -eq $false) {
    Write-Log "Скрипт уже запущен (обнаружен мьютекс). Завершение работы."
    if ($mutex) { $mutex.Dispose() }
    exit 0
}

# ---------- Очистка stale host-маршрутов после аварийного завершения ----------
route delete $ExternalHost  2>&1 | Out-Null
route delete $ExternalHost2 2>&1 | Out-Null

# ---------- Таймаут пинга (PowerShell 7+) ----------
$isPw7 = $PSVersionTable.PSVersion.Major -ge 7
if (-not $isPw7) {
    Write-Log "Внимание: запущен Windows PowerShell 5.1 - используется ping.exe."
}

function Test-HostUp {
    param([string]$Host_, [int]$Timeout)
    if ($isPw7) {
        return (Test-Connection -ComputerName $Host_ -Count 1 -TimeoutSeconds $Timeout -Quiet -ErrorAction SilentlyContinue)
    } else {
        # В 5.1 у Test-Connection нет таймаута - используем ping.exe с -w (мс)
        & ping.exe -n 1 -w ($Timeout * 1000) $Host_ 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    }
}

# Честная проверка канала: временный host-маршрут к внешнему ресурсу
# строго через указанный шлюз, несколько попыток пинга, удаление маршрута.
# Канал жив, если ответил хотя бы один из двух внешних хостов.
function Test-InternetVia {
    param([string]$Gateway)
    if (-not (Test-HostUp -Host_ $Gateway -Timeout $TimeoutSeconds)) { return $false }

    foreach ($hostAddr in @($ExternalHost, $ExternalHost2)) {
        $added = $false
        try {
            $null = route add $hostAddr mask 255.255.255.255 $Gateway metric 1 2>&1
            if ($LASTEXITCODE -ne 0) {
                # Временный маршрут не встал: пинг мог бы уйти через текущий
                # дефолт и дать ложное "канал жив". Проверку пропускаем.
                continue
            }
            $added = $true

            for ($i = 1; $i -le $PingAttempts; $i++) {
                if (Test-HostUp -Host_ $hostAddr -Timeout $TimeoutSeconds) { return $true }
                Start-Sleep -Seconds $PingDelay
            }
        } catch {
            # Считаем, что через этот хост канал не подтверждён
        } finally {
            if ($added) { route delete $hostAddr 2>&1 | Out-Null }
        }
    }
    return $false
}

# ---------- Чтение фактического (активного) шлюза по умолчанию ----------
function Get-CurrentGateway {
    try {
        $route = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop |
                 Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
        if ($route -and $route.NextHop.ToString() -ne "0.0.0.0") {
            return $route.NextHop.ToString()
        }
    } catch { }
    return $null
}

# ---------- Установка метрики дефолтного маршрута через указанный шлюз ----------
# Ключ маршрута - пара DestinationPrefix + NextHop: Set-NetRoute меняет метрику
# именно у маршрута через этот шлюз. Это важно при двух дефолтных маршрутах
# через один интерфейс: route change в такой ситуации может переписать не тот
# маршрут. Если маршрута нет - добавляем постоянный (переживает перезагрузку).
function Set-RouteMetric {
    param([string]$GW, [int]$Metric)
    try {
        Set-NetRoute -DestinationPrefix "0.0.0.0/0" -NextHop $GW `
                     -RouteMetric $Metric -ErrorAction Stop | Out-Null
        return $true
    } catch { }

    $out = route -p add 0.0.0.0 mask 0.0.0.0 $GW metric $Metric 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Log ("Добавлен постоянный маршрут 0.0.0.0/0 через {0} (metric={1})." -f $GW, $Metric)
        return $true
    }
    Write-Log ("ОШИБКА: не удалось задать маршрут 0.0.0.0/0 через {0}. {1}" -f $GW, (($out | Out-String).Trim()))
    return $false
}

# ---------- Переключение активного шлюза сменой метрик ----------
function Set-ActiveGateway {
    param([string]$ActiveGW)
    $pMetric = if ($ActiveGW -eq $PrimaryGW) { $PrimaryMetric } else { $BackupMetric }
    $bMetric = if ($ActiveGW -eq $BackupGW)  { $PrimaryMetric } else { $BackupMetric }

    $okP = Set-RouteMetric -GW $PrimaryGW -Metric $pMetric
    $okB = Set-RouteMetric -GW $BackupGW  -Metric $bMetric

    Write-Log ("Активный шлюз: {0} (основной metric={1}, запасной metric={2})." -f $ActiveGW, $pMetric, $bMetric)
    return ($okP -and $okB)
}

# ---------- Подготовка маршрутов при старте ----------
# Активным назначаем основной канал. Если шлюз прописан в настройках адаптера,
# его маршрут будет подхвачен по метрике; после перезагрузки адаптер сам
# поднимет дефолт через основной канал - это страховка на случай, когда
# скрипт ещё не запущен. Скрипт лишь предупредит в логе.
Write-Log "Подготовка маршрутов: активирую основной канал $PrimaryGW."
$null = Set-ActiveGateway -ActiveGW $PrimaryGW

try {
    $ipcfg = Get-NetIPConfiguration -ErrorAction SilentlyContinue |
             Where-Object { $_.IPv4DefaultGateway -and
                            ($_.IPv4DefaultGateway.NextHop.ToString() -in @($PrimaryGW, $BackupGW)) }
    if ($ipcfg) {
        Write-Log ("Инфо: шлюз задан и в настройках адаптера '{0}' ({1}). После перезагрузки адаптер поднимет дефолт через основной канал ещё до запуска скрипта - это штатная страховка. Метрики будут выровнены первым циклом." -f $ipcfg.InterfaceAlias, $ipcfg.IPv4DefaultGateway.NextHop)
    }
} catch { }

# ---------- Основной цикл ----------
Write-Log ("Старт. Основной шлюз: {0} (metric={1}), запасной: {2} (metric={3}), внешние хосты: {4}, {5}, интервал: {6} с." -f $PrimaryGW, $PrimaryMetric, $BackupGW, $BackupMetric, $ExternalHost, $ExternalHost2, $CheckInterval)

$lastState     = ""
$lastHeartbeat = Get-Date

try {
    while ($true) {
        # Штатная остановка: стоп-файл (для планировщика и удалённого управления)
        if (Test-Path -LiteralPath $StopFile) {
            Write-Log "Обнаружен стоп-файл $StopFile. Завершаю работу."
            Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue
            break
        }

        try {
            # Ротация лога: если разросся до 5 МБ - заменяем на .old
            if ((Test-Path $LogFile) -and ((Get-Item $LogFile -ErrorAction SilentlyContinue).Length -gt 5MB)) {
                Move-Item -Force $LogFile "$LogFile.old"
            }

            $current     = Get-CurrentGateway
            $primaryUp   = Test-InternetVia -Gateway $PrimaryGW
            $newState    = $null
            $actionTaken = $false

            if ($primaryUp) {
                # Основной жив: если активен не он - возвращаемся сменой метрик
                if ($current -ne $PrimaryGW) {
                    Write-Log "Основной канал $PrimaryGW восстановлен."
                    Set-ActiveGateway -ActiveGW $PrimaryGW | Out-Null
                    $current     = Get-CurrentGateway   # фактический результат смены
                    $actionTaken = $true
                }
                $newState = if ($current -eq $PrimaryGW) { "NORMAL" } else { "UNKNOWN" }
            }
            elseif ($current -eq $PrimaryGW) {
                # Активен основной, интернета нет: пробуем запасной ДО переключения
                if (Test-InternetVia -Gateway $BackupGW) {
                    Write-Log "Основной канал $PrimaryGW не обеспечивает интернет ($PingAttempts попыток)."
                    Set-ActiveGateway -ActiveGW $BackupGW | Out-Null
                    $current     = Get-CurrentGateway   # фактический результат смены
                    $actionTaken = $true
                }
                $newState = if ($current -eq $BackupGW) { "BACKUP" } else { "BOTHDOWN" }
            }
            elseif ($current -eq $BackupGW) {
                $newState = if (Test-InternetVia -Gateway $BackupGW) { "BACKUP" } else { "BOTHDOWN" }
            }
            else {
                $newState = "UNKNOWN"
            }

            $stateMsg = switch ($newState) {
                "NORMAL"   { "Работаю на основном $PrimaryGW, интернет есть." }
                "BACKUP"   { "Работаю на запасном $BackupGW (основной недоступен)." }
                "BOTHDOWN" { "ОБА КАНАЛА НЕДОСТУПНЫ: $PrimaryGW и $BackupGW. Жду восстановления." }
                default    { "Шлюз $(if ($current) { $current } else { '(нет маршрута)' }) не совпадает ни с основным, ни с запасным. Ничего не меняю." }
            }

            if ($newState -ne $lastState) {
                if (-not $actionTaken) { Write-Log "Состояние: $stateMsg" }
                $lastState     = $newState
                $lastHeartbeat = Get-Date
            }
            elseif ($HeartbeatMinutes -gt 0 -and
                    ((Get-Date) - $lastHeartbeat) -ge (New-TimeSpan -Minutes $HeartbeatMinutes)) {
                Write-Log "Состояние без изменений: $stateMsg"
                $lastHeartbeat = Get-Date
            }
        }
        catch {
            Write-Log ("ОШИБКА: {0} - цикл продолжается." -f $_.Exception.Message)
        }

        Start-Sleep -Seconds $CheckInterval
    }
}
finally {
    # Выполняется при Ctrl+C в консоли и при штатном завершении (break, exit внутри).
    # Примечание: при жёстком убийстве процесса (taskkill /f) finally не сработает -
    # мьютекс тогда освободит сама ОС при завершении процесса.
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch { }
        $mutex.Dispose()
    }
    Write-Log "Скрипт остановлен. Мьютекс освобождён."
}
