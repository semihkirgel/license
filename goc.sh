#!/bin/bash
# esx-gocu-hazirlik.sh - ESXi -> Proxmox gocu oncesi Linux guest hazirligi
# VMware'de, VM calisirken calistirilir; kesinti yaratmaz.
#
# Kullanim (root):
#   bash esx-gocu-hazirlik.sh               yalniz kontrol: hicbir seyi degistirmez, rapor yazar
#   bash esx-gocu-hazirlik.sh --uygula      eksikleri duzeltir (once yedek alir), sonra yeniden kontrol eder
#   bash esx-gocu-hazirlik.sh --trim        Storage vMotion'dan HEMEN once: fstrim + swap alani discard
#                                           (yalniz VMware diske UNMAP geciriyorsa etkili)
#   --uygula ve --trim birlikte verilebilir.
# Rapor : /root/esx-gocu-hazirlik-rapor.txt  (bu dosyayi gonder)
# Yedek : /root/esx-gocu-hazirlik-yedek-<zaman>/  (degisen her dosyanin ozgun hali, ayni yol altinda)
# Cikis : 0 hazir | 1 eksik var | 2 desteklenmeyen sistem
# Destek: systemd'li RHEL ailesi 7-10 (Alma, Rocky, CentOS, RHEL, Oracle, CloudLinux), Debian 8+ / Ubuntu 16.04+, SUSE;
#         RHEL ailesi 6 (CentOS/CloudLinux/RHEL/Oracle/Scientific 6; systemd yok -> "EL6 kipi", asagida).
#         Desteklenmez (cikis 2, elle hazirla): Ubuntu 14.04, Debian 7, EL5 ve oncesi (systemd/dracut yok).
# Uyum : bash 4.1 (EL6) ile uyumlu yazildi; [[ ]], mapfile, declare -n kullanilmadi.
#
# --uygula ne yapar:
#  1. virtio suruculerini (virtio_pci virtio_scsi virtio_blk virtio_net) kurulu TUM kernel'lerin initramfs'ine
#     ekler. Sebep: dracut hostonly initramfs'te yalniz VMware surucusu var -> Proxmox'ta kok disk bulunamaz.
#  2. Ag arayuzunun adini MAC'e sabitler (/etc/systemd/network/10-esx-gocu-<ad>.link). Sebep: surucu
#     vmxnet3/e1000 -> virtio_net olunca ad degisir (ens192 -> ens18); IP ayari, firewalld bolgesi,
#     iptables "-i ens192" kurallari eski ada bagli. NetworkManager varsa baglantiyi ayrica MAC'e baglar.
#     .link initramfs'te yoksa initramfs'i yeniden olusturur (yoksa ad initramfs'te ens18 olur; VM 147).
#  3. qemu-guest-agent kurar (Proxmox'ta duzgun kapatma, fstrim, IP gorunumu).
#     Paket aynadan kalkmissa arsivden (archive.debian.org / old-releases.ubuntu.com) kurar; sources.list degismez.
#     AlmaLinux 8'de imza hatasi verirse yeni AlmaLinux OS 8 anahtarini parmak iziyle dogrulayip ekler.
#  4. fstab'daki swap satirlarina discard ekler (swap alani thin diskte yer tutmasin).
#  5. LVM devices file (/etc/lvm/devices/system.devices) varsa kenara alir. Sebep: dosya diski VMware
#     kimligiyle tanir; Proxmox'ta kimlik degisir, LVM diski gormez, sistem acilmaz.
#  6. cloud-init etkinse kapatir. Sebep: Proxmox'ta "yeni makine" sanip agi DHCP'ye, SSH anahtarlarini
#     sifirlayabilir.
# Yalniz raporlar: calisan kernel varsayilan kernel degilse (once VMware'de reboot), EFI yedek
# onyukleyicisi, fstab/cmdline'da diske ozel yollar, LVM filtreleri, disklerin UNMAP destegi,
# fstab swap / resume= / rd.lvm.lv aygiti diskte yoksa (EKSIK; elle duzeltilir, komutlar mesajda).
#
# EL6 kipi (2026-12-18, 27079-33209 CentOS 6.8 gocunden; Proxmox'ta ilk acilista ag ve ajan calisti):
#  - initramfs: yalniz virtio_pci virtio_scsi virtio_blk aranir. EL6 dracut genel (hostonly olmayan) initramfs
#    yapar, bunlar zaten icindedir. virtio_net initramfs'te gerekmez: ad kok diskteki udev kuralindan verilir.
#    virtio_scsi 2.6.32-279 (6.3) oncesi cekirdekte yok -> o kernel'le Proxmox'ta disk sata0.
#  - ag: .link/NetworkManager yerine /etc/udev/rules.d/70-persistent-net.rules (MAC -> ethX, DRIVERS=="?*")
#    ve ifcfg-ethX (HWADDR = MAC) denetlenir. MAC'in kurali yoksa --uygula kural satirini ekler.
#  - qemu-guest-agent: EL6 depolari kapali; vault.centos.org'daki son EL6 paketi (0.12.1.2-2.506.el6_10.8,
#    SHA256 sabit) indirilir (ya da /root'ta hazir duruyorsa o kullanilir), yum localinstall + chkconfig on.
#    VMware'de baslatilmaz (virtio-serial kanali yok). Proxmox'ta guest-fstrim ve fsfreeze destekli (sinandi).
#  - swap'a discard eklenmez (EL6 swapon'da sinanmadi); --trim, fstrim -a yerine ext4/xfs noktalarini tek tek.
#  - cloud-init chkconfig ile kapatilir (EL6 cloud-init /etc/cloud/cloud-init.disabled'i tanimaz).

set -u
export LC_ALL=C
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

UYGULA=0; TRIM=0
for a in "$@"; do
  case $a in
    --uygula) UYGULA=1 ;;
    --trim) TRIM=1 ;;
    -h|--help) sed -n '2,/^$/p' "$0"; exit 0 ;;
    *) echo "bilinmeyen secenek: $a (gecerli: --uygula --trim)"; exit 2 ;;
  esac
done

R=${RAPOR:-/root/esx-gocu-hazirlik-rapor.txt}
FSTAB=${FSTAB:-/etc/fstab}
KCMD=${KCMD:-/proc/cmdline}
GRUBDEF=${GRUBDEF:-/etc/default/grub}
IRT_RESUME=${IRT_RESUME:-/etc/initramfs-tools/conf.d/resume}
ZAMAN=$(date +%Y%m%d-%H%M%S)
YEDEK=/root/esx-gocu-hazirlik-yedek-$ZAMAN
MODS="virtio_pci virtio_scsi virtio_blk virtio_net"
DRACUT_CONF=/etc/dracut.conf.d/90-virtio.conf
LINKDIR=/etc/systemd/network
LVMDEV=/etc/lvm/devices/system.devices
OS_RELEASE=${OS_RELEASE:-/etc/os-release}
RH_RELEASE=${RH_RELEASE:-/etc/redhat-release}
UDEV_NET=${UDEV_NET:-/etc/udev/rules.d/70-persistent-net.rules}
IFCFG_DIR=${IFCFG_DIR:-/etc/sysconfig/network-scripts}
QGA6_URL=https://vault.centos.org/6.10/updates/x86_64/Packages/qemu-guest-agent-0.12.1.2-2.506.el6_10.8.x86_64.rpm
QGA6_SHA=a4fd9d13950bd622a0349d761f720561d2837a4d81bba234a59b735b27049627
ALMA8_URL=https://repo.almalinux.org/almalinux/RPM-GPG-KEY-AlmaLinux
ALMA8_FPR=BC5EDDCADF502C077F1582882AE81E8ACED7258B
EKSIK=0; UYARI=0; YENIDEN_INITRD=0; EL6=0

say()    { printf '%s\n' "$*" | tee -a "$R"; }
tamam()  { say "[TAMAM] $*"; }
eksik()  { say "[EKSIK] $*"; EKSIK=$((EKSIK + 1)); }
uyari()  { say "[UYARI] $*"; UYARI=$((UYARI + 1)); }
bilgi()  { say "[BILGI] $*"; }
yap()    { say "  -> $*"; }
hata()   { say "  !! HATA: $*"; }
cikti()  { "$@" 2>&1 | sed 's/^/    /' | tee -a "$R"; }
yedekle(){
  local f
  for f in "$@"; do
    [ -e "$f" ] || continue
    [ -e "$YEDEK$f" ] && continue
    mkdir -p "$YEDEK$(dirname "$f")" && cp -a "$f" "$YEDEK$f"
  done
}

# ---------- dagitim ----------
ID=""; ID_LIKE=""; PRETTY_NAME=""
if [ -s "$OS_RELEASE" ]; then
  # shellcheck disable=SC1090
  . "$OS_RELEASE"
elif [ -r "$RH_RELEASE" ]; then
  # EL6'da os-release yok (CentOS/CloudLinux/RHEL/Oracle/Scientific 6)
  ID=rhel; PRETTY_NAME=$(head -1 "$RH_RELEASE")
fi
PRETTY_NAME=${PRETTY_NAME:-bilinmiyor}
case " $ID $ID_LIKE " in
  *" rhel "*|*" centos "*|*" fedora "*|*" ol "*|*" almalinux "*|*" rocky "*|*" cloudlinux "*) AILE=el ;;
  *" debian "*|*" ubuntu "*) AILE=deb ;;
  *suse*|*" sles "*) AILE=suse ;;
  *) AILE="" ;;
esac
# EL6: systemd yok + "release 6.x". EL5 ve oncesi (dracut yok) desteklenmez.
if [ "$AILE" = el ] && [ ! -d /run/systemd/system ] && grep -qE 'release 6([. ]|$)' "$RH_RELEASE" 2>/dev/null; then
  EL6=1
  MODS="virtio_pci virtio_scsi virtio_blk"
fi

# ---------- kernel / initramfs ----------
kerneller(){
  local d k
  for d in /lib/modules/*; do
    [ -d "$d" ] || continue
    k=${d##*/}
    [ -e "/boot/vmlinuz-$k" ] && echo "$k"
  done
}
initrd_yolu(){
  case $AILE in
    el) echo "/boot/initramfs-$1.img" ;;
    deb) echo "/boot/initrd.img-$1" ;;
    suse) echo "/boot/initrd-$1" ;;
  esac
}
initrd_liste(){ if [ "$AILE" = deb ]; then lsinitramfs "$1" 2>/dev/null; else lsinitrd "$1" 2>/dev/null; fi; }
gomulu(){ grep -q "/$2\.ko" "/lib/modules/$1/modules.builtin" 2>/dev/null; }
modul_dosyasi_var(){ [ -n "$(find "/lib/modules/$1" -name "$2.ko*" -print -quit 2>/dev/null)" ]; }
# initramfs'e eklenmesi gereken (en az bir kernel'de gomulu olmayan) moduller
gerekli_moduller(){
  local m k g
  for m in $MODS; do
    g=1
    for k in $(kerneller); do gomulu "$k" "$m" || { g=0; break; }; done
    [ "$g" = 0 ] && printf '%s ' "$m"
  done
}
# $1 kernel -> initramfs'te eksik moduller (bos = tamam), imaj yoksa IMAJ_YOK
initrd_eksik(){
  local k=$1 img liste m eks=""
  img=$(initrd_yolu "$k")
  [ -s "$img" ] || { echo IMAJ_YOK; return; }
  liste=$(initrd_liste "$img")
  for m in $MODS; do
    gomulu "$k" "$m" && continue
    printf '%s\n' "$liste" | grep -q "/$m\.ko" && continue
    if modul_dosyasi_var "$k" "$m"; then eks="$eks $m"; else eks="$eks $m(kernel'de-yok)"; fi
  done
  echo "${eks# }"
}
# $1 kernel -> initramfs'te olmasi gereken ama olmayan 10-esx-gocu-*.link dosyalari (bos = tamam)
# Sebep (VM 147, 2026-12-17, Ubuntu 18.04 MODULES=most): virtio_net initramfs'te yuklenir, udev orada
# .link'i bulamaz ve adi ens18 yapar; ad bir kez verilince (name_assign_type 4) kok diskteki udev
# .link'i artik uygulamaz -> IP ayari ens192'de kalir, ag gelmez. initramfs'e .link ancak yeniden
# olusturulunca girer (initramfs-tools udev hook'u ve dracut /etc/systemd/network/*.link'i kopyalar).
initrd_link_eksik(){
  local k=$1 img liste f eks=""
  ls "$LINKDIR"/10-esx-gocu-*.link >/dev/null 2>&1 || return 0
  img=$(initrd_yolu "$k")
  [ -s "$img" ] || return 0
  liste=$(initrd_liste "$img")
  # udev initramfs'te ad vermiyorsa ya da virtio_net orada yuklenmiyorsa ad kok diskte verilir: sorun yok
  printf '%s\n' "$liste" | grep -q '80-net-setup-link\.rules' || return 0
  gomulu "$k" virtio_net || printf '%s\n' "$liste" | grep -q '/virtio_net\.ko' || return 0
  for f in "$LINKDIR"/10-esx-gocu-*.link; do
    printf '%s\n' "$liste" | grep -qF "/${f##*/}" || eks="$eks ${f##*/}"
  done
  echo "${eks# }"
}

kontrol_initrd(){
  local k e l t=0 n=0
  for k in $(kerneller); do
    t=$((t + 1))
    e=$(initrd_eksik "$k")
    if [ "$e" = IMAJ_YOK ]; then uyari "kernel $k: initramfs imaji yok ($(initrd_yolu "$k")); bu kernel'le acilis denenmemeli"; continue; fi
    l=$(initrd_link_eksik "$k")
    case $e in
      *"virtio_scsi(kernel'de-yok)"*) eksik "kernel $k: initramfs'te eksik surucu: $e (virtio_scsi bu cekirdekte hic yok: bu kernel'le Proxmox'ta disk sata0 secilmeli)" ;;
      ?*) eksik "kernel $k: initramfs'te eksik surucu: $e" ;;
    esac
    [ -n "$l" ] && eksik "kernel $k: initramfs'te ad sabitleme dosyasi yok: $l (virtio_net initramfs'te yuklenip adi ens18 yapar, diskteki .link sonra uygulanmaz -> Proxmox'ta ag gelmez; --uygula initramfs'i yeniler)"
    [ -z "$e$l" ] && n=$((n + 1))
  done
  if [ "$t" -eq 0 ]; then eksik "kurulu kernel bulunamadi (/lib/modules/* + /boot/vmlinuz-*)"
  elif [ "$n" -eq "$t" ]; then tamam "initramfs'te virtio suruculeri ve varsa .link dosyalari: $n/$t kernel"
  fi
}

duzelt_initrd(){
  local k e img bos m gm
  gm=$(gerekli_moduller)
  case $AILE in
    el|suse)
      local eksik_conf=0
      for m in $gm; do grep -qs "$m" "$DRACUT_CONF" || eksik_conf=1; done
      if [ "$eksik_conf" = 1 ]; then
        yedekle "$DRACUT_CONF"
        mkdir -p /etc/dracut.conf.d
        printf '# esx-gocu-hazirlik %s: Proxmox (KVM) icin virtio suruculeri hostonly initramfs'"'"'e de girsin\nadd_drivers+=" %s"\n' \
          "$ZAMAN" "$gm" > "$DRACUT_CONF"
        yap "$DRACUT_CONF yazildi: $gm"
      fi ;;
    deb)
      for m in $gm; do
        grep -qx "$m" /etc/initramfs-tools/modules 2>/dev/null && continue
        yedekle /etc/initramfs-tools/modules
        echo "$m" >> /etc/initramfs-tools/modules && yap "/etc/initramfs-tools/modules: $m eklendi"
      done ;;
  esac
  bos=$(df -Pm /boot 2>/dev/null | awk 'NR==2 {print $4}')
  for k in $(kerneller); do
    e=$(initrd_eksik "$k")
    [ "$e" = IMAJ_YOK ] && continue
    [ -z "$e" ] && [ -z "$(initrd_link_eksik "$k")" ] && [ "$YENIDEN_INITRD" = 0 ] && continue
    if [ "${bos:-0}" -lt 100 ]; then hata "/boot'ta bos yer ${bos:-?} MB (<100): $k icin initramfs olusturulmadi, eski kernel temizle"; continue; fi
    img=$(initrd_yolu "$k")
    yap "initramfs yeniden olusturuluyor: $k"
    if [ "$AILE" = deb ]; then
      update-initramfs -u -k "$k" >>"$R" 2>&1 || hata "update-initramfs basarisiz: $k (ayrinti raporda)"
    else
      dracut -f "$img" "$k" >>"$R" 2>&1 || hata "dracut basarisiz: $k (ayrinti raporda; eski imaj yerinde)"
    fi
    bos=$(df -Pm /boot 2>/dev/null | awk 'NR==2 {print $4}')
  done
}

# ---------- ag ----------
# fiziksel ethernet arayuzleri: "ad mac surucu"
nic_liste(){
  local d n mac drv
  for d in /sys/class/net/*; do
    n=${d##*/}
    [ -e "$d/device" ] || continue
    [ "$(cat "$d/type" 2>/dev/null)" = 1 ] || continue
    mac=$(cat "$d/address")
    [ -r "$d/bonding_slave/perm_hwaddr" ] && mac=$(cat "$d/bonding_slave/perm_hwaddr")
    drv=$(basename "$(readlink -f "$d/device/driver" 2>/dev/null)" 2>/dev/null)
    echo "$n $mac ${drv:-?}"
  done
}
link_dosya(){ echo "$LINKDIR/10-esx-gocu-$1.link"; }

duzelt_link(){
  local n mac drv f liste
  liste=$(nic_liste)
  while read -r n mac drv; do
    [ -n "$n" ] || continue
    case $n in eth[0-9]*) continue ;; esac
    f=$(link_dosya "$n")
    grep -qis "^MACAddress=$mac\$" "$f" && continue
    mkdir -p "$LINKDIR"
    printf '%s\n' \
      "# esx-gocu-hazirlik $ZAMAN: ESXi->Proxmox gocunde arayuz adi degismesin." \
      "# Surucu $drv -> virtio_net olunca ad PCI yuvasindan yeniden verilirdi (or. ens18)." \
      "# Path=*pci-*: ayni MAC'i tasiyan VLAN/bond gibi sanal arayuzler eslesmesin." \
      "[Match]" "MACAddress=$mac" "Path=*pci-*" "" "[Link]" "Name=$n" > "$f"
    yap "$f yazildi ($n = $mac)"
  done <<< "$liste"
}

kontrol_link(){
  local n mac drv f liste
  liste=$(nic_liste)
  [ -n "$liste" ] || { eksik "fiziksel ag arayuzu bulunamadi"; return; }
  while read -r n mac drv; do
    [ -n "$n" ] || continue
    case $n in
      eth[0-9]*) uyari "$n ($mac, $drv): cekirdek adi (net.ifnames=0). Tek NIC'te Proxmox'ta da $n olur; birden cok NIC'te sira degisebilir"; continue ;;
    esac
    f=$(link_dosya "$n")
    if grep -qis "^MACAddress=$mac\$" "$f"; then
      if udevadm test-builtin net_setup_link "/sys/class/net/$n" </dev/null 2>&1 | grep -q "10-esx-gocu-$n\.link"; then
        tamam "$n ($mac, $drv): ad MAC'e sabit, udev bu dosyayi seciyor ($f)"
      else
        uyari "$n ($mac): $f var ama udev bu dosyayi secmiyor; daha oncelikli bir .link olabilir: ls /etc/systemd/network /run/systemd/network /usr/lib/systemd/network"
      fi
    else
      eksik "$n ($mac, $drv): arayuz adi MAC'e sabit degil (Proxmox'ta ad degisir, or. $n -> ens18)"
    fi
  done <<< "$liste"
}

# ---------- ag (EL6: udev 70-persistent-net.rules + ifcfg) ----------
# EL6'da systemd .link yok; ad, kok diskteki udev kuralinda MAC'e gore verilir. 2026-12-18 27079-33209: kural
# MAC'e bagliydi (DRIVERS=="?*"); kart daha once vmxnet3 -> e1000 degismis, ayni kuralla eth0 kalmisti; Proxmox'ta
# virtio_net ile de eth0 oldu, ag ilk acilista geldi. Kural belirli bir surucuye bagliysa (DRIVERS=="e1000")
# virtio_net'te eslesmez; ifcfg'deki HWADDR MAC'ten farkliysa ifup arayuzu acmaz.
udev_kural(){ # $1 mac -> bu MAC'i iceren etkin kural satir(lar)i
  [ -r "$UDEV_NET" ] || return 0
  grep -v '^[[:space:]]*#' "$UDEV_NET" | grep -iF "ATTR{address}==\"$1\""
}
kontrol_el6ag(){
  local n mac drv liste s ad dr f hw
  liste=$(nic_liste)
  [ -n "$liste" ] || { eksik "fiziksel ag arayuzu bulunamadi"; return; }
  while read -r n mac drv; do
    [ -n "$n" ] || continue
    s=$(udev_kural "$mac")
    ad=$(printf '%s\n' "$s" | sed -n 's/.*NAME="\([^"]*\)".*/\1/p' | head -1)
    dr=$(printf '%s\n' "$s" | grep -o 'DRIVERS=="[^"]*"' | head -1)
    if [ -z "$s" ]; then
      eksik "$n ($mac, $drv): $UDEV_NET'te bu MAC'in kurali yok (Proxmox'ta ad degisebilir; --uygula ekler)"
    elif [ "$(printf '%s\n' "$s" | wc -l)" -gt 1 ]; then
      eksik "$n ($mac): $UDEV_NET'te bu MAC icin birden cok kural var; birini birak"
    elif [ "$ad" != "$n" ]; then
      eksik "$n ($mac): kuraldaki ad '$ad', su anki ad $n -> Proxmox'ta '$ad' olur; kurali ya da ifcfg'yi duzelt"
    elif [ -n "$dr" ] && [ "$dr" != 'DRIVERS=="?*"' ] && [ "$dr" != 'DRIVERS=="*"' ]; then
      eksik "$n ($mac): kural surucuye bagli ($dr), virtio_net'te eslesmez -> $UDEV_NET'te bu satirda $dr yerine DRIVERS==\"?*\" yaz"
    else
      tamam "$n ($mac, $drv): udev kurali MAC'e bagli, surucuden bagimsiz ($UDEV_NET)"
    fi
    f=$IFCFG_DIR/ifcfg-$n
    if [ ! -r "$f" ]; then bilgi "$n: $f yok (ayar baska dosyada olabilir)"; continue; fi
    hw=$(sed -n 's/^[[:space:]]*HWADDR=["'"'"']\{0,1\}\([0-9A-Fa-f:]*\).*/\1/p' "$f" | tail -1 | tr 'A-F' 'a-f')
    if [ -z "$hw" ]; then bilgi "$f: HWADDR yok (ad udev kuralindan gelir)"
    elif [ "$hw" = "$mac" ]; then tamam "$f: HWADDR karttaki MAC ile ayni"
    else eksik "$f: HWADDR=$hw, karttaki MAC $mac -> ifup arayuzu acmaz; HWADDR'i duzelt"
    fi
  done <<< "$liste"
}
duzelt_el6ag(){
  local n mac drv liste
  liste=$(nic_liste)
  while read -r n mac drv; do
    [ -n "$n" ] || continue
    [ -n "$(udev_kural "$mac")" ] && continue
    if [ -r "$UDEV_NET" ] && grep -v '^[[:space:]]*#' "$UDEV_NET" | grep -qF "NAME=\"$n\""; then
      hata "$UDEV_NET: $n adi baska bir MAC'e verilmis; $mac icin kural eklenmedi, elle duzelt"; continue
    fi
    yedekle "$UDEV_NET"
    mkdir -p "$(dirname "$UDEV_NET")"
    printf '%s\n' \
      "# esx-gocu-hazirlik $ZAMAN: ESXi->Proxmox gocunde $n adi MAC'e bagli kalsin (surucu $drv -> virtio_net)" \
      "SUBSYSTEM==\"net\", ACTION==\"add\", DRIVERS==\"?*\", ATTR{address}==\"$mac\", ATTR{type}==\"1\", KERNEL==\"eth*\", NAME=\"$n\"" \
      >> "$UDEV_NET" && yap "$UDEV_NET: $n = $mac kurali eklendi"
  done <<< "$liste"
}

nm_aktif(){ command -v nmcli >/dev/null 2>&1 && systemctl is-active -q NetworkManager 2>/dev/null; }
nm_deger(){ # $1 uuid, $2 alan -> deger ("--" bos sayilir)
  local v
  v=$(nmcli -t -f "$2" con show "$1" 2>/dev/null | head -1 | cut -d: -f2- | sed 's/\\//g')
  [ "$v" = "--" ] && v=""
  printf '%s' "$v"
}
nm_baglantilar(){ nmcli -t -f UUID,DEVICE,TYPE con show --active 2>/dev/null | awk -F: '$3 == "802-3-ethernet" {print $1, $2}'; }
nic_mac(){ local d=/sys/class/net/$1; if [ -r "$d/bonding_slave/perm_hwaddr" ]; then cat "$d/bonding_slave/perm_hwaddr"; else cat "$d/address" 2>/dev/null; fi; }

kontrol_nm(){
  if ! nm_aktif; then bilgi "NetworkManager calismiyor; ag ayari arayuz adina bagli, .link adi korur"; return; fi
  local uuid dev dm mac im ad liste
  liste=$(nm_baglantilar)
  [ -n "$liste" ] || { bilgi "aktif NetworkManager ethernet baglantisi yok"; return; }
  while read -r uuid dev; do
    dm=$(nic_mac "$dev"); ad=$(nm_deger "$uuid" connection.id)
    mac=$(nm_deger "$uuid" 802-3-ethernet.mac-address | tr 'A-F' 'a-f')
    im=$(nm_deger "$uuid" connection.interface-name)
    if [ "$mac" = "$dm" ] && [ -z "$im" ]; then
      tamam "NM baglantisi '$ad' ($dev): MAC'e bagli ($dm)"
    else
      eksik "NM baglantisi '$ad' ($dev): arayuz adina bagli (interface-name='$im', mac='$mac')"
    fi
  done <<< "$liste"
}

duzelt_nm(){
  nm_aktif || return
  local uuid dev dm mac im liste
  liste=$(nm_baglantilar)
  while read -r uuid dev; do
    [ -n "$uuid" ] || continue
    dm=$(nic_mac "$dev")
    mac=$(nm_deger "$uuid" 802-3-ethernet.mac-address | tr 'A-F' 'a-f')
    im=$(nm_deger "$uuid" connection.interface-name)
    [ "$mac" = "$dm" ] && [ -z "$im" ] && continue
    yedekle /etc/NetworkManager/system-connections /etc/sysconfig/network-scripts
    if nmcli con mod "$uuid" 802-3-ethernet.mac-address "$dm" connection.interface-name "" </dev/null >>"$R" 2>&1; then
      yap "NM baglantisi '$(nm_deger "$uuid" connection.id)' MAC'e baglandi ($dm); etkin baglantiya dokunulmadi, sonraki acilista gecerli"
    else
      hata "nmcli con mod basarisiz: $uuid"
    fi
  done <<< "$liste"
}

# ---------- swap ----------
swap_discardsiz(){ awk '$0 !~ /^[[:space:]]*#/ && NF >= 3 && $3 == "swap" && (NF < 4 || $4 !~ /(^|,)discard(=|,|$)/)' "$FSTAB"; }
kontrol_swap(){
  if [ -z "$(awk '$0 !~ /^[[:space:]]*#/ && $3 == "swap"' "$FSTAB")" ]; then bilgi "fstab'da swap yok"; return; fi
  if [ "$EL6" = 1 ]; then bilgi "EL6: swap satirina discard eklenmez (EL6 swapon'da sinanmadi)"; return; fi
  local s; s=$(swap_discardsiz)
  if [ -z "$s" ]; then tamam "fstab swap satirlarinda discard var"
  else eksik "fstab swap satirinda discard yok: $(echo "$s" | tr -s ' \t' ' ' | paste -sd ';' -)"; fi
}
duzelt_swap(){
  [ -n "$(swap_discardsiz)" ] || return
  local tmp a b
  yedekle "$FSTAB"
  tmp=$(mktemp) || { hata "mktemp"; return; }
  awk 'BEGIN {OFS = "\t"}
       $0 !~ /^[[:space:]]*#/ && NF >= 3 && $3 == "swap" && (NF < 4 || $4 !~ /(^|,)discard(=|,|$)/) {
         if (NF < 4) $4 = "defaults,discard"; else $4 = $4 ",discard"
       }
       {print}' "$FSTAB" > "$tmp"
  a=$(wc -l < "$FSTAB"); b=$(wc -l < "$tmp")
  if [ "$a" = "$b" ] && [ -s "$tmp" ]; then
    cat "$tmp" > "$FSTAB" && yap "$FSTAB: swap satir(lar)ina discard eklendi"
  else
    hata "fstab donusumu tutarsiz ($a/$b satir); dokunulmadi"
  fi
  rm -f "$tmp"
}

# ---------- swap / resume aygiti diskte var mi ----------
# 2026-12-17 VM 146: fstab'da UUID=6d925fd8 swap satiri ve grub'da resume=UUID=6d925fd8 kalmis, bolum silinmisti
# (ESXi'de /proc/swaps bos). VM uzun suredir reboot edilmedigi icin fark edilmemis; Proxmox'taki ilk acilista
# systemd aygiti 90 sn bekledi (swap.target -> sysinit.target -> butun servisler), sonra yeni oturum/timer'larda
# yine 90'ar sn. Betik eskiden bu olu satira discard ekleyip TAMAM diyordu. Duzeltme elle (swap'i geri mi
# acmali, kaldirmali mi karari makineye ozel): mesajlarda komutlar var.
aygit_yolu(){ # fstab/cmdline aygit tanimi -> systemd'nin bekledigi /dev yolu (bos = cozumlenemedi)
  local s=${1//\"/}
  case $s in
    UUID=*) echo "/dev/disk/by-uuid/${s#UUID=}" ;;
    LABEL=*) echo "/dev/disk/by-label/${s#LABEL=}" ;;
    PARTUUID=*) echo "/dev/disk/by-partuuid/${s#PARTUUID=}" ;;
    PARTLABEL=*) echo "/dev/disk/by-partlabel/${s#PARTLABEL=}" ;;
    /*) echo "$s" ;;
  esac
}
aygit_var(){
  local s=${1//\"/} y
  y=$(aygit_yolu "$s")
  [ -n "$y" ] && [ -e "$y" ] && return 0
  # udev adlari kacisli olabilir (LABEL'da bosluk -> \x20): blkid'e onbelleksiz sor (fstab'da \040)
  case $s in
    *=*) [ -n "$(blkid -c /dev/null -t "$(printf '%b' "$s")" -o device 2>/dev/null | head -1)" ] && return 0 ;;
  esac
  return 1
}
# acilista gecerli olacak cekirdek satiri parcalari: calisan + varsayilan girdi + /etc/default/grub
kcmd_parcalari(){
  tr ' ' '\n' < "$KCMD"
  if command -v grubby >/dev/null 2>&1; then grubby --info=DEFAULT 2>/dev/null | sed -n 's/^args=//p' | tr -d '"' | tr ' ' '\n'; fi
  [ -r "$GRUBDEF" ] && grep -E '^GRUB_CMDLINE_LINUX(_DEFAULT)?=' "$GRUBDEF" | cut -d= -f2- | tr -d "\"'" | tr ' ' '\n'
  return 0
}
kontrol_swapaygit(){
  local s m t o r n=0 duz e0=$EKSIK u0=$UYARI
  while read -r s m t o; do
    [ -n "$s" ] || continue
    n=$((n + 1))
    aygit_var "$s" && continue
    if [ "$EL6" = 1 ]; then
      uyari "fstab swap $s: aygit diskte yok (EL6'da acilisi bekletmez, yalniz swapon hata verir); bolum gercekten yoksa satiri # ile kapat"
      continue
    fi
    case ",$o," in
      *,nofail,*) uyari "fstab swap $s: aygit diskte yok (nofail var, acilisi bekletmez); satiri # ile kapatmak iyi olur" ;;
      *) eksik "fstab swap $s: aygit diskte YOK -> systemd her acilista 90 sn bekler (sonra yeni oturum/timer'larda da). Swap kullanilmiyorsa $FSTAB'da bu satiri # ile kapat + systemctl daemon-reload (bolum gercekten silindiyse; gerekirse ayni UUID ile: mkswap -U <uuid> <bolum>)" ;;
    esac
  done < <(awk '$0 !~ /^[[:space:]]*#/ && NF >= 3 && $3 == "swap" {print $1, $2, $3, $4}' "$FSTAB")
  if command -v grubby >/dev/null 2>&1; then
    duz="grubby --update-kernel=ALL --remove-args=\"resume=%s\"$([ -r "$GRUBDEF" ] && echo " + $GRUBDEF'dan sil")"
  else
    duz="$GRUBDEF'dan sil + update-grub (Debian/Ubuntu: $IRT_RESUME'da RESUME=none + update-initramfs -u -k all)"
  fi
  for r in $({ kcmd_parcalari | sed -n 's/^resume=//p'; [ -r "$IRT_RESUME" ] && sed -n 's/^RESUME=//p' "$IRT_RESUME" | tr -d "\"'"; } | sort -u); do
    case $r in none|auto) continue ;; esac
    n=$((n + 1))
    aygit_var "$r" && continue
    # shellcheck disable=SC2059
    eksik "resume=$r: aygit diskte YOK -> acilista bekleme (initramfs) olabilir. Duzeltme: $(printf "$duz" "$r")"
  done
  if command -v lvs >/dev/null 2>&1; then
    # rd.lvm.lv= (EL7+) ve rd_LVM_LV= (EL6 dracut'unun eski yazimi)
    for r in $(kcmd_parcalari | grep -E '^(rd\.lvm\.lv|rd_LVM_LV)=' | sort -u); do
      n=$((n + 1))
      lvs "${r#*=}" >/dev/null 2>&1 && continue
      eksik "$r: LV yok -> initramfs bu LV'yi bekler. Cekirdek satirindan cikar ($(command -v grubby >/dev/null 2>&1 && echo "grubby --update-kernel=ALL --remove-args=$r$([ -r "$GRUBDEF" ] && echo " + $GRUBDEF'dan sil")" || echo "$GRUBDEF'dan sil + update-grub"))"
    done
  fi
  if [ "$n" -gt 0 ] && [ "$EKSIK" = "$e0" ] && [ "$UYARI" = "$u0" ]; then
    tamam "swap/resume/rd.lvm.lv aygitlari diskte var ($n tanim)"
  fi
  return 0
}

# ---------- qemu-guest-agent ----------
qga_var(){ command -v qemu-ga >/dev/null 2>&1 || [ -x /usr/bin/qemu-ga ] || [ -x /usr/sbin/qemu-ga ]; }
qga6_acilista(){ chkconfig --list qemu-ga 2>/dev/null | grep -q '3:on'; }
# Acilisi/agi etkilemez; EOL dagitimlarda (CentOS 7/8) depo olmadigi icin kurulamayabilir -> UYARI
kontrol_qga(){
  if ! qga_var; then uyari "qemu-guest-agent kurulu degil (acilisi etkilemez; Proxmox'tan duzgun kapatma ve fstrim icin gerekli)"
  elif [ "$EL6" = 1 ] && ! qga6_acilista; then uyari "qemu-guest-agent kurulu ama acilista baslamiyor (chkconfig qemu-ga on; --uygula yapar)"
  else tamam "qemu-guest-agent kurulu$([ "$EL6" = 1 ] && echo ', acilista baslar (VMware'"'"'de calismaz, normal)')"
  fi
}
# EL6: depolar kapali (mirror.centos.org'da EL6 yok). vault'taki son paket SHA256 ile dogrulanip kurulur;
# /root'ta ayni adla hazir duruyorsa (internetsiz VM: baska yerden kopyalanir) o kullanilir. 2026-12-18 27079-33209
# (CentOS 6.8): bagimlilik istemeden kuruldu; Proxmox'ta 0.12.1 ping, guest-fstrim, fsfreeze, ag bilgisi calisti.
qga6_kur(){
  local d p s yerel=${QGA6_YEREL:-/root/${QGA6_URL##*/}} rc
  [ "$(uname -m)" = x86_64 ] || { echo "esx-gocu: EL6 $(uname -m) icin arsiv paketi tanimli degil, elle kur"; return 1; }
  d=$(mktemp -d /tmp/esx-gocu-qga.XXXXXX) || return 1
  p=$d/${QGA6_URL##*/}
  if [ -s "$yerel" ]; then
    cp "$yerel" "$p"; echo "esx-gocu: yerel paket: $yerel"
  elif command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 300 -o "$p" "$QGA6_URL"
  else
    wget -q -T 300 -O "$p" "$QGA6_URL"
  fi
  s=$(sha256sum "$p" 2>/dev/null | cut -d' ' -f1)
  if [ "$s" != "$QGA6_SHA" ]; then
    echo "esx-gocu: paket indirilemedi ya da SHA256 uyusmadi (${s:-dosya yok}); elle: $QGA6_URL -> $yerel, sonra yeniden --uygula"
    rm -rf "$d"; return 1
  fi
  yum --disablerepo='*' -y localinstall "$p"; rc=$?
  rm -rf "$d"
  [ "$rc" = 0 ] && chkconfig qemu-ga on
}
# Destek suresi biten surumde (or. Debian 11, LTS 2026-08-31'de bitti) aynadaki guvenlik dizini donmus halde
# kalir ama paket dosyalari archive'a tasinir -> apt 404 alir (2026-12-17 VM 139: bullseye-security dizini
# qemu-guest-agent 5.2+dfsg-11+deb11u5 diyor, deb.debian.org'da 404, archive.debian.org'da var).
# Inemeyen dosyalari arsiv aynasindan apt onbellegine indirir, sonra apt yine kurar. SHA256 imzali dizinden
# (apt-cache show, Filename ile eslesen kayit) alinir, apt-helper indirirken dogrular; hash bulunamazsa indirmez.
# --print-uris apt 2.x'te hash basmiyor (2026-12-17 sinandi), o yuzden apt-cache. sources.list'e dokunmaz.
qga_arsivden(){
  local u n s p v f h y b d="" iner=0
  eval "$(apt-config shell d Dir::Cache::archives/d)"
  [ -n "$d" ] && [ -x /usr/lib/apt/apt-helper ] || return 1
  while read -r u n s; do
    u=${u//\'/}; y=${u#*/pool/}; [ "$y" = "$u" ] && continue
    p=${n%%_*}; v=${n#*_}; v=${v%_*}; v=${v//%3a/:}
    f=$(printf '%b' "pool/${y//%/\\x}")
    h=$(apt-cache show "$p=$v" 2>/dev/null | awk -v f="$f" '/^Filename: /{m=($2==f)} m&&/^SHA256: /{print $2; exit}')
    [ -n "$h" ] || { echo "esx-gocu: $n icin SHA256 bulunamadi, atlandi"; continue; }
    for b in http://archive.debian.org/debian-security http://archive.debian.org/debian http://old-releases.ubuntu.com/ubuntu; do
      if /usr/lib/apt/apt-helper download-file "$b/pool/$y" "${d}partial/$n" "SHA256:$h" >/dev/null 2>&1; then
        mv -f "${d}partial/$n" "$d$n"; echo "esx-gocu: arsivden indi: $b/pool/$y"; iner=1; break
      fi
    done
  done < <(apt-get -qq --print-uris install -y qemu-guest-agent 2>/dev/null)
  [ "$iner" = 1 ] || { echo "esx-gocu: arsiv aynalarinda da bulunamadi"; return 1; }
  apt-get install -y qemu-guest-agent
}
# Surumun dists/ dizini aynadan tamamen kalkmissa (2026-12-23 VM 166, Debian 10 buster: deb.debian.org'da
# dists/buster 404) apt-get update dizin alamaz -> "Unable to locate package"; qga_arsivden de dizine dayandigi
# icin bos doner. Gecici kaynak listesiyle arsiv aynasindan kurar: liste ve dizinler mktemp klasorunde,
# sistemin sources.list'i ve /var/lib/apt/lists'i degismez (pkgcache dosyaya yazilmaz). Release imzasi yine
# denetlenir (trusted=yes yok); yalniz arsivdeki Release'lerin suresi doldugu icin Check-Valid-Until kapali.
# --no-remove: kurulum bir paketi kaldiracaksa apt durur. Yalniz paket hic bir dizinde yoksa calisir.
qga_arsiv_liste(){
  local cn v g t rc
  apt-cache show qemu-guest-agent >/dev/null 2>&1 && { echo "esx-gocu: paket dizinde var, arsiv listesi denenmedi"; return 1; }
  cn=${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}
  # Debian 8: os-release'de VERSION_CODENAME yok, VERSION="8 (jessie)"
  if [ -z "$cn" ]; then v=${VERSION:-}; v=${v#*(}; [ "$v" != "${VERSION:-}" ] && cn=${v%%)*}; fi
  cn=$(printf '%s' "$cn" | tr 'A-Z' 'a-z' | cut -d' ' -f1)
  case $cn in ""|*[!a-z]*) echo "esx-gocu: surum kod adi bulunamadi, arsiv listesi kurulamadi"; return 1 ;; esac
  case $ID in debian|ubuntu) ;; *) echo "esx-gocu: $ID icin arsiv listesi tanimli degil"; return 1 ;; esac
  t=$(mktemp -d /tmp/esx-gocu-apt.XXXXXX) || return 1
  mkdir -p "$t/lists/partial" "$t/parts"
  case $ID in
    debian) case $cn in jessie|stretch|buster) g="$cn/updates" ;; *) g="$cn-security" ;; esac
            printf 'deb http://archive.debian.org/debian %s main\ndeb http://archive.debian.org/debian %s-updates main\ndeb http://archive.debian.org/debian-security %s main\n' "$cn" "$cn" "$g" ;;
    ubuntu) printf 'deb http://old-releases.ubuntu.com/ubuntu %s main universe\ndeb http://old-releases.ubuntu.com/ubuntu %s-updates main universe\ndeb http://old-releases.ubuntu.com/ubuntu %s-security main universe\n' "$cn" "$cn" "$cn" ;;
  esac > "$t/arsiv.list"
  echo "esx-gocu: paket dizinde yok, gecici arsiv listesiyle kuruluyor:"; sed 's/^/esx-gocu:   /' "$t/arsiv.list"
  set -- -o Dir::Etc::sourcelist="$t/arsiv.list" -o Dir::Etc::sourceparts="$t/parts" -o Dir::State::Lists="$t/lists" \
         -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= -o Acquire::Check-Valid-Until=false
  apt-get "$@" update || echo "esx-gocu: arsiv listesinde hata veren depo var, yine de kuruluyor"
  apt-get "$@" install -y --no-remove qemu-guest-agent; rc=$?
  rm -rf "$t"
  [ "$rc" = 0 ] && echo "esx-gocu: arsiv listesiyle kuruldu ($ID $cn)"
  return "$rc"
}
# AlmaLinux 8 imza alt anahtari (C21AD6EA, birincil 3ABB34F8) 2024-01-12'de doldu; paketler 2023-10'dan beri
# "AlmaLinux OS 8" anahtariyla (2AE81E8ACED7258B) imzali. Eski almalinux-release'li VM'de dnf "GPG check FAILED"
# der; almalinux-release'i guncellemek de ayni nedenle olmaz (2026-12-25). Resmi dosyayi indirir, gecici gpg
# klasorunde parmak izini ALMA8_FPR ile karsilastirir; tutarsa YALNIZ o anahtari rpm'e aktarir (dosyadaki
# diger anahtarlari degil). Yalniz AlmaLinux 8'de ve anahtar kurulu degilse calisir.
alma8_anahtar(){
  local d rc=1
  [ "$ID" = almalinux ] || return 1
  case ${VERSION_ID:-} in 8|8.*) ;; *) return 1 ;; esac
  rpm -q gpg-pubkey-ced7258b >/dev/null 2>&1 && { echo "esx-gocu: AlmaLinux OS 8 anahtari zaten kurulu"; return 1; }
  command -v gpg >/dev/null 2>&1 || { echo "esx-gocu: gpg yok, AlmaLinux anahtari dogrulanamadi"; return 1; }
  d=$(mktemp -d /tmp/esx-gocu-gpg.XXXXXX) || return 1
  if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 60 -o "$d/indirilen" "$ALMA8_URL"
  else wget -q -T 60 -O "$d/indirilen" "$ALMA8_URL"; fi
  if [ ! -s "$d/indirilen" ]; then
    echo "esx-gocu: AlmaLinux anahtari indirilemedi: $ALMA8_URL"
  elif ! gpg --homedir "$d" --batch --quiet --import "$d/indirilen" 2>/dev/null \
       || ! gpg --homedir "$d" --batch --with-colons --fingerprint "$ALMA8_FPR" 2>/dev/null | grep -q "^fpr:.*:$ALMA8_FPR:"; then
    echo "esx-gocu: indirilen dosyada $ALMA8_FPR parmak izli anahtar yok, ice aktarilmadi"
  elif gpg --homedir "$d" --batch --armor --export "$ALMA8_FPR" > "$d/alma8.asc" 2>/dev/null && [ -s "$d/alma8.asc" ] \
       && rpm --import "$d/alma8.asc"; then
    echo "esx-gocu: AlmaLinux OS 8 anahtari ice aktarildi ($ALMA8_FPR)"; rc=0
  else
    echo "esx-gocu: rpm --import basarisiz"
  fi
  rm -rf "$d"
  return "$rc"
}
duzelt_qga(){
  if qga_var; then
    if [ "$EL6" = 1 ] && ! qga6_acilista; then
      if chkconfig qemu-ga on >>"$R" 2>&1; then yap "chkconfig qemu-ga on"; else hata "chkconfig qemu-ga on basarisiz"; fi
    fi
    return
  fi
  yap "qemu-guest-agent kuruluyor"
  case $AILE in
    el) if [ "$EL6" = 1 ]; then qga6_kur
        elif command -v dnf >/dev/null 2>&1; then
          dnf -y install qemu-guest-agent || { alma8_anahtar && dnf -y install qemu-guest-agent; }
        else yum -y install qemu-guest-agent; fi ;;
    # NEEDRESTART_*: Ubuntu 22.04+ needrestart, apt sonrasi eski kutuphane kullanan servisleri
    # (or. containerd) kendiliginden yeniden baslatiyordu (2026-11-30 gorildu). Yalniz listelesin.
    deb) export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l
         # apt-get update bir ek depo bozuksa (or. Release 404) hata koduyla cikar ama diger depolarin listesini
         # yine yeniler -> kurulumu durdurmasin (2026-12-16 VM 139: MariaDB MaxScale buster deposu 404, "&&" yuzunden
         # kurulum hic denenmemisti).
         apt-get install -y qemu-guest-agent || { apt-get update || echo "esx-gocu: apt-get update hata verdi (bozuk depo?), yine de kuruluyor"; apt-get install -y qemu-guest-agent || qga_arsivden || qga_arsiv_liste; } ;;
    suse) zypper -n in qemu-guest-agent ;;
  esac </dev/null >>"$R" 2>&1 || {
    hata "qemu-guest-agent kurulamadi; son hata satirlari (tamami raporda):"
    grep -E '^(E|Err):|Error|No package|Cannot find|^esx-gocu:' "$R" | tail -4 | sed 's/^/       /'
  }
}

# ---------- LVM ----------
lvm_devfile_kullaniliyor(){
  [ -s "$LVMDEV" ] || return 1
  local u; u=$(lvmconfig --type full devices/use_devicesfile 2>/dev/null | cut -d= -f2)
  [ "${u:-0}" = 1 ]
}
kontrol_lvm(){
  command -v lvm >/dev/null 2>&1 || return
  local p f
  p=$(pvs --noheadings -o pv_name,vg_name 2>/dev/null | xargs)
  [ -n "$p" ] || return
  bilgi "LVM: $p"
  if lvm_devfile_kullaniliyor; then
    eksik "LVM devices file etkin ($LVMDEV): Proxmox'ta disk kimligi degisir, LVM diski gormez, sistem acilmaz"
  elif [ -e "$LVMDEV.esx-gocu-yedek" ]; then
    tamam "LVM devices file kenarda. Proxmox'ta acildiktan sonra: vgimportdevices -a && initramfs yenile"
  fi
  # EL6'nin eski lvm2'sinde lvmconfig olmayabilir: lvm dumpconfig ayni bilgiyi verir
  f=$({ lvmconfig devices/filter devices/global_filter 2>/dev/null || lvm dumpconfig devices/filter devices/global_filter 2>/dev/null; } | xargs)
  [ -n "$f" ] && uyari "lvm.conf filtresi var; by-id/by-path ya da VMware'e ozel ad iceriyorsa Proxmox'ta PV gorulmez: $f"
}
duzelt_lvm(){
  command -v lvm >/dev/null 2>&1 || return
  lvm_devfile_kullaniliyor || return
  yedekle "$LVMDEV"
  if mv "$LVMDEV" "$LVMDEV.esx-gocu-yedek"; then
    yap "$LVMDEV -> $LVMDEV.esx-gocu-yedek (LVM artik tum diskleri tarar); initramfs'ler yenilenecek"
    YENIDEN_INITRD=1
  else
    hata "$LVMDEV tasinamadi"
  fi
}

# ---------- cloud-init ----------
# EL6 cloud-init (0.7.x) /etc/cloud/cloud-init.disabled'i tanimaz; SysV servisleri kapatilir
ci6_servisler(){ local s; for s in cloud-init-local cloud-init cloud-config cloud-final; do chkconfig --list "$s" 2>/dev/null | grep -q ':on' && echo "$s"; done; return 0; }
ci_etkin(){
  command -v cloud-init >/dev/null 2>&1 || return 1
  if [ "$EL6" = 1 ]; then [ -n "$(ci6_servisler)" ]; return; fi
  [ -e /etc/cloud/cloud-init.disabled ] && return 1
  grep -qw 'cloud-init=disabled' /proc/cmdline && return 1
  return 0
}
kontrol_ci(){
  if ci_etkin; then eksik "cloud-init etkin: Proxmox'ta yeni makine sanip agi/SSH anahtarlarini sifirlayabilir"
  elif command -v cloud-init >/dev/null 2>&1; then tamam "cloud-init kurulu ama kapali"; fi
}
duzelt_ci(){
  ci_etkin || return
  if [ "$EL6" = 1 ]; then
    local s
    for s in $(ci6_servisler); do
      if chkconfig "$s" off >>"$R" 2>&1; then yap "chkconfig $s off (geri almak: chkconfig $s on)"; else hata "chkconfig $s off basarisiz"; fi
    done
    return
  fi
  touch /etc/cloud/cloud-init.disabled && yap "/etc/cloud/cloud-init.disabled olusturuldu (geri almak: dosyayi sil)"
}

# ---------- yalniz rapor ----------
kontrol_kernel(){
  local v="" tah=""
  if command -v grubby >/dev/null 2>&1; then
    v=$(grubby --default-kernel 2>/dev/null); v=${v##*/vmlinuz-}
  else
    v=$(kerneller | sort -V | tail -1); tah=" (tahmin: en yeni kernel)"
  fi
  if [ -z "$v" ]; then uyari "varsayilan kernel belirlenemedi"
  elif [ "$v" = "$(uname -r)" ]; then tamam "calisan kernel varsayilan kernel: $v$tah"
  else uyari "varsayilan kernel $v$tah, calisan $(uname -r): Proxmox'ta $v acilir ve bu VM'de hic denenmemis olabilir -> tasimadan once VMware'de reboot"
  fi
}
kontrol_efi(){
  if [ -d /sys/firmware/efi ]; then
    local fb; fb=$(find /boot/efi/EFI -maxdepth 2 -ipath '*/boot/bootx64.efi' 2>/dev/null | head -1)
    if [ -n "$fb" ]; then tamam "UEFI: yedek onyukleyici var ($fb) -> Proxmox VM'i OVMF ile"
    else eksik "UEFI ama EFI/BOOT/BOOTX64.EFI yok: Proxmox'ta NVRAM kaydi olmadigindan acilmaz (EL: dnf reinstall shim-x64; Debian: grub-install --force-extra-removable)"
    fi
    command -v mokutil >/dev/null 2>&1 && bilgi "Secure Boot: $(mokutil --sb-state 2>&1 | head -1)"
  else
    bilgi "firmware BIOS -> Proxmox VM'i SeaBIOS"
  fi
}
kontrol_diskyol(){
  local byid c sd
  byid=$(awk '$0 !~ /^[[:space:]]*#/ && $1 ~ /^\/dev\/disk\/by-(id|path)\// {print $1, $2}' "$FSTAB" | paste -sd ';' -)
  c=$(grep -oE 'root=/dev/disk/by-(id|path)/[^ ]+' /proc/cmdline)
  sd=$(awk '$0 !~ /^[[:space:]]*#/ && $1 ~ /^\/dev\/[sh]d[a-z]/ {print $1, $2}' "$FSTAB" | paste -sd ';' -)
  [ -n "$byid" ] && eksik "fstab diske ozel yolla bagliyor (Proxmox'ta degisir): $byid -> UUID= ya da LABEL= kullan"
  [ -n "$c" ] && eksik "kernel satirinda $c (Proxmox'ta degisir) -> root=UUID=..."
  [ -n "$sd" ] && uyari "fstab cihaz adiyla: $sd (virtio-scsi'de sdX korunur; cok diskte sira degisebilir, UUID'ye cevirmek iyi olur)"
  [ -z "$byid$c$sd" ] && tamam "fstab UUID/LABEL/LVM ile, diske ozel yol yok"
}

bilgi_blok(){
  say "--- Proxmox icin bilgiler ---"
  say "    vCPU $(nproc) | RAM $(awk '/^MemTotal/ {printf "%.1f GiB", $2/1048576}' /proc/meminfo) | firmware $([ -d /sys/firmware/efi ] && echo UEFI || echo BIOS)"
  say "    disk denetleyici: $(lsmod | awk '$1 ~ /^(vmw_pvscsi|mptspi|mptsas|mpt3sas|ahci|ata_piix|virtio_scsi)$/ {print $1}' | paste -sd ' ' -)"
  say "    NIC (ad mac surucu):"; nic_liste | sed 's/^/      /' | tee -a "$R"
  ip -4 -o addr show scope global 2>/dev/null | awk '{print "    IP " $2 " " $4}' | tee -a "$R"
  cikti ip route show default
  # EL6'nin lsblk'sinde DISC-* sutunlari olmayabilir
  if lsblk -o DISC-GRAN >/dev/null 2>&1; then cikti lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,DISC-GRAN
  else cikti lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT; fi
  cikti df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay
  cikti cat /proc/swaps
  if rpm -q open-vm-tools >/dev/null 2>&1 || dpkg -s open-vm-tools >/dev/null 2>&1; then
    bilgi "open-vm-tools kurulu: KVM'de calismaz, zarari yok; Proxmox'a gectikten sonra kaldirilabilir"
  elif [ -e /etc/vmware-tools/locations ]; then
    # tar ile kurulmus eski VMware Tools (27079-33209'da vardi); acilista servis olarak baslar
    bilgi "VMware Tools (tar kurulumu) var: KVM'de calismaz; Proxmox'a gectikten sonra vmware-uninstall-tools.pl ile kaldir ya da en azindan $([ "$EL6" = 1 ] && echo 'chkconfig vmware-tools off' || echo 'servisini kapat')"
  fi
}

# ---------- trim ----------
trim_yap(){
  say "--- trim (Storage vMotion oncesi) ---"
  local n dev typ size used prio avail d g m
  if lsblk -o DISC-GRAN >/dev/null 2>&1; then
    n=$(lsblk -dnbo DISC-GRAN,TYPE 2>/dev/null | awk '$2 == "disk" && $1 > 0' | wc -l)
  else
    # EL6 lsblk'sinde DISC-GRAN yok: ayni deger sysfs'te
    n=0
    for d in /sys/block/*; do
      [ -e "$d/device" ] || continue
      g=$(cat "$d/queue/discard_granularity" 2>/dev/null)
      [ "${g:-0}" -gt 0 ] && n=$((n + 1))
    done
  fi
  if [ "$n" -eq 0 ]; then
    uyari "VMware disk(ler)e UNMAP gecirmiyor (DISC-GRAN 0): trim etkisiz, Storage vMotion VMFS'te ayrilmis tum bloklari kopyalar"
    return
  fi
  if [ "$EL6" = 1 ]; then
    # EL6 fstrim'de -a yok
    for m in $(awk '$3 == "ext4" || $3 == "xfs" {print $2}' /proc/mounts | sort -u); do
      yap "fstrim -v $m"; cikti fstrim -v "$m"
    done
    bilgi "EL6: swap'a discard eklenmedigi icin swap alani bosaltilmadi"
    return
  fi
  yap "fstrim -av"; cikti fstrim -av
  if [ -n "$(swap_discardsiz)" ]; then uyari "fstab swap satirinda discard yok, swap bosaltilmadi (once --uygula)"; return; fi
  while read -r dev typ size used prio; do
    [ -n "$dev" ] || continue
    case $dev in /dev/zram*) continue ;; esac
    avail=$(awk '/^MemAvailable/ {print $2}' /proc/meminfo)
    if [ "$used" -gt 0 ] && [ $((used * 2)) -ge "${avail:-0}" ]; then
      uyari "swap $dev: $used kB kullanimda, bos bellek ${avail:-?} kB; swapoff riskli, atlandi"; continue
    fi
    yap "swapoff $dev && swapon -a (fstab'daki discard ile tum swap alani bosaltilir)"
    swapoff "$dev" >>"$R" 2>&1 || { hata "swapoff basarisiz: $dev"; continue; }
    swapon -a >>"$R" 2>&1
    if ! grep -q "^$dev " /proc/swaps; then
      swapon "$dev" >>"$R" 2>&1
      if grep -q "^$dev " /proc/swaps; then hata "swap $dev fstab'dan acilmadi, discard'siz yeniden acildi"
      else hata "swap $dev ACILAMADI: hemen 'swapon -a' ile kontrol et"; fi
    fi
  done < <(tail -n +2 /proc/swaps)
}

# kaynak olarak yuklenirse (sinama) burada dur
[ "${ESX_GOCU_KAYNAK:-0}" = 1 ] && return 0 2>/dev/null

# ---------- ana akis ----------
[ "$(id -u)" = 0 ] || { echo "root olarak calistir"; exit 2; }
: > "$R"
say "=== esx-gocu-hazirlik | $(date '+%F %T') | $(hostname) | $PRETTY_NAME | kernel $(uname -r) | mod: $([ "$UYGULA" = 1 ] && echo uygula || echo kontrol)$([ "$TRIM" = 1 ] && echo ' +trim') ==="
if [ -z "$AILE" ]; then eksik "desteklenmeyen dagitim (ID=$ID ID_LIKE=$ID_LIKE): elle hazirla"; exit 2; fi
if [ ! -d /run/systemd/system ] && [ "$EL6" = 0 ]; then eksik "systemd yok (Ubuntu 14.04, Debian 7, EL5 gibi eski sistem): bu betik desteklemiyor, elle hazirla"; exit 2; fi
[ "$EL6" = 1 ] && bilgi "EL6 kipi: systemd yok; ag udev 70-persistent-net + ifcfg ile, ajan vault arsivinden (--help)"

if [ "$UYGULA" = 1 ]; then
  say "--- duzeltmeler ---"
  duzelt_ci
  duzelt_lvm
  if [ "$EL6" = 1 ]; then
    duzelt_el6ag
  else
    duzelt_link
    duzelt_nm
    duzelt_swap
  fi
  duzelt_qga
  duzelt_initrd
fi

say "--- kontroller ---"
kontrol_initrd
if [ "$EL6" = 1 ]; then
  kontrol_el6ag
else
  kontrol_link
  kontrol_nm
fi
kontrol_swap
kontrol_swapaygit
kontrol_qga
kontrol_lvm
kontrol_ci
kontrol_kernel
kontrol_efi
kontrol_diskyol
[ "$TRIM" = 1 ] && trim_yap
bilgi_blok

if [ "$EKSIK" -eq 0 ]; then say "=== SONUC: HAZIR ($UYARI uyari) | rapor: $R ==="
else say "=== SONUC: HAZIR DEGIL: $EKSIK eksik, $UYARI uyari | rapor: $R ==="
  [ "$UYGULA" = 0 ] && say "Duzeltmek icin: bash $0 --uygula"
fi
[ -d "$YEDEK" ] && say "Yedekler: $YEDEK"
[ "$EKSIK" -eq 0 ]
exit $?
