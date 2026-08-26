<#
.SYNOPSIS
    Detecta a versão do Windows e instala o Zabbix Agent (agent ou agent2)
    usando o instalador MSI oficial do repositório do Zabbix.

.DESCRIPTION
    Escrito por Nathan 'SLO0OW' Quadros
    10/12/2025

.PARAMETER ZabbixVersion
    Versão do Zabbix a instalar. Padrão: 7.4

.PARAMETER AgentType
    'agent' (clássico) ou 'agent2'. Padrão: agent2

.PARAMETER Server
    IP/host do Zabbix Server ou Proxy (checks passivos). Preenche Server=.

.PARAMETER ServerActive
    IP/host do Zabbix Server ou Proxy (checks ativos). Preenche ServerActive=.

.PARAMETER Hostname
    Hostname reportado ao Zabbix. Padrão: nome da máquina ($env:COMPUTERNAME).

.PARAMETER InstallDir
    Diretório de instalação. Padrão: C:\Program Files\Zabbix Agent (ou Agent2).

.PARAMETER NoStartService
    Se presente, não inicia/habilita o serviço automaticamente.

.EXAMPLE
    .\Install-ZabbixAgent.ps1 -Server 10.0.0.10 -ServerActive 10.0.0.10 -Hostname web01

.EXAMPLE
    .\Install-ZabbixAgent.ps1 -ZabbixVersion 6.4 -AgentType agent -Server zbx.exemplo.com
#>

[CmdletBinding()]
param(
    [string]$ZabbixVersion = "7.4",
    [ValidateSet("agent", "agent2")]
    [string]$AgentType = "agent2",
    [string]$Server = "",
    [string]$ServerActive = "",
    [string]$Hostname = $env:COMPUTERNAME,
    [string]$InstallDir = "",
    [switch]$NoStartService
)

$ErrorActionPreference = "Stop"

function Write-Info  { param($msg) Write-Host "[+] $msg" -ForegroundColor Green }
function Write-Warn2 { param($msg) Write-Host "[!] $msg" -ForegroundColor Yellow }
function Write-Err2  { param($msg) Write-Host "[x] $msg" -ForegroundColor Red }

# ----------------------------- Verifica privilégio de Admin -----------------------------
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Err2 "Execute este script como Administrador (PowerShell elevado)."
    exit 1
}

# ----------------------------- Detecta o SO -----------------------------
$os = Get-CimInstance -ClassName Win32_OperatingSystem
$osCaption = $os.Caption
$osVersion = [System.Environment]::OSVersion.Version
$osArch = (Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1).AddressWidth

$arch = if ($osArch -eq 64) { "x64" } else { "x86" }

Write-Info "SO detectado: $osCaption (build $($os.BuildNumber), arquitetura $arch)"
Write-Info "Versão do Zabbix a instalar: $ZabbixVersion ($AgentType)"

if (-not $InstallDir) {
    if ($AgentType -eq "agent2") {
        $InstallDir = "C:\Program Files\Zabbix Agent2"
    } else {
        $InstallDir = "C:\Program Files\Zabbix Agent"
    }
}

# ----------------------------- Monta URL do MSI -----------------------------
# Padrão de nome usado pelo repositório oficial do Zabbix:
# zabbix_agent-<versao_completa>-windows-<arch>-<tipo>.msi
# Ex: zabbix_agent2-7.0.14-windows-amd64-openssl.msi
$msiArch = if ($arch -eq "x64") { "amd64" } else { "i386" }

# Descobre a última versão "patch" (ex: 7.0 -> 7.0.14) consultando a página de downloads
$baseUrl = "https://cdn.zabbix.com/zabbix/binaries/stable/$ZabbixVersion"

Write-Info "Consultando versões disponíveis em $baseUrl ..."
try {
    $listing = Invoke-WebRequest -Uri "$baseUrl/" -UseBasicParsing
} catch {
    Write-Err2 "Não foi possível acessar $baseUrl. Verifique a versão informada (-ZabbixVersion) e a conectividade."
    exit 1
}

$patchVersions = ($listing.Links | Where-Object { $_.href -match "^\d+\.\d+\.\d+/$" }) |
    ForEach-Object { $_.href.TrimEnd('/') } |
    Sort-Object { [version]$_ } -Descending

if (-not $patchVersions) {
    Write-Err2 "Nenhuma versão patch encontrada para a linha $ZabbixVersion."
    exit 1
}

$fullVersion = $patchVersions[0]
Write-Info "Última versão encontrada para a linha $ZabbixVersion : $fullVersion"

$msiName = "zabbix_agent2-$fullVersion-windows-$msiArch-openssl.msi"
if ($AgentType -eq "agent") {
    $msiName = "zabbix_agent-$fullVersion-windows-$msiArch-openssl.msi"
}

$msiUrl = "$baseUrl/$fullVersion/$msiName"
$tmpMsi = Join-Path $env:TEMP $msiName

Write-Info "Baixando: $msiUrl"
try {
    Invoke-WebRequest -Uri $msiUrl -OutFile $tmpMsi -UseBasicParsing
} catch {
    Write-Err2 "Falha ao baixar o instalador. URL tentada: $msiUrl"
    Write-Err2 "Verifique se essa combinação de versão/arquitetura existe em $baseUrl/$fullVersion/"
    exit 1
}

# ----------------------------- Instala via MSI -----------------------------
Write-Info "Instalando $msiName silenciosamente em $InstallDir ..."

$msiArgs = @(
    "/i", "`"$tmpMsi`"",
    "/qn", "/norestart",
    "INSTALLFOLDER=`"$InstallDir`"",
    "SERVER=$Server",
    "SERVERACTIVE=$ServerActive",
    "HOSTNAME=$Hostname",
    "ENABLEPATH=1"
)

$proc = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
if ($proc.ExitCode -ne 0) {
    Write-Err2 "msiexec retornou código $($proc.ExitCode). Verifique o log em %TEMP% ou rode com /l*v para detalhar."
    exit 1
}

Write-Info "Instalação concluída."

Remove-Item $tmpMsi -ErrorAction SilentlyContinue

# ----------------------------- Ajusta configuração (garantia extra) -----------------------------
$confFile = if ($AgentType -eq "agent2") {
    Join-Path $InstallDir "zabbix_agent2.conf"
} else {
    Join-Path $InstallDir "zabbix_agentd.conf"
}

if (Test-Path $confFile) {
    Write-Info "Ajustando configuração em $confFile"
    $content = Get-Content $confFile

    if ($Server) {
        $content = $content -replace '^Server=.*', "Server=$Server"
    }
    if ($ServerActive) {
        $content = $content -replace '^ServerActive=.*', "ServerActive=$ServerActive"
    }
    if ($Hostname) {
        $content = $content -replace '^Hostname=.*', "Hostname=$Hostname"
    }

    Set-Content -Path $confFile -Value $content -Encoding ASCII
} else {
    Write-Warn2 "Arquivo de configuração $confFile não encontrado — pulando ajustes automáticos."
}

# ----------------------------- Serviço -----------------------------
$serviceName = if ($AgentType -eq "agent2") { "Zabbix Agent 2" } else { "Zabbix Agent" }

if (-not $NoStartService) {
    Write-Info "Habilitando e (re)iniciando o serviço '$serviceName'"
    try {
        Set-Service -Name $serviceName -StartupType Automatic
        Restart-Service -Name $serviceName -ErrorAction Stop
        Get-Service -Name $serviceName | Format-Table -AutoSize
    } catch {
        Write-Warn2 "Não foi possível iniciar o serviço automaticamente: $_"
        Write-Warn2 "Verifique o nome exato do serviço com: Get-Service *zabbix*"
    }
} else {
    Write-Warn2 "-NoStartService usado: serviço não foi iniciado/habilitado automaticamente."
}

Write-Info "Arquivo de configuração: $confFile"
if ($Server) { Write-Info "Server=$Server" }
if ($ServerActive) { Write-Info "ServerActive=$ServerActive" }
Write-Info "Concluído."