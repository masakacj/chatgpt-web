#requires -Version 5.1
# Switch existing DevSpace OneClick from Quick to account-owned Named Tunnel.
[CmdletBinding()]
param([string]$Root='D:\DevSpaceOneClick',[string]$Hostname='devspace-devwhite.78175132.xyz')
$ErrorActionPreference='Stop'
function Say($s){Write-Host "[DevSpace Named] $s"}
function SaveJson($file,$obj){
  $tmp=$file+'.new-'+[guid]::NewGuid().ToString('N')
  [IO.File]::WriteAllText($tmp,($obj|ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))
  Move-Item -LiteralPath $tmp -Destination $file -Force
}
$Root=[IO.Path]::GetFullPath($Root)
$priv=Join-Path $Root 'private'
$runtime=Join-Path $priv 'runtime.json'
$deploy=Join-Path $priv 'deployment.json'
$startup=Join-Path $Root 'start-hidden.ps1'
$installer=Join-Path $Root 'installer.mjs'
foreach($f in @($runtime,$deploy,$startup,$installer)){
 if(-not(Test-Path -LiteralPath $f -PathType Leaf)){throw "Missing $f"}
}
if($Hostname -notmatch '^[a-z0-9][a-z0-9.-]*[a-z0-9]$'){throw 'Invalid hostname'}
$url='https://'+$Hostname
$cfg=Get-Content $runtime -Raw|ConvertFrom-Json
$old=Get-Content $deploy -Raw|ConvertFrom-Json
if($cfg.mode -notin @('quick','named')){throw 'Unsupported deployment mode'}
if($cfg.mode -eq 'named' -and $cfg.publicUrl -ne $url){throw 'Already assigned to another Named Tunnel'}
if($old.mode -eq 'named' -and $old.publicUrl -ne $url){throw 'Another Named Tunnel is stored'}
if([int]$cfg.port -ne 7676){throw "Unexpected port $($cfg.port)"}
foreach($f in @($cfg.cli,$cfg.cloudflared)){if(-not(Test-Path -LiteralPath $f -PathType Leaf)){throw "Missing $f"}}
Say "Target: $url/mcp"
Say 'Paste Cloudflare tunnel CONNECTOR token, not Cloudflare account API token.'
$secure=Read-Host 'Connector token' -AsSecureString
$ptr=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try{$token=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr).Trim()}
finally{[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)}
if($token.Length -lt 32 -or $token -match '\s'){throw 'Invalid connector token'}

# Back up configuration, without exposing secrets in console.
$backup=Join-Path $Root ('backup-named-'+(Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $backup -Force|Out-Null
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
& icacls.exe $backup '/inheritance:r' '/grant:r' ('*'+$sid+':(OI)(CI)F') '*S-1-5-18:(OI)(CI)F'|Out-Null
if($LASTEXITCODE -ne 0){throw 'Could not protect backup folder'}
foreach($f in @($runtime,$deploy,(Join-Path $priv 'devspace\config.jsonc'),(Join-Path $priv 'tunnel-token'))){
 if(Test-Path -LiteralPath $f){Copy-Item -LiteralPath $f -Destination (Join-Path $backup ([IO.Path]::GetFileName($f))) -Force}
}
# Stop only descendants of this OneClick supervisor/deployer.
$procs=@(Get-CimInstance Win32_Process)
$leaders=@($procs|Where-Object{$_.Name -eq 'node.exe' -and $_.CommandLine -and $_.CommandLine.Contains($installer) -and $_.CommandLine -match '\b(supervise|deploy)\b'})
$ids=New-Object 'System.Collections.Generic.HashSet[int]'
foreach($x in $leaders){[void]$ids.Add([int]$x.ProcessId)}
do{
 $changed=$false
 foreach($x in $procs){
  if($ids.Contains([int]$x.ParentProcessId)){
   if($ids.Add([int]$x.ProcessId)){$changed=$true}
  }
 }
}while($changed)
Say "Stopping $($ids.Count) OneClick processes"
foreach($x in @($procs|Where-Object{$ids.Contains([int]$_.ProcessId) -and -not($leaders.ProcessId -contains $_.ProcessId)})){
 Stop-Process -Id $x.ProcessId -Force -ErrorAction SilentlyContinue
}
foreach($x in $leaders){Stop-Process -Id $x.ProcessId -Force -ErrorAction SilentlyContinue}
Start-Sleep -Seconds 2
if(@(Get-CimInstance Win32_Process|Where-Object{$ids.Contains([int]$_.ProcessId)}).Count){throw 'Managed process still active'}

$tokenFile=Join-Path $priv 'tunnel-token'
[IO.File]::WriteAllText($tokenFile,($token+[Environment]::NewLine),[Text.Encoding]::ASCII)
Remove-Variable token
& icacls.exe $priv '/inheritance:r' '/grant:r' ('*'+$sid+':(OI)(CI)F') '*S-1-5-18:(OI)(CI)F'|Out-Null
if($LASTEXITCODE -ne 0){throw 'Private ACL failed'}
$cfg.mode='named'
$cfg.publicUrl=$url
SaveJson $runtime $cfg
SaveJson $deploy ([ordered]@{mode='named';name='devspace-devwhite';publicUrl=$url;port=7676;tunnelTokenFile=$tokenFile})
# Remove obsolete receipt. For PID/lock files, only remove stale entries.
Remove-Item (Join-Path $Root 'receipt.json') -Force -ErrorAction SilentlyContinue
foreach($n in @('supervisor.pid','install.lock')){
 $f=Join-Path $Root $n
 if(Test-Path $f){
  $v=(Get-Content $f -Raw).Trim();$id=0
  if([int]::TryParse($v,[ref]$id) -and (Get-Process -Id $id -ErrorAction SilentlyContinue)){throw "Active $n owner: $id"}
  Remove-Item $f -Force
 }
}
Say 'Starting named tunnel'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $startup
if($LASTEXITCODE -ne 0){throw 'Startup failed'}
for($i=0;$i -lt 40;$i++){
 Start-Sleep -Seconds 2
 $f=Join-Path $Root 'receipt.json'
 if(Test-Path $f){
  try{
   $r=Get-Content $f -Raw|ConvertFrom-Json
   if($r.status -eq 'ready' -and $r.mcpUrl -eq ($url+'/mcp')){
    Say "READY $($r.mcpUrl)"
    Say "Backup: $backup"
    Say 'Use Owner OAuth to connect your MCP client.'
    exit 0
   }
  }catch{}
 }
}
Say 'Not ready: inspect logs on the Windows machine.'
foreach($n in @('cloudflared.log','devspace.log','supervisor-err.log')){
 $f=Join-Path $Root ('logs\'+$n)
 if(Test-Path $f){
  Say ('--- '+$n+' ---')
  Get-Content $f -Tail 10|Where-Object{$_ -notmatch '(?i)(token|authorization:|secret|password)'}
 }
}
throw "Named Tunnel not verified; backup at $backup"
