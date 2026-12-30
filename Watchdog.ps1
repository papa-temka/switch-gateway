<#
.SYNOPSIS
    Watchdog.ps1 - контроль жизнеспособности Switch-Gateway.ps1.
.DESCRIPTION
    Запускается задачей планировщика SwitchGateway_Monitor раз в 5 минут:

    1. Скрипт не работает (мьютекс свободен, процесс не найден)?
       -> запускает Switch-Gateway.ps1 заново.
    2. Скрипт работает, но журнал не обновлялся дольше $StaleMinutes минут
       (хартбит устарел) - скрипт завис?
       -> завершает его процесс и запускает заново.
    3. Скрипт работает нормально - выходит без действий.

    Семантика стоп-файла: если существует C:\Switch_Gateway_Script\stop.flag,
    это означает остановку, выполненную человеком НАМЕРЕННО. Вотчдог в этом
    случае НЕ перезапускает скрипт и НЕ удаляет флаг: флаг живёт до
    перезагрузки. Чтобы снова включить мониторинг без ребута:
    - удалите stop.flag вручную (Del C:\Switch_Gateway_Script\stop.flag)
      и дождитесь следующего запуска вотчдога (до 5 минут),
    - либо запустите Switch-Gateway.ps1 вручную - вотчдог увидит его по
      мьютексу/процессу и перестанет вмешиваться.

    Если ОС была выключена аварийно (отключение питания) с созданным
    стоп-файлом, флаг остаётся на диске уже без причины. Поэтому в первый
    запуск вотчдога после загрузки (FreshBootMinutes минут с момента
    LastBootUpTime) устаревший флаг удаляется: мониторинг возобновляется
    сам, вручную после аварийного отключения делать ничего не нужно.

    Логирует свои действия в Watchdog.log (только события, без потока).
.NOTES
    Требуются права администратора (задача работает от SYSTEM).

    ВАЖНО: параметр $HeartbeatMinutes здесь должен совпадать с параметром
    в Switch-Gateway.ps1. Если хартбит в основном скрипте отключен (0),
    установите $StaleMinutes = 0 - проверка зависания отключится автоматически.

    При запуске скрипта выбирается pwsh 7 (если установлен), иначе
    Windows PowerShell 5.1.

    Файл должен храниться в кодировке UTF-8 с BOM (см. п. 3.1 отчета v4):
    Windows PowerShell 5.1 без BOM читает кириллицу в ANSI и падает на парсинге.
#>

param(
    [string]$ScriptPath  = "C:\Switch_Gateway_Script\Switch-Gateway.ps1",
    [string]$LogFile     = "C:\Switch_Gateway_Script\logs\Watchdog.log",
    [string]$GatewayLog  = "C:\Switch_Gateway_Script\logs\GatewaySwitch.log",
    # Хартбит основного скрипта, минут (совпадать с его параметром; 0 - отключен)
    [int]$HeartbeatMinutes = 60,
    # Скрипт считается зависшим, если журнал не обновлялся дольше этого числа минут (0 - не проверять)
    [int]$StaleMinutes     = 120,
    # Очистка устаревшего стоп-файла выполняется только в первые столько минут после загрузки ОС.
    # Должно быть заведомо больше интервала запуска вотчдога (5 минут).
    [int]$FreshBootMinutes = 15
)

function Write-WdLog {
    param([string]$Message)
    $line = "{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    try   { Add-Content -Path $LogFile -Value $line -Encoding UTF8 }
    catch { Write-Host $line }
}

# Ротация лога вотчдога
try {
    if ((Test-Path $LogFile) -and ((Get-Item $LogFile -ErrorAction SilentlyContinue).Length -gt 1MB)) {
        Move-Item -Force $LogFile "$LogFile.old"
    }
} catch { }

# ---------- Шаг 0. Стоп-файл ----------
# Флаг означает намеренную остановку: вотчдог не перезапускает скрипт и
# не трогает флаг. Исключение - первая загрузка ОС после аварийного
# отключения питания: тогда флаг остался на диске без причины, и вотчдог
# зачищает его, восстанавливая автоподъём. Признак свежей загрузки -
# время с момента LastBootUpTime меньше $FreshBootMinutes минут.
$stopFile = Join-Path (Split-Path -Path $ScriptPath -Parent) "stop.flag"
if (Test-Path -LiteralPath $stopFile) {
    $freshBoot = $false
    try {
        $bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
        if ($bootTime) {
            $uptimeMin = ((Get-Date) - $bootTime).TotalMinutes
            if ($uptimeMin -le $FreshBootMinutes) { $freshBoot = $true }
        }
    } catch { }

    if ($freshBoot) {
        Remove-Item -LiteralPath $stopFile -Force -ErrorAction SilentlyContinue
        Write-WdLog ("Свежая загрузка ОС, найден остаточный stop.flag (аварийное отключение?). Флаг удалён, автоподъём возобновлён.")
    } else {
        Write-WdLog "Обнаружен stop.flag - остановка намеренная, не перезапускаю."
        exit 0
    }
}

# ---------- Шаг 1. Работает ли скрипт? ----------
# Надежный признак жизни - мьютекс основного скрипта.
$running = $false
$mutex = $null
try {
    $mutex = New-Object System.Threading.Mutex($false, "Global\GatewaySwitchMutex")
    if ($mutex.WaitOne(0)) {
        # Мьютекс свободен - скрипт его не держит.
        $running = $false
        try { $mutex.ReleaseMutex() } catch { }
    } else {
        $running = $true
    }
} catch { }
if ($mutex) { $mutex.Dispose() }

# Дополнительная проверка по процессу (гонка при старте основного скрипта:
# он еще не успел захватить мьютекс, но уже запущен).
# Фильтр охватывает и powershell.exe (5.1), и pwsh.exe (7) - иначе вотчдог
# слеп к экземплярам под pwsh.
if (-not $running) {
    try {
        $proc = Get-CimInstance Win32_Process -Filter "Name like 'powershell%' or Name like 'pwsh%'" -ErrorAction Stop |
                Where-Object { $_.CommandLine -and $_.CommandLine -match [regex]::Escape($ScriptPath) }
        if ($proc) { $running = $true }
    } catch { }
}

# ---------- Шаг 2. Если работает - не завис? ----------
$hung = $false
if ($running -and ($HeartbeatMinutes -gt 0) -and ($StaleMinutes -gt 0)) {
    try {
        $last = Get-Content -LiteralPath $GatewayLog -Tail 1 -ErrorAction Stop | Select-Object -First 1
        if ($last -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
            $lastTime = [datetime]::ParseExact($Matches[1], "yyyy-MM-dd HH:mm:ss", $null)
            if (((Get-Date) - $lastTime).TotalMinutes -gt $StaleMinutes) { $hung = $true }
        }
    } catch {
        # Журнал недоступен или не читается - зависанием не считаем.
    }
}

# ---------- Шаг 3. Действия ----------
if ($hung) {
    Write-WdLog "Журнал $GatewayLog не обновлялся более $StaleMinutes минут. Считаю скрипт зависшим."
    try {
        Get-CimInstance Win32_Process -Filter "Name like 'powershell%' or Name like 'pwsh%'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -and $_.CommandLine -match [regex]::Escape($ScriptPath) } |
            ForEach-Object {
                Write-WdLog ("Завершаю зависший процесс PID {0}." -f $_.ProcessId)
                Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
            }
    } catch { }
    Start-Sleep -Seconds 3
    $running = $false
}

if (-not $running) {
    Write-WdLog "Switch-Gateway.ps1 не работает. Запускаю."
    try {
        # Выбор хоста: pwsh 7, если установлен, иначе Windows PowerShell 5.1 (fallback)
        $pwshPath = "C:\Program Files\PowerShell\7\pwsh.exe"
        $launcher = if (Test-Path $pwshPath) { $pwshPath }
                    else { "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }

        # Параметры при перезапуске берутся из дефолтов Switch-Gateway.ps1.
        # Если боевые значения отличаются от дефолтных - либо пропишите их
        # в дефолтах основного скрипта, либо добавьте их в $args_ ниже, например:
        # $args_ += @('-PrimaryGW','192.168.0.100','-BackupGW','192.168.0.120')
        $args_ = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $ScriptPath)

        Start-Process -FilePath $launcher -ArgumentList $args_ -WindowStyle Hidden
        Write-WdLog "Запуск выполнен."
    } catch {
        Write-WdLog ("ОШИБКА запуска: {0}" -f $_.Exception.Message)
    }
} else {
    # Скрипт жив и журнал свежий - молча выходим.
    exit 0
}
