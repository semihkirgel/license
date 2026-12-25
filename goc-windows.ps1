# esx-gocu-windows-ag.ps1 - ESXi -> Proxmox gocunde Windows ag ayarini (statik IP) yeni karta tasir.
#
# Sorun: Proxmox'ta ag karti virtio (Red Hat VirtIO Ethernet) olur; Windows bunu YENI kart sayar,
# eski karttaki statik IP ayari gizli (artik olmayan) kartta kalir, yeni kart DHCP'ye duser.
# Cozum: VMware'deyken ayari kaydet; Proxmox'taki ilk acilista ayni MAC'li virtio karta uygula.
#
# Kullanim (yonetici PowerShell):
#   VMware'de, gocten once:   powershell -ExecutionPolicy Bypass -File .\esx-gocu-windows-ag.ps1 -Kaydet
#       C:\esx-gocu\ag.json yazar, betigi C:\esx-gocu\ altina kopyalar, acilista SYSTEM olarak
#       calisan "esx-gocu-ag" zamanlanmis gorevini kaydeder. VMware'de acilislarda gorev hicbir sey yapmaz.
#   Proxmox'ta (gorev kendisi calistirir):  ... -Uygula
#       Yalniz uretici QEMU ise ve kaydedilen MAC'li kart VirtIO ise: eski gizli karti kaldirir,
#       IP/ag gecidi/DNS'i uygular, karti eski adiyla adlandirir, ag profilini (Public/Private) geri
#       koyar, ag gecidine ping atar, basariliysa gorevi siler. Gunluk: C:\esx-gocu\ag.log
#   Geri alma (gorevi ve dosyalari siler, ag ayarina dokunmaz):  ... -Iptal
param([switch]$Kaydet, [switch]$Uygula, [switch]$Iptal)
$ErrorActionPreference = 'Stop'
$D = 'C:\esx-gocu'; $J = "$D\ag.json"; $LOG = "$D\ag.log"; $GOREV = 'esx-gocu-ag'
function L($s) { $t = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $s"; Write-Output $t; Add-Content -Path $LOG -Value $t -Encoding UTF8 }

if ($Kaydet) {
  New-Item -ItemType Directory -Path $D -Force | Out-Null
  $kartlar = @()
  foreach ($na in Get-NetAdapter -Physical | Where-Object Status -eq 'Up') {
    $i = $na.ifIndex
    $v4 = @(Get-NetIPAddress -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object PrefixOrigin -eq 'Manual' |
            ForEach-Object { @{ ip = $_.IPAddress; on = [int]$_.PrefixLength } })
    $v6 = @(Get-NetIPAddress -InterfaceIndex $i -AddressFamily IPv6 -ErrorAction SilentlyContinue | Where-Object PrefixOrigin -eq 'Manual' |
            ForEach-Object { @{ ip = $_.IPAddress; on = [int]$_.PrefixLength } })
    $gw4 = @(Get-NetRoute -InterfaceIndex $i -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object NextHop)
    $gw6 = @(Get-NetRoute -InterfaceIndex $i -DestinationPrefix '::/0' -ErrorAction SilentlyContinue | Where-Object NextHop -ne '::' | ForEach-Object NextHop)
    $dns4 = @((Get-DnsClientServerAddress -InterfaceIndex $i -AddressFamily IPv4).ServerAddresses)
    $dns6 = @((Get-DnsClientServerAddress -InterfaceIndex $i -AddressFamily IPv6).ServerAddresses | Where-Object { $_ -notlike 'fec0:*' })
    $prof = (Get-NetConnectionProfile -InterfaceIndex $i -ErrorAction SilentlyContinue).NetworkCategory
    $dhcp = (Get-NetIPInterface -InterfaceIndex $i -AddressFamily IPv4).Dhcp
    if ($dhcp -eq 'Enabled') { Write-Output "UYARI: $($na.Name) DHCP kullaniyor; tasinacak statik ayar yok, atlaniyor"; continue }
    $kartlar += @{ ad = $na.Name; mac = $na.MacAddress; aciklama = $na.InterfaceDescription; pnp = $na.PnPDeviceID
                   v4 = $v4; gw4 = $gw4; dns4 = $dns4; v6 = $v6; gw6 = $gw6; dns6 = $dns6; profil = "$prof"; mtu = [int]$na.MtuSize }
  }
  if ($kartlar.Count -eq 0) { Write-Output 'Statik IP li kart bulunamadi, hicbir sey yazilmadi.'; exit 1 }
  @{ tarih = (Get-Date -Format 's'); bilgisayar = $env:COMPUTERNAME; kartlar = $kartlar } | ConvertTo-Json -Depth 6 | Set-Content -Path $J -Encoding UTF8
  if ($PSCommandPath -ne "$D\esx-gocu-windows-ag.ps1") { Copy-Item -Path $PSCommandPath -Destination "$D\esx-gocu-windows-ag.ps1" -Force }
  $a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$D\esx-gocu-windows-ag.ps1`" -Uygula"
  $t = New-ScheduledTaskTrigger -AtStartup
  $p = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
  Register-ScheduledTask -TaskName $GOREV -Action $a -Trigger $t -Principal $p -Settings $s -Force | Out-Null
  L "KAYDET: $J yazildi, '$GOREV' gorevi kaydedildi"
  Get-Content $J | Write-Output
  exit 0
}

if ($Iptal) {
  Unregister-ScheduledTask -TaskName $GOREV -Confirm:$false -ErrorAction SilentlyContinue
  Write-Output "'$GOREV' gorevi silindi. $D klasorunu elle silebilirsiniz (ag.log icin bakmak isteyebilirsiniz)."
  exit 0
}

if ($Uygula) {
  if (-not (Test-Path $J)) { L "UYGULA: $J yok, cikiyorum"; exit 1 }
  $uretici = (Get-CimInstance Win32_ComputerSystem).Manufacturer
  if ($uretici -ne 'QEMU') { L "UYGULA: uretici '$uretici' (QEMU degil), islem yok"; exit 0 }
  $kayit = Get-Content $J -Raw | ConvertFrom-Json
  $hepsiTamam = $true
  foreach ($k in @($kayit.kartlar)) {
    # PowerShell 5.1: tek elemanli diziler JSON'dan tekil donebilir; hepsini diziye cevir
    foreach ($a in 'v4','gw4','dns4','v6','gw6','dns6') { $k.$a = @($k.$a | Where-Object { $_ }) }
    # yeni kartin surucusu ilk acilista birkac saniye-dakika icinde kurulur; en cok 5 dk bekle
    $na = $null
    for ($n = 0; $n -lt 60 -and -not $na; $n++) {
      $na = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.MacAddress -eq $k.mac -and $_.InterfaceDescription -like '*VirtIO*' }
      if (-not $na) { Start-Sleep -Seconds 5 }
    }
    if (-not $na) { L "UYGULA: MAC $($k.mac) li VirtIO kart 5 dk icinde gorunmedi"; $hepsiTamam = $false; continue }
    $i = $na.ifIndex
    $var = @(Get-NetIPAddress -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object IPAddress)
    if ($k.v4.Count -gt 0 -and @($k.v4 | Where-Object { $var -notcontains $_.ip }).Count -eq 0) { L "UYGULA: $($na.Name) zaten ayarli"; continue }
    L "UYGULA: yeni kart '$($na.Name)' ($($na.InterfaceDescription), ifIndex $i), eski '$($k.ad)' ($($k.aciklama))"
    # eski (artik olmayan) karti kaldir: eski IP ayari ve 'Ethernet0' adi onda kalir
    $eski = Get-PnpDevice -InstanceId $k.pnp -ErrorAction SilentlyContinue
    if ($eski -and $eski.Status -ne 'OK') {
      $r = pnputil /remove-device "$($k.pnp)" 2>&1 | Out-String; L "eski kart kaldirildi: $($k.pnp) | $($r.Trim() -replace '\s+',' ')"
    } elseif ($eski) { L "UYARI: eski kart hala calisir durumda ($($eski.Status)); kaldirmiyorum" }
    try {
      Set-NetIPInterface -InterfaceIndex $i -AddressFamily IPv4 -Dhcp Disabled
      Get-NetRoute -InterfaceIndex $i -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false
      Get-NetIPAddress -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
      $ilk = $true
      foreach ($a in $k.v4) {
        if ($ilk -and $k.gw4.Count -gt 0) { New-NetIPAddress -InterfaceIndex $i -IPAddress $a.ip -PrefixLength $a.on -DefaultGateway $k.gw4[0] | Out-Null }
        else { New-NetIPAddress -InterfaceIndex $i -IPAddress $a.ip -PrefixLength $a.on | Out-Null }
        $ilk = $false; L "IPv4 $($a.ip)/$($a.on)"
      }
      if ($k.dns4.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $i -ServerAddresses $k.dns4; L "DNS $($k.dns4 -join ',')" }
      $ilk = $true
      foreach ($a in $k.v6) {
        if ($ilk -and $k.gw6.Count -gt 0) { New-NetIPAddress -InterfaceIndex $i -IPAddress $a.ip -PrefixLength $a.on -DefaultGateway $k.gw6[0] | Out-Null }
        else { New-NetIPAddress -InterfaceIndex $i -IPAddress $a.ip -PrefixLength $a.on | Out-Null }
        $ilk = $false; L "IPv6 $($a.ip)/$($a.on)"
      }
      if ($k.dns6.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $i -ServerAddresses (@($k.dns4) + @($k.dns6)) }
      if ($k.mtu -gt 0 -and $k.mtu -ne 1500) { Set-NetIPInterface -InterfaceIndex $i -NlMtuBytes $k.mtu; L "MTU $($k.mtu)" }
    } catch { L "HATA: $($_.Exception.Message)"; $hepsiTamam = $false; continue }
    if ($na.Name -ne $k.ad) {
      try { Rename-NetAdapter -Name $na.Name -NewName $k.ad; L "kart adi '$($na.Name)' -> '$($k.ad)'" }
      catch { L "UYARI: kart adi degistirilemedi (onemsiz): $($_.Exception.Message)" }
    }
    if ($k.profil -in 'Public','Private') {
      Start-Sleep -Seconds 10
      try { Set-NetConnectionProfile -InterfaceIndex $i -NetworkCategory $k.profil; L "ag profili $($k.profil)" } catch { L "UYARI: ag profili ayarlanamadi: $($_.Exception.Message)" }
    }
    if ($k.gw4.Count -gt 0) {
      $ok = $false
      for ($n = 0; $n -lt 6 -and -not $ok; $n++) { $ok = Test-Connection -ComputerName $k.gw4[0] -Count 1 -Quiet; if (-not $ok) { Start-Sleep -Seconds 5 } }
      L "ag gecidi $($k.gw4[0]) ping: $(if ($ok) { 'CEVAP VAR' } else { 'CEVAP YOK' })"
      if (-not $ok) { $hepsiTamam = $false }
    }
  }
  if ($hepsiTamam) { Unregister-ScheduledTask -TaskName $GOREV -Confirm:$false -ErrorAction SilentlyContinue; L "TAMAM: '$GOREV' gorevi silindi" }
  else { L "EKSIK: gorev bir sonraki acilista yeniden deneyecek; konsoldan $LOG dosyasina bakin" }
  exit 0
}

Write-Output 'Kullanim: -Kaydet (VMware de, gocten once) | -Uygula (Proxmox ta gorev calistirir) | -Iptal'
exit 1
