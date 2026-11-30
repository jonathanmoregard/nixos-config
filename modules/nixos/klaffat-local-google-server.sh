set -euo pipefail
export BASE_URL=http://localhost:@port@
export DATABASE_URL='postgresql:///@databaseName@?host=/run/postgresql'
export KLAFFAT_BIND=127.0.0.1:@port@
export KLAFFAT_BUS=inprocess
export KLAFFAT_COOKIE_SECURE=0
export KLAFFAT_DEV_AUTH_TOKEN=klaffat-local-google-dev-auth-token
export KLAFFAT_DEV_MAILBOX=1
export KLAFFAT_ENV=development
export KLAFFAT_KEK_PATH=@preparedDir@/kek
export KLAFFAT_LOCAL_GOOGLE_STATE_DIR=@stateDir@
export KLAFFAT_MAILER=memory
export KLAFFAT_STATIC_DIR=@preparedDir@/static
export PORT=@port@
export RUST_LOG=info
unset @endpointOverrideNames@

@preparedDir@/klaffat migrate
exec @preparedDir@/klaffat
