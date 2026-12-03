$ErrorActionPreference = 'SilentlyContinue'
$R = 'C:\esx-gocu-windows-rapor.txt'
$out = New-Object System.Collections.Generic.List[string]
function Y($s) { $out.Add([string]$s) }
function B($s) { Y ''; Y "--- $s ---" }

$os = Get-CimInstance Win32_OperatingSystem
Y "=== esx-gocu-windows-kontrol | $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | $env:COMPUTERNAME | $($os.Caption) | build $($os.BuildNumber) ==="

B 'Firmware / Secure Boot / TPM'
$fw = $env:firmware_type; if (-not $fw) { $fw = (Get-ComputerInfo -Property BiosFirmwareType).BiosFirmwareType }
Y "firmware: $fw"
try { Y "secure boot: $(Confirm-SecureBootUEFI)" } catch { Y 'secure boot: yok/BIOS' }
$tpm = Get-CimInstance -Namespace root\cimv2\security\microsofttpm -ClassName Win32_Tpm
Y "TPM: $(if ($tpm) { 'var (etkin: ' + $tpm.IsEnabled_InitialValue + ')' } else { 'yok' })"
Y "SMBIOS UUID: $((Get-CimInstance Win32_ComputerSystemProduct).UUID)"

B 'BitLocker'
$bl = Get-CimInstance -Namespace root\cimv2\security\microsoftvolumeencryption -ClassName Win32_EncryptableVolume
if ($bl) { foreach ($v in $bl) { Y "$($v.DriveLetter) koruma: $($v.ProtectionStatus) (0=kapali 1=acik)" } } else { Y 'BitLocker yok/kapali' }

B 'Lisans'
Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND Name LIKE 'Windows%'" |
  ForEach-Object { Y "$($_.Name) | durum $($_.LicenseStatus) (1=etkin) | kanal $($_.ProductKeyChannel)" }

B 'Disk denetleyicileri'
Get-PnpDevice -Class SCSIAdapter,HDC -PresentOnly | ForEach-Object { Y "$($_.FriendlyName) | $($_.InstanceId)" }
B 'Diskler / bolumler'
Get-Disk | ForEach-Object { Y "Disk $($_.Number) $([math]::Round($_.Size/1GB)) GB | $($_.PartitionStyle) | $($_.FriendlyName)" }
Get-Volume | Where-Object DriveLetter | ForEach-Object { Y "$($_.DriveLetter): $($_.FileSystem) $([math]::Round($_.Size/1GB)) GB, bos $([math]::Round($_.SizeRemaining/1GB)) GB" }

B 'Ag kartlari ve IP'
Get-NetAdapter | ForEach-Object { Y "$($_.Name) | $($_.InterfaceDescription) | MAC $($_.MacAddress) | $($_.Status)" }
Get-NetIPConfiguration -Detailed | ForEach-Object {
  $dhcp = (Get-NetIPInterface -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4).Dhcp
  Y "$($_.InterfaceAlias): IPv4 $($_.IPv4Address.IPAddress -join ',')/$($_.IPv4Address.PrefixLength -join ',') | gw $($_.IPv4DefaultGateway.NextHop -join ',') | DNS $($_.DNSServer | Where-Object AddressFamily -eq 2 | ForEach-Object { $_.ServerAddresses -join ',' }) | DHCP $dhcp"
}
Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
  ForEach-Object { Y "  adres $($_.IPAddress)/$($_.PrefixLength) $($_.InterfaceAlias) ($($_.PrefixOrigin))" }

B 'VMware Tools / virtio'
$vt = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' | Where-Object DisplayName -like 'VMware Tools*'
Y "VMware Tools: $(if ($vt) { $vt.DisplayVersion } else { 'yok' })"
$vg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' | Where-Object DisplayName -like 'Virtio-win*'
Y "virtio-win guest tools: $(if ($vg) { $vg.DisplayVersion } else { 'yok' })"
foreach ($s in 'vioscsi','viostor','netkvm','QEMU-GA','storahci','LSI_SAS','LSI_SCSI','pvscsi') {
  $k = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$s"
  Y "servis $s : $(if ($k) { 'Start=' + $k.Start + ' (0=acilista yuklenir)' } else { 'yok' })"
}
$drv = pnputil /enum-drivers | Out-String
foreach ($d in 'vioscsi','viostor','netkvm') { Y "surucu deposunda $d : $(if ($drv -match $d) { 'var' } else { 'yok' })" }

B 'Roller / diger'
Get-WindowsFeature | Where-Object { $_.Installed -and $_.FeatureType -eq 'Role' } | ForEach-Object { Y "rol: $($_.Name)" }
$pend = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
Y "bekleyen yeniden baslatma: $pend"
Y "son acilis: $($os.LastBootUpTime)"
Y "vCPU: $((Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors) | RAM: $([math]::Round($os.TotalVisibleMemorySize/1MB,1)) GB"

$out | Set-Content -Path $R -Encoding UTF8
$out | ForEach-Object { Write-Output $_ }
Write-Output "Rapor: $R"
