#!/usr/bin/env bash
set -euo pipefail

cd /var/www/html

# Ensure writable Laravel directories exist (important when storage is bind-mounted)
mkdir -p \
    storage/app/public \
    storage/framework/cache/data \
    storage/framework/sessions \
    storage/framework/views \
    storage/logs \
    bootstrap/cache

chown -R www-data:www-data storage/framework storage/logs bootstrap/cache
# Only fix top-level ownership on storage/app/public so huge photo dirs don't slow startup
chown www-data:www-data storage/app storage/app/public || true

# Ensure public/storage symlink is present
if [ ! -L public/storage ]; then
    rm -rf public/storage
    php artisan storage:link || true
fi

# Cache config/routes/views in production (do NOT auto-run migrate due to dump drift)
if [ "${APP_ENV:-production}" = "production" ]; then
    php artisan config:cache || true
    php artisan route:cache || true
    php artisan view:cache || true
    php artisan filament:cache-components || true
fi

exec "$@"
