#!/usr/bin/env bash
set -euo pipefail

cd /var/www/html

mkdir -p storage/framework/cache/data storage/framework/sessions storage/framework/views storage/logs bootstrap/cache
chown -R www-data:www-data storage bootstrap/cache

# Write .env from injected container environment once (APP_KEY is provided externally
# so the key remains stable across rebuilds and encrypted fields stay readable).
if [ ! -f .env ]; then
  cp .env.example .env
  php -r '
    $envFile = "/var/www/html/.env";
    $lines = file($envFile, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES);
    $keys = [
      "APP_NAME", "APP_ENV", "APP_KEY", "APP_DEBUG", "APP_URL", "ASSET_URL",
      "TRUSTED_PROXIES", "ALLOW_REGISTRATION", "LOG_CHANNEL", "LOG_STACK", "LOG_LEVEL",
      "DB_CONNECTION", "DB_HOST", "DB_PORT", "DB_DATABASE", "DB_USERNAME", "DB_PASSWORD",
      "SESSION_DRIVER", "SESSION_ENCRYPT", "SESSION_SECURE_COOKIE", "SESSION_HTTP_ONLY",
      "SESSION_SAME_SITE", "SESSION_PATH", "QUEUE_CONNECTION", "CACHE_STORE", "CACHE_LIMITER",
      "GATEWAY_ORDER_EXPIRY_MINUTES", "GATEWAY_LATE_PAYMENT_GRACE_HOURS",
      "GATEWAY_VERIFICATION_NODE_ID", "GATEWAY_WEBHOOK_ALLOW_INSECURE",
      "GATEWAY_ALLOW_INSECURE_REDIRECTS", "GATEWAY_ENABLE_PAYTM_BUSINESS",
    ];
    $vals = [];
    foreach ($keys as $k) {
      $v = getenv($k);
      if ($v !== false && $v !== "") $vals[$k] = $v;
    }
    $out = [];
    $seen = [];
    foreach ($lines as $line) {
      if (preg_match("/^([A-Z0-9_]+)=/", $line, $m)) {
        $k = $m[1];
        $seen[$k] = true;
        $out[] = array_key_exists($k, $vals) ? $k . "=" . $vals[$k] : $line;
      } else {
        $out[] = $line;
      }
    }
    foreach ($vals as $k => $v) {
      if (!isset($seen[$k])) $out[] = $k . "=" . $v;
    }
    file_put_contents($envFile, implode("\n", $out) . "\n", LOCK_EX);
  '
  chmod 600 .env
fi

# Wait for MySQL to accept connections before migrating.
DB_HOST="${DB_HOST:-127.0.0.1}"
DB_PORT="${DB_PORT:-3306}"
for i in $(seq 1 60); do
  if php -r '
    $h = getenv("DB_HOST") ?: "127.0.0.1";
    $p = getenv("DB_PORT") ?: "3306";
    try { new PDO("mysql:host=$h;port=$p", getenv("DB_USERNAME") ?: "root", getenv("DB_PASSWORD") ?: ""); exit(0); }
    catch (Throwable $e) { exit(1); }
  '; then
    break
  fi
  echo "[upi-gateway] waiting for MySQL at ${DB_HOST}:${DB_PORT} (${i}/60)..."
  sleep 2
done

runuser -u www-data -- php artisan migrate --force --no-interaction

# Idempotently create the admin and merchant accounts, Live keys, and webhook config.
# The merchant UPI ID (VPA) is intentionally left for setup in the gateway admin dashboard.
runuser -u www-data -- php artisan tinker --no-interaction --execute='
  $installer = app(\App\Support\InstallationManager::class);
  $adminEmail = env("GATEWAY_ADMIN_EMAIL", "");
  $adminPassword = env("GATEWAY_ADMIN_PASSWORD", "");
  if ($adminEmail && $adminPassword && !\App\Models\User::where("role", "admin")->exists()) {
    $installer->createAdminUser(env("GATEWAY_ADMIN_NAME", "UPI Gateway Admin"), $adminEmail, $adminPassword);
  }

  $merchantEmail = env("GATEWAY_MERCHANT_EMAIL", "");
  if ($merchantEmail) {
    $merchant = \App\Models\User::where("email", $merchantEmail)->first();
    if (!$merchant) {
      $merchant = \App\Models\User::create([
        "name" => env("GATEWAY_MERCHANT_NAME", "BookMyGirlfriend"),
        "business_name" => env("GATEWAY_MERCHANT_BUSINESS_NAME", "BookMyGirlfriend"),
        "email" => $merchantEmail,
        "password" => env("GATEWAY_MERCHANT_PASSWORD", bin2hex(random_bytes(16))),
        "role" => "merchant",
        "is_active" => true,
      ]);
    }
    $key = env("GATEWAY_LIVE_API_KEY", "");
    $secret = env("GATEWAY_LIVE_API_SECRET", "");
    $whsec = env("GATEWAY_LIVE_WEBHOOK_SECRET", "");
    $update = [];
    if ($key !== "") $update["api_key"] = $key;
    if ($secret !== "") $update["api_secret"] = $secret;
    if ($whsec !== "") $update["webhook_secret"] = $whsec;
    if (($w = env("GATEWAY_MERCHANT_WEBHOOK_URL", "")) !== "") $update["webhook_url"] = $w;
    if (($d = env("GATEWAY_MERCHANT_REDIRECT_DOMAINS", "")) !== "") {
      $update["redirect_domains"] = array_values(array_filter(array_map("trim", explode(",", $d))));
    }
    if ($update) $merchant->forceFill($update)->save();
  }

  if (!$installer->isInstalled()) {
    $installer->markInstalled();
  }
'

runuser -u www-data -- php artisan config:cache --no-interaction

# Background queue worker and Laravel scheduler (orders:check-pending + webhook outbox).
runuser -u www-data -- bash -c 'while true; do php /var/www/html/artisan queue:work --tries=3 --sleep=3 --timeout=180 --no-interaction || sleep 5; done' &
runuser -u www-data -- bash -c 'while true; do php /var/www/html/artisan schedule:run --no-interaction; sleep 60; done' &

echo "[upi-gateway] ready"
exec apache2-foreground
