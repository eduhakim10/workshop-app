# Migrasi & Deploy Workshop (`workshop-app` + `workshop-mobile`) ke Contabo

Panduan lengkap untuk memindahkan **workshop-app** (Laravel 11 + Filament 3), **workshop-mobile** (Next.js 15), **database MariaDB/MySQL**, dan **file upload foto** ke VPS Contabo tanpa mengganggu aplikasi existing (Customer Portal, WafeBot, Wafenue).

## Peta Port di Contabo (Anti Bentrok)

| Service | Bind di Host Contabo | Domain |
|---|---|---|
| Host Nginx | `:80`, `:443` | Semua domain (Reverse Proxy + SSL) |
| Wafenue Web / API *(existing)* | `127.0.0.1:3000`, `127.0.0.1:8000` | `app.wafe.co.id`, `api-wafenue.wafe.co.id` |
| WafeBot *(existing)* | `:3001` | — |
| **workshop-app (baru)** | **`127.0.0.1:8010`** | `mtikarawang.com` |
| **workshop-mobile (baru)** | **`127.0.0.1:3010`** | `mobile.mtikarawang.com` |
| **workshop-db (MariaDB 10.6)** | **`127.0.0.1:3307`** | Internal Docker (`db:3306`) |

> **Kenapa MariaDB 10.6?** Dump existing (`22-10-2026workshop.sql`) berasal dari `10.6.23-MariaDB` dan mengandung header `/*M!999999\- enable the sandbox mode */`. Menggunakan `mariadb:10.6` menjamin import 100% mulus tanpa error sintaks atau collation.

---

## STEP 1 — Persiapan di Contabo

```bash
# Cek port 8010, 3010, 3307 belum dipakai
ss -tlnp | grep -E ':8010|:3010|:3307' || echo "Aman, semua port kosong"

mkdir -p /opt
cd /opt
git clone https://github.com/eduhakim10/workshop-app.git /opt/workshop-app
git clone git@github.com:eduarifrahmanhakim/workshop-mobile.git /opt/workshop-mobile
```

---

## STEP 2 — Setup `.env` & Nyalakan Database Container Dulu

```bash
cd /opt/workshop-app
cp .env.docker.example .env
chmod 600 .env
nano .env
```

**Wajib samakan dari `.env` server lama:**
- `APP_KEY` (agar data terenkripsi / cookie tetap valid)
- `JWT_SECRET` (agar user mobile tidak perlu login ulang paksa)
- `DB_DATABASE=workshop_app`, `DB_USERNAME=workshop`, `DB_PASSWORD`, `DB_ROOT_PASSWORD` (pakai password baru yang kuat untuk container MariaDB)

Nyalakan **hanya container `db`** dulu agar siap menerima import:

```bash
cd /opt/workshop-app
docker compose up -d db
docker compose ps   # pastikan status workshop-db = healthy
```

---

## STEP 3 — Migrasi Database MySQL / MariaDB (Zero Data Loss)

### 3.1 Dump dari Server Lama
*(Disarankan aktifkan mode maintenance sebentar di server lama saat cutover final agar tidak ada data baru yang masuk selama proses dump.)*

Jalankan di **server lama**:

```bash
# (Opsional saat cutover final) php artisan down
mysqldump -u USER_LAMA -p \
  --single-transaction \
  --quick \
  --routines \
  --triggers \
  --default-character-set=utf8mb4 \
  workshop_app | gzip > /tmp/workshop_app_prod.sql.gz

ls -lh /tmp/workshop_app_prod.sql.gz
```

### 3.2 Transfer File Dump ke Contabo

Dari server lama (atau laptop):

```bash
scp /tmp/workshop_app_prod.sql.gz root@IP_CONTABO:/opt/workshop-app/
```

### 3.3 Import ke Container `workshop-db` di Contabo

```bash
cd /opt/workshop-app
set -a && source .env && set +a

gunzip < workshop_app_prod.sql.gz \
  | docker compose exec -T db mariadb -u"${DB_USERNAME}" -p"${DB_PASSWORD}" "${DB_DATABASE}"
```

### 3.4 Verifikasi Hasil Import

```bash
docker compose exec db mariadb -u"${DB_USERNAME}" -p"${DB_PASSWORD}" "${DB_DATABASE}" \
  -e "SHOW TABLES; SELECT COUNT(*) AS total_services FROM services; SELECT COUNT(*) AS total_customers FROM customers;"
```

Setelah terverifikasi, hapus file dump sementara dari folder app (atau pindahkan ke folder backup):

```bash
mv /opt/workshop-app/workshop_app_prod.sql.gz /opt/workshop-backups/ 2>/dev/null || rm -f /opt/workshop-app/workshop_app_prod.sql.gz
```

> **Peringatan Penting (Migration Drift):**
> Jangan jalankan `php artisan migrate` polos karena database berasal dari dump. Jika nanti ada migration baru, jalankan spesifik per file:
> `docker compose exec app php artisan migrate --path=database/migrations/nama_file.php --force`

---

## STEP 4 — Migrasi Folder Foto & File Upload (`storage/app/public`)

Karena foto (`after_photos`, `service_photos`, `service_requests`, `signatures`) berukuran besar (beberapa GB), gunakan `rsync` agar bisa *resume* kalau koneksi putus:

Jalankan di **Contabo** (tarik dari server lama):

```bash
mkdir -p /opt/workshop-app/storage/app/public

rsync -avz --progress \
  user@IP_SERVER_LAMA:/PATH_LAMA/workshop-app/storage/app/public/ \
  /opt/workshop-app/storage/app/public/

# Samakan ownership dengan user www-data di dalam container PHP (UID 33, GID 33)
chown -R 33:33 /opt/workshop-app/storage/app/public
```

*(Kalau mau migrasi bertahap tanpa downtime lama: jalankan `rsync` pertama kali sebelum cutover, lalu saat cutover jalankan ulang perintah `rsync` yang sama — proses kedua hanya akan menyalin foto baru dalam hitungan detik.)*

---

## STEP 5 — Build & Jalankan `workshop-app` dan `workshop-mobile`

### 5.1 Jalankan `workshop-app`

```bash
cd /opt/workshop-app
docker compose up -d --build app
docker compose logs -f --tail=50 app

# Tes di localhost Contabo
curl -sS http://127.0.0.1:8010/up
```

### 5.2 Jalankan `workshop-mobile`

```bash
cd /opt/workshop-mobile
cp .env.docker.example .env
nano .env   # pastikan NEXT_PUBLIC_API_* mengarah ke https://mtikarawang.com

docker compose up -d --build
docker compose logs -f --tail=50 web

# Tes di localhost Contabo
curl -sI http://127.0.0.1:3010 | head -n 5
```

---

## STEP 6 — Tambah Nginx Virtual Host + SSL di Contabo

### 6.1 `mtikarawang.com` → `workshop-app` (`127.0.0.1:8010`)

```bash
nano /etc/nginx/sites-available/workshop-app.conf
```

```nginx
server {
    listen 80;
    listen [::]:80;
    server_name mtikarawang.com www.mtikarawang.com;

    client_max_body_size 64M;

    location / {
        proxy_pass http://127.0.0.1:8010;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 300s;
    }
}
```

### 6.2 `mobile.mtikarawang.com` → `workshop-mobile` (`127.0.0.1:3010`)

```bash
nano /etc/nginx/sites-available/workshop-mobile.conf
```

```nginx
server {
    listen 80;
    listen [::]:80;
    server_name mobile.mtikarawang.com;

    client_max_body_size 64M;

    location / {
        proxy_pass http://127.0.0.1:3010;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 120s;
    }
}
```

### 6.3 Aktifkan & Pasang SSL (Setelah DNS A Record Diarahkan ke IP Contabo)

```bash
ln -sf /etc/nginx/sites-available/workshop-app.conf /etc/nginx/sites-enabled/
ln -sf /etc/nginx/sites-available/workshop-mobile.conf /etc/nginx/sites-enabled/

nginx -t && systemctl reload nginx

certbot --nginx -d mtikarawang.com -d mobile.mtikarawang.com
```

---

## STEP 7 — Backup Otomatis Harian (Wajib!)

```bash
mkdir -p /opt/workshop-backups
crontab -e
```

Tambahkan baris berikut (backup DB tiap jam 02:00 pagi, simpan 14 hari terakhir):

```cron
0 2 * * * cd /opt/workshop-app && set -a && . ./.env && set +a && docker compose exec -T db mariadb-dump --single-transaction --quick -u"$DB_USERNAME" -p"$DB_PASSWORD" "$DB_DATABASE" | gzip > /opt/workshop-backups/workshop_app-$(date +\%F).sql.gz && find /opt/workshop-backups -name "workshop_app-*.sql.gz" -mtime +14 -delete
```

---

## Update Kode Harian Setelah Live

**Update `workshop-app`:**
```bash
cd /opt/workshop-app
git pull origin main
docker compose up -d --build app
```

**Update `workshop-mobile`:**
```bash
cd /opt/workshop-mobile
git pull origin main
docker compose up -d --build
```

---

## Opsional: Jika Ingin Pakai MySQL/MariaDB Existing di Host Contabo (Tanpa Container `db`)

Jika di Contabo sudah ada MariaDB/MySQL host yang ingin dipakai bersama:
1. Buat database `workshop_app` dan user di MySQL host Contabo, izinkan koneksi dari subnet Docker (`172.16.0.0/12`).
2. Di `/opt/workshop-app/docker-compose.yml`, tambahkan di bawah service `app`:
   ```yaml
   extra_hosts:
     - "host.docker.internal:host-gateway"
   ```
3. Set `DB_HOST=host.docker.internal` di `.env` lalu jalankan `docker compose up -d --no-deps --build app`.

*(Namun tetap lebih disarankan pakai container `workshop-db` terpisah agar terisolasi penuh dan mudah di-backup/pindah server.)*
