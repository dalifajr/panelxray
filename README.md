# PANELXRAY

Panel manajemen VPS untuk layanan SSH, OpenVPN, Xray (VMESS / VLESS / TROJAN / SHADOWSOCKS), WebPanel Laravel, limit IP/kuota otomatis, dan integrasi API toko.

## Kompatibilitas OS

- Ubuntu 20.04 / 22.04 / 24.04 LTS
- Debian 10 / 11 / 12

## Instalasi Resmi (Berlisensi)

Pastikan Anda sudah memiliki **License Key** (`PXR-XXXX-XXXX-XXXX-XXXX`) dari [belajaridn.id](https://belajaridn.id):

```bash
rm -f ~/premi.sh ~/premi.sh.*
wget -qO ~/premi.sh https://raw.githubusercontent.com/dalifajr/panelxray/main/premi.sh
chmod +x ~/premi.sh
PANELXRAY_LICENSE_KEY="PXR-XXXX-XXXX-XXXX-XXXX" bash ~/premi.sh
```

Atau jalankan `bash ~/premi.sh` lalu masukkan License Key secara interaktif.

## Update Script

```bash
rm -f ~/update.sh
wget -qO ~/update.sh https://raw.githubusercontent.com/dalifajr/panelxray/main/update.sh
chmod +x ~/update.sh
bash ~/update.sh
```

## Kelola Lisensi di VPS

```bash
panelxray-license-sync status
panelxray-license-sync refresh
panelxray-license-sync activate
```

## Port Info

```text
TROJAN WS / GRPC       : 443
SHADOWSOCKS WS / GRPC  : 443
VLESS WS / GRPC        : 443 (Non-TLS: 80)
VMESS WS / GRPC        : 443 (Non-TLS: 80)
SSH WS / TLS           : 443 (Non-TLS: 80 / 8880)
DROPBEAR               : 109, 143
OPENSSH                : 22
OPENVPN SSL/TCP        : 1194
```

## Lisensi & Hak Cipta

**Proprietary — All Rights Reserved.** Copyright © 2025–2026 **M Dzulfikri Alifajri** ([belajaridn.id](https://belajaridn.id)).  
Perangkat lunak ini **bukan open-source**. Dilarang menyalin, memodifikasi, mendistribusikan ulang, membuat fork komersial, atau melewati sistem lisensi tanpa izin tertulis / lisensi resmi dari [belajaridn.id](https://belajaridn.id). Lihat file [LICENSE](./LICENSE).
