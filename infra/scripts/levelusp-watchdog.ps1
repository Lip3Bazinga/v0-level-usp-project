<#
.SYNOPSIS
  Vigia do LevelUSP no notebook (homologação): confere a saúde de toda a pilha e, se algo cair,
  sobe de novo só o que caiu e roda testes de fumaça para garantir que voltou certo.

.DESCRIPTION
  A cada execução (a tarefa agendada roda a cada 2 min e ao entrar no Windows):
    1. Docker: se o motor não responde, abre o Docker Desktop e espera até 3 min.
    2. Serviços postgres → runner → api → web: parado sobe com `up -d --no-deps --pull never`;
       "unhealthy" é reiniciado. Nunca faz pull, migração, seed, nem mexe no serviço `tunnel`.
    3. Saúde: /api/health/ready local (banco + executor) e pelo endereço público.
    4. Tailscale Funnel: se o endereço público é *.ts.net e o Funnel caiu, religa para a porta da web.
    5. Depois de qualquer recuperação (e uma vez por hora): testes de fumaça — health local e
       público, página inicial, login/sessão/logout da conta de monitoramento (MONITOR_EMAIL e
       MONITOR_PASSWORD no infra/env/<env>.env) e lista de cursos.
  Trava contra execuções simultâneas; depois de 3 recuperações sem sucesso, pausa 30 min.
  Log em %LOCALAPPDATA%\LevelUSP\vigia-<env>.log (rotação em 5 MB). Nunca grava senha no log.

.EXAMPLE
  .\infra\scripts\levelusp-watchdog.ps1 -Env homolog            # uma rodada
  .\infra\scripts\levelusp-watchdog.ps1 -Env homolog -Smoke     # uma rodada com testes de fumaça
  .\infra\scripts\levelusp-watchdog.ps1 -Env homolog -Install   # tarefa agendada (2 min + ao entrar)
  .\infra\scripts\levelusp-watchdog.ps1 -Env homolog -Uninstall
#>
param(
  [ValidateSet("homolog", "prod")] [string]$Env = "homolog",
  [switch]$Smoke,
  [switch]$Install,
  [switch]$Uninstall
)
$ErrorActionPreference = "Continue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = Resolve-Path (Join-Path $PSScriptRoot "..\..")
$EnvFile = Join-Path $Root "infra\env\$Env.env"
$ComposeFile = Join-Path $Root "infra\compose\compose.yml"
$Project = "levelusp-$Env"
$TaskName = "LevelUSP-vigia-$Env"
$StateDir = Join-Path $env:LOCALAPPDATA "LevelUSP"
$LogFile = Join-Path $StateDir "vigia-$Env.log"
$StateFile = Join-Path $StateDir "vigia-$Env.json"
$Services = @("postgres", "runner", "api", "web")
$MaxFailures = 3
$PauseMinutes = 30
$SmokeEveryMinutes = 60

New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

function Write-Log([string]$Level, [string]$Message) {
  if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 5MB)) {
    Move-Item -Force $LogFile "$LogFile.1"
  }
  $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
  Add-Content -Path $LogFile -Value $line -Encoding UTF8
  Write-Host $line
}

function Read-EnvFile {
  $values = @{}
  foreach ($line in Get-Content -Path $EnvFile -Encoding UTF8) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $values[$Matches[1]] = $Matches[2].Trim() }
  }
  return $values
}

function Invoke-Compose([string[]]$CmdArgs) {
  $out = & docker compose -p $Project --env-file $EnvFile -f $ComposeFile @CmdArgs 2>&1
  return @{ Ok = ($LASTEXITCODE -eq 0); Output = ($out | Out-String).Trim() }
}

function Test-Docker {
  & docker info --format "{{.ServerVersion}}" *> $null
  return ($LASTEXITCODE -eq 0)
}

function Start-DockerDesktop {
  $exe = Join-Path $env:ProgramFiles "Docker\Docker\Docker Desktop.exe"
  if (-not (Test-Path $exe)) { Write-Log "ERRO" "Docker Desktop não encontrado em $exe"; return $false }
  Write-Log "AÇÃO" "Docker não responde: abrindo o Docker Desktop"
  Start-Process -FilePath $exe | Out-Null
  $deadline = (Get-Date).AddMinutes(3)
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 10
    if (Test-Docker) { Write-Log "OK" "Docker respondeu"; return $true }
  }
  Write-Log "ERRO" "Docker não respondeu em 3 min"
  return $false
}

# Estado do container: "running|healthy", "exited|", "missing|"...
function Get-ServiceState([string]$Service) {
  $name = "$Project-$Service-1"
  $raw = & docker inspect -f "{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}" $name 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $raw) { return @{ Status = "missing"; Health = "" } }
  $parts = ($raw | Select-Object -First 1).Split("|")
  return @{ Status = $parts[0]; Health = $parts[1] }
}

function Test-ServiceOk($State) {
  return ($State.Status -eq "running" -and ($State.Health -eq "healthy" -or $State.Health -eq ""))
}

function Wait-ServiceHealthy([string]$Service, [int]$Seconds = 150) {
  $deadline = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $deadline) {
    if (Test-ServiceOk (Get-ServiceState $Service)) { return $true }
    Start-Sleep -Seconds 5
  }
  return $false
}

# Sobe (ou reinicia) só o serviço com problema, sem dependências, sem pull e sem migração.
function Repair-Service([string]$Service) {
  $state = Get-ServiceState $Service
  if (Test-ServiceOk $state) { return $true }
  if ($state.Status -eq "running" -and $state.Health -eq "starting") {
    Write-Log "INFO" "$Service ainda iniciando; aguardando"
  } elseif ($state.Status -eq "running") {
    Write-Log "AÇÃO" "$Service está $($state.Health): reiniciando"
    $r = Invoke-Compose @("restart", $Service)
    if (-not $r.Ok) { Write-Log "ERRO" "restart $Service falhou: $($r.Output)" }
  } else {
    Write-Log "AÇÃO" "$Service está $($state.Status): subindo"
    $r = Invoke-Compose @("up", "-d", "--no-deps", "--pull", "never", $Service)
    if (-not $r.Ok) { Write-Log "ERRO" "up $Service falhou: $($r.Output)" }
  }
  if (Wait-ServiceHealthy $Service) { Write-Log "OK" "$Service saudável"; return $true }
  Write-Log "ERRO" "$Service não ficou saudável"
  return $false
}

function Test-Health([string]$BaseUrl) {
  try {
    $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 20 -Uri "$BaseUrl/api/health/ready"
    $body = $r.Content | ConvertFrom-Json
    return ($r.StatusCode -eq 200 -and $body.status -eq "ok" -and $body.checks.db -and $body.checks.runner)
  } catch { return $false }
}

function Get-TailscaleExe {
  $exe = Join-Path $env:ProgramFiles "Tailscale\tailscale.exe"
  if (Test-Path $exe) { return $exe }
  return $null
}

function Repair-Funnel([string]$WebPort) {
  $ts = Get-TailscaleExe
  if (-not $ts) { Write-Log "ERRO" "tailscale.exe não encontrado"; return }
  $status = (& $ts funnel status 2>&1 | Out-String)
  if ($status -match "Funnel on" -and $status -match "127\.0\.0\.1:$WebPort") { return }
  Write-Log "AÇÃO" "Funnel do Tailscale fora: religando para 127.0.0.1:$WebPort"
  & $ts funnel --bg $WebPort *> $null
}

# Testes de fumaça. Devolve a lista de falhas (vazia = tudo certo).
function Invoke-SmokeTests([string]$LocalUrl, [string]$PublicUrl, $Config) {
  $fails = @()
  if (-not (Test-Health $LocalUrl)) { $fails += "health local" }
  if ($PublicUrl -and -not (Test-Health $PublicUrl)) { $fails += "health público" }
  $base = if ($PublicUrl) { $PublicUrl } else { $LocalUrl }
  try {
    $page = Invoke-WebRequest -UseBasicParsing -TimeoutSec 30 -Uri "$base/"
    if ($page.StatusCode -ne 200) { $fails += "página inicial ($($page.StatusCode))" }
  } catch { $fails += "página inicial" }

  $email = $Config["MONITOR_EMAIL"]; $password = $Config["MONITOR_PASSWORD"]
  if (-not $email -or -not $password) {
    $fails += "login (MONITOR_EMAIL/MONITOR_PASSWORD ausentes no $Env.env)"
  } else {
    $headers = @{ "x-levelusp-csrf" = "1"; "Origin" = $base }
    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    try {
      $body = @{ email = $email; password = $password } | ConvertTo-Json -Compress
      $null = Invoke-WebRequest -UseBasicParsing -TimeoutSec 30 -Method Post -Uri "$base/api/auth/sign-in" `
        -Headers $headers -ContentType "application/json" -Body $body -WebSession $session
      $me = Invoke-WebRequest -UseBasicParsing -TimeoutSec 30 -Uri "$base/api/auth/me" -Headers $headers -WebSession $session
      if (-not ($me.Content | ConvertFrom-Json).user.email) { $fails += "sessão (/auth/me)" }
      $courses = Invoke-WebRequest -UseBasicParsing -TimeoutSec 30 -Uri "$base/api/courses" -Headers $headers -WebSession $session
      if (@($courses.Content | ConvertFrom-Json).Count -lt 1) { $fails += "lista de cursos vazia" }
    } catch {
      $fails += "login/sessão ($($_.Exception.Message -replace '\s+', ' '))"
    } finally {
      try {
        $null = Invoke-WebRequest -UseBasicParsing -TimeoutSec 15 -Method Post -Uri "$base/api/auth/sign-out" `
          -Headers $headers -ContentType "application/json" -Body "{}" -WebSession $session
      } catch { }
    }
  }
  return ,$fails
}

function Read-State {
  if (Test-Path $StateFile) {
    try { return Get-Content $StateFile -Raw | ConvertFrom-Json } catch { }
  }
  return [pscustomobject]@{ failures = 0; pausedUntil = ""; lastSmoke = "" }
}

function Save-State($State) { $State | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8 }

# ---------------------------------------------------------------- instalação
if ($Install) {
  $script = $MyInvocation.MyCommand.Path
  $arg = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -Env $Env"
  $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arg
  $every = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 2)
  $logon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
  $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($every, $logon) -Settings $settings `
    -Description "Vigia do LevelUSP ($Env): religa o que cair e testa" -Force | Out-Null
  Write-Host "Tarefa $TaskName criada (a cada 2 min e ao entrar no Windows). Log: $LogFile"
  exit 0
}
if ($Uninstall) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Write-Host "Tarefa $TaskName removida."
  exit 0
}

# ---------------------------------------------------------------- rodada
$mutex = New-Object System.Threading.Mutex($false, "Global\LevelUSP-vigia-$Env")
if (-not $mutex.WaitOne(0)) { Write-Host "Outra rodada do vigia está em andamento."; exit 0 }
try {
  if (-not (Test-Path $EnvFile)) { Write-Log "ERRO" "$EnvFile não existe"; exit 2 }
  $config = Read-EnvFile
  $webPort = if ($config["WEB_PORT"]) { $config["WEB_PORT"] } else { "3000" }
  $localUrl = "http://127.0.0.1:$webPort"
  $publicUrl = if ($config["PUBLIC_BASE_URL"]) { $config["PUBLIC_BASE_URL"] } else { $config["APP_ORIGIN"] }
  if ($publicUrl -and $publicUrl -match "^http://(localhost|127\.)") { $publicUrl = "" }
  $publicUrl = "$publicUrl".TrimEnd("/")

  $state = Read-State
  if ($state.pausedUntil -and (Get-Date) -lt [datetime]$state.pausedUntil) { exit 0 }

  $recovered = $false
  $problems = @()

  if (-not (Test-Docker)) {
    $recovered = $true
    if (-not (Start-DockerDesktop)) { $problems += "docker" }
  }

  if ($problems.Count -eq 0) {
    foreach ($svc in $Services) {
      if (-not (Test-ServiceOk (Get-ServiceState $svc))) {
        $recovered = $true
        if (-not (Repair-Service $svc)) { $problems += $svc; break }
      }
    }
  }

  if ($problems.Count -eq 0 -and -not (Test-Health $localUrl)) {
    $recovered = $true
    Write-Log "AÇÃO" "health local falhou com os containers saudáveis: reiniciando api e web"
    foreach ($svc in @("api", "web")) {
      $null = Invoke-Compose @("restart", $svc)
      if (-not (Wait-ServiceHealthy $svc)) { $problems += $svc }
    }
    if (-not (Test-Health $localUrl)) { $problems += "health local" }
  }

  if ($problems.Count -eq 0 -and $publicUrl -and -not (Test-Health $publicUrl)) {
    $recovered = $true
    if ($publicUrl -match "\.ts\.net$") {
      Repair-Funnel $webPort
      Start-Sleep -Seconds 10
    }
    if (-not (Test-Health $publicUrl)) { $problems += "endereço público" }
  }

  $smokeDue = $Smoke -or $recovered -or -not $state.lastSmoke -or
    ((Get-Date) -gt ([datetime]$state.lastSmoke).AddMinutes($SmokeEveryMinutes))
  if ($problems.Count -eq 0 -and $smokeDue) {
    $fails = Invoke-SmokeTests $localUrl $publicUrl $config
    $state.lastSmoke = (Get-Date).ToString("o")
    if ($fails.Count -gt 0) { $problems += $fails; Write-Log "ERRO" ("testes de fumaça falharam: " + ($fails -join ", ")) }
    else { Write-Log "OK" ("testes de fumaça ok" + $(if ($recovered) { " depois da recuperação" } else { "" })) }
  }

  if ($problems.Count -gt 0) {
    $state.failures = [int]$state.failures + 1
    Write-Log "ERRO" ("rodada com problemas ({0}/{1}): {2}" -f $state.failures, $MaxFailures, ($problems -join ", "))
    if ($state.failures -ge $MaxFailures) {
      $state.pausedUntil = (Get-Date).AddMinutes($PauseMinutes).ToString("o")
      $state.failures = 0
      Write-Log "ERRO" "$MaxFailures rodadas seguidas sem recuperar: pausa de $PauseMinutes min. Verifique o log."
    }
    Save-State $state
    exit 1
  }

  if ([int]$state.failures -gt 0) { Write-Log "OK" "sistema recuperado" }
  $state.failures = 0
  $state.pausedUntil = ""
  Save-State $state
  exit 0
} finally {
  $mutex.ReleaseMutex()
  $mutex.Dispose()
}
