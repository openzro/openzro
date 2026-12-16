#!/bin/bash
set -e

if ! which curl >/dev/null 2>&1; then
  echo "This script uses curl fetch OpenID configuration from IDP."
  echo "Please install curl and re-run the script https://curl.se/"
  echo ""
  exit 1
fi

if ! which jq >/dev/null 2>&1; then
  echo "This script uses jq to load OpenID configuration from IDP."
  echo "Please install jq and re-run the script https://stedolan.github.io/jq/"
  echo ""
  exit 1
fi

source setup.env
source base.setup.env

if ! which envsubst >/dev/null 2>&1; then
  echo "envsubst is needed to run this script"
  if [[ $(uname) == "Darwin" ]]; then
    echo "you can install it with homebrew (https://brew.sh):"
    echo "brew install gettext"
  else
    if which apt-get >/dev/null 2>&1; then
      echo "you can install it by running"
      echo "apt-get update && apt-get install gettext-base"
    else
      echo "you can install it by installing the package gettext with your package manager"
    fi
  fi
  exit 1
fi

if [[ "x-$OPENZRO_DOMAIN" == "x-" ]]; then
  echo OPENZRO_DOMAIN is not set, please update your setup.env file
  echo If you are migrating from old versions, you might need to update your variables prefixes from
  echo WIRETRUSTEE_.. TO OPENZRO_
  exit 1
fi

# Check if PostgreSQL is set as the store engine
if [[ "$OPENZRO_STORE_CONFIG_ENGINE" == "postgres" ]]; then
  # Exit if 'OPENZRO_STORE_ENGINE_POSTGRES_DSN' is not set
  if [[ -z "$OPENZRO_STORE_ENGINE_POSTGRES_DSN" ]]; then
    echo "Warning: OPENZRO_STORE_CONFIG_ENGINE=postgres but OPENZRO_STORE_ENGINE_POSTGRES_DSN is not set."
    echo "Please add the following line to your setup.env file:"
    echo 'OPENZRO_STORE_ENGINE_POSTGRES_DSN="host=<PG_HOST> user=<PG_USER> password=<PG_PASSWORD> dbname=<PG_DB_NAME> port=<PG_PORT>"'
    exit 1
  fi
  export OPENZRO_STORE_ENGINE_POSTGRES_DSN
fi

# Check if MySQL is set as the store engine
if [[ "$OPENZRO_STORE_CONFIG_ENGINE" == "mysql" ]]; then
  # Exit if 'OPENZRO_STORE_ENGINE_MYSQL_DSN' is not set
  if [[ -z "$OPENZRO_STORE_ENGINE_MYSQL_DSN" ]]; then
    echo "Warning: OPENZRO_STORE_CONFIG_ENGINE=mysql but OPENZRO_STORE_ENGINE_MYSQL_DSN is not set."
    echo "Please add the following line to your setup.env file:"
    echo 'OPENZRO_STORE_ENGINE_MYSQL_DSN="<username>:<password>@tcp(127.0.0.1:3306)/<database>"'
    exit 1
  fi
  export OPENZRO_STORE_ENGINE_MYSQL_DSN
fi

# local development or tests
if [[ $OPENZRO_DOMAIN == "localhost" || $OPENZRO_DOMAIN == "127.0.0.1" ]]; then
  export OPENZRO_MGMT_SINGLE_ACCOUNT_MODE_DOMAIN="openzro.selfhosted"
  export OPENZRO_MGMT_API_ENDPOINT=http://$OPENZRO_DOMAIN:$OPENZRO_MGMT_API_PORT
  unset OPENZRO_MGMT_API_CERT_FILE
  unset OPENZRO_MGMT_API_CERT_KEY_FILE
fi

# if not provided, we generate a turn password
if [[ "x-$TURN_PASSWORD" == "x-" ]]; then
  export TURN_PASSWORD=$(openssl rand -base64 32 | sed 's/=//g')
fi

TURN_EXTERNAL_IP_CONFIG="#"

if [[ "x-$OPENZRO_TURN_EXTERNAL_IP" == "x-" ]]; then
  echo "discovering server's public IP"
  IP=$(curl -s -4 https://jsonip.com | jq -r '.ip')
  if [[ "x-$IP" != "x-" ]]; then
    TURN_EXTERNAL_IP_CONFIG="external-ip=$IP"
  else
    echo "unable to discover server's public IP"
  fi
else
  echo "${OPENZRO_TURN_EXTERNAL_IP}"| egrep '([0-9]{1,3}\.){3}[0-9]{1,3}$' > /dev/null
  if [[ $? -eq 0 ]]; then
    echo "using provided server's public IP"
    TURN_EXTERNAL_IP_CONFIG="external-ip=$OPENZRO_TURN_EXTERNAL_IP"
  else
    echo "provided OPENZRO_TURN_EXTERNAL_IP $OPENZRO_TURN_EXTERNAL_IP is invalid, please correct it and try again"
    exit 1
  fi
fi

export TURN_EXTERNAL_IP_CONFIG

# if not provided, we generate a relay auth secret
if [[ "x-$OPENZRO_RELAY_AUTH_SECRET" == "x-" ]]; then
  export OPENZRO_RELAY_AUTH_SECRET=$(openssl rand -base64 32 | sed 's/=//g')
fi

artifacts_path="./artifacts"
mkdir -p $artifacts_path

# Dex gRPC mTLS certs (ADR-0006). Generated once, persisted
# under artifacts/grpc-certs/ across re-runs of configure.sh.
# CA signs both the server cert (mounted into the dex container)
# and the client cert (mounted into the management container).
# The CN doesn't have to match anything externally — gRPC client
# uses the docker-internal hostname `dex` when dialing.
grpc_certs_path="$artifacts_path/grpc-certs"
if [[ ! -f "$grpc_certs_path/ca.crt" ]]; then
  echo "Generating Dex gRPC mTLS certs (one-time setup)…"
  mkdir -p "$grpc_certs_path"
  # CA
  openssl req -x509 -newkey rsa:4096 -sha256 -nodes -days 3650 \
    -keyout "$grpc_certs_path/ca.key" \
    -out    "$grpc_certs_path/ca.crt" \
    -subj   "/CN=openzro-dex-grpc-ca" 2>/dev/null
  # Server cert (CN=dex matches the docker compose service name)
  openssl req -newkey rsa:2048 -sha256 -nodes \
    -keyout "$grpc_certs_path/server.key" \
    -out    "$grpc_certs_path/server.csr" \
    -subj   "/CN=dex" 2>/dev/null
  echo "subjectAltName = DNS:dex,DNS:localhost,IP:127.0.0.1" \
    >"$grpc_certs_path/server.ext"
  openssl x509 -req -in "$grpc_certs_path/server.csr" \
    -CA "$grpc_certs_path/ca.crt" -CAkey "$grpc_certs_path/ca.key" -CAcreateserial \
    -out "$grpc_certs_path/server.crt" -days 3650 -sha256 \
    -extfile "$grpc_certs_path/server.ext" 2>/dev/null
  # Client cert
  openssl req -newkey rsa:2048 -sha256 -nodes \
    -keyout "$grpc_certs_path/client.key" \
    -out    "$grpc_certs_path/client.csr" \
    -subj   "/CN=openzro-management" 2>/dev/null
  openssl x509 -req -in "$grpc_certs_path/client.csr" \
    -CA "$grpc_certs_path/ca.crt" -CAkey "$grpc_certs_path/ca.key" -CAcreateserial \
    -out "$grpc_certs_path/client.crt" -days 3650 -sha256 2>/dev/null
  rm -f "$grpc_certs_path"/*.csr "$grpc_certs_path"/*.ext "$grpc_certs_path"/*.srl
  chmod 600 "$grpc_certs_path"/*.key
  chmod 644 "$grpc_certs_path"/*.crt
  echo "  Wrote $grpc_certs_path/{ca,server,client}.{crt,key}"
fi

# Dex IdP defaults (ADR-0006). Pinned tag, default admin email,
# bcrypt of a generated admin password when the operator hasn't
# supplied one. The plaintext password is printed ONCE here and
# never persisted — operator must capture it now or rotate via
# dex.config.yaml.
#
# Note: every variable below is `export`-ed unconditionally so
# envsubst sees it regardless of whether the operator set it in
# setup.env (sourced, not auto-exported) or we defaulted it.
if [[ "x-$OPENZRO_DEX_TAG" == "x-" ]]; then
  OPENZRO_DEX_TAG="v2.45.0-distroless"
fi
export OPENZRO_DEX_TAG
if [[ "x-$OPENZRO_DEX_ADMIN_EMAIL" == "x-" ]]; then
  OPENZRO_DEX_ADMIN_EMAIL="admin@${OPENZRO_DOMAIN}"
fi
export OPENZRO_DEX_ADMIN_EMAIL
# Dex refuses sign-ins with a hash whose cost is below 10 or above 16.
bcrypt_format='^\$2[aby]\$1[0-6]\$[./A-Za-z0-9]{53}$'
generated_admin_password=""
if [[ "x-$OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT" == "x-" ]]; then
  generated_admin_password=$(openssl rand -base64 24 | tr -d '/+=' | head -c 24)
  # The password goes through stdin, so it never shows in a process list.
  # Dex has no command to hash one, hence the httpd image as fallback.
  if command -v htpasswd >/dev/null 2>&1; then
    admin_hash_cmd=(htpasswd)
  else
    admin_hash_cmd=(docker run --rm -i httpd:2.4-alpine htpasswd)
  fi
  OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT=$(printf '%s' "$generated_admin_password" | "${admin_hash_cmd[@]}" -niB -C 10 admin | cut -d: -f2 | tr -d '\r\n')
fi
export OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT
# Without a valid hash Dex has no admin who can sign in.
if [[ ! "$OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT" =~ $bcrypt_format ]]; then
  if [[ -n "$generated_admin_password" ]]; then
    echo "Could not hash the generated Dex admin password." >&2
    echo "Install htpasswd (apache2-utils or httpd-tools) or make docker available and re-run the script," >&2
    echo "or set OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT in setup.env." >&2
  else
    echo "OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT in setup.env is not a bcrypt hash with a cost from 10 to 16." >&2
    echo "Put the value in single quotes: in double quotes the shell expands its \$ signs." >&2
  fi
  exit 1
fi
if [[ -n "$generated_admin_password" ]]; then
  cat >&2 <<EOF

================================================================
  Generated Dex admin credentials — capture these NOW. The
  plaintext password is not stored anywhere; only its bcrypt
  hash lands in dex.config.yaml.

    Email:    $OPENZRO_DEX_ADMIN_EMAIL
    Password: $generated_admin_password

  Sign in at https://${OPENZRO_DOMAIN}/dex once the stack is up.
  Rotate by re-running configure.sh with
  OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT set in setup.env.
================================================================

EOF
fi

MGMT_VOLUMENAME="${VOLUME_PREFIX}${MGMT_VOLUMESUFFIX}"
SIGNAL_VOLUMENAME="${VOLUME_PREFIX}${SIGNAL_VOLUMESUFFIX}"
LETSENCRYPT_VOLUMENAME="${VOLUME_PREFIX}${LETSENCRYPT_VOLUMESUFFIX}"
DEX_VOLUMENAME="${VOLUME_PREFIX}dex"
# if volume with wiretrustee- prefix already exists, use it, else create new with openzro-
OLD_PREFIX='wiretrustee-'
if docker volume ls | grep -q "${OLD_PREFIX}${MGMT_VOLUMESUFFIX}"; then
  MGMT_VOLUMENAME="${OLD_PREFIX}${MGMT_VOLUMESUFFIX}"
fi
if docker volume ls | grep -q "${OLD_PREFIX}${SIGNAL_VOLUMESUFFIX}"; then
  SIGNAL_VOLUMENAME="${OLD_PREFIX}${SIGNAL_VOLUMESUFFIX}"
fi
if docker volume ls | grep -q "${OLD_PREFIX}${LETSENCRYPT_VOLUMESUFFIX}"; then
  LETSENCRYPT_VOLUMENAME="${OLD_PREFIX}${LETSENCRYPT_VOLUMESUFFIX}"
fi

export MGMT_VOLUMENAME
export SIGNAL_VOLUMENAME
export LETSENCRYPT_VOLUMENAME
export DEX_VOLUMENAME

#backwards compatibility after migrating to generic OIDC with Auth0
if [[ -z "${OPENZRO_AUTH_OIDC_CONFIGURATION_ENDPOINT}" ]]; then

  if [[ -n "${OPENZRO_AUTH0_DOMAIN}" ]]; then
    # Pre-v0.8.10 setup.env shape — operator only had Auth0
    # config. Bridge into the post-v0.8.10 OIDC-generic shape.
    echo "It seems like you provided an old setup.env file."
    echo "Since the release of v0.8.10, we introduced a new set of properties."
    echo "The script is backward compatible and will continue automatically."
    echo "In the future versions it will be deprecated. Please refer to the documentation to learn about the changes http://openzro.io/docs/getting-started/self-hosting"

    export OPENZRO_AUTH_OIDC_CONFIGURATION_ENDPOINT="https://${OPENZRO_AUTH0_DOMAIN}/.well-known/openid-configuration"
    export OPENZRO_USE_AUTH0="true"
    export OPENZRO_AUTH_AUDIENCE=${OPENZRO_AUTH0_AUDIENCE}
    export OPENZRO_AUTH_CLIENT_ID=${OPENZRO_AUTH0_CLIENT_ID}
  else
    # ADR-0006 default path: when no external OIDC endpoint is
    # supplied, point everything at the embedded Dex container
    # the operator gets in this same compose bundle. Skip the
    # discovery-doc fetch — Dex is not running yet when this
    # script executes and we know its URL shape from its
    # issuer; the management server will refresh JWKs at
    # runtime against the live Dex.
    echo "Using embedded Dex IdP at https://${OPENZRO_DOMAIN}/dex (set OPENZRO_AUTH_OIDC_CONFIGURATION_ENDPOINT in setup.env to override)."
    export OPENZRO_AUTH_OIDC_CONFIGURATION_ENDPOINT="https://${OPENZRO_DOMAIN}/dex/.well-known/openid-configuration"
    export OPENZRO_AUTH_AUTHORITY="https://${OPENZRO_DOMAIN}/dex"
    export OPENZRO_AUTH_JWT_CERTS="https://${OPENZRO_DOMAIN}/dex/keys"
    export OPENZRO_AUTH_TOKEN_ENDPOINT="https://${OPENZRO_DOMAIN}/dex/token"
    export OPENZRO_AUTH_DEVICE_AUTH_ENDPOINT="https://${OPENZRO_DOMAIN}/dex/device/code"
    export OPENZRO_AUTH_PKCE_AUTHORIZATION_ENDPOINT="https://${OPENZRO_DOMAIN}/dex/auth"
    export OPENZRO_USE_AUTH0="false"
    export OPENZRO_AUTH_CLIENT_ID="${OPENZRO_AUTH_CLIENT_ID:-openzro-dashboard}"
    export OPENZRO_AUTH_AUDIENCE="${OPENZRO_AUTH_AUDIENCE:-openzro-dashboard}"
    export OPENZRO_DASH_AUTH_AUDIENCE="${OPENZRO_DASH_AUTH_AUDIENCE:-openzro-dashboard}"
    export OPENZRO_AUTH_SUPPORTED_SCOPES="${OPENZRO_AUTH_SUPPORTED_SCOPES:-openid profile email offline_access groups}"
    # Marker so the rest of the script knows to skip the
    # discovery-doc download below.
    OPENZRO_AUTH_USING_EMBEDDED_DEX=1
  fi
fi

if [[ -z "${OPENZRO_AUTH_USING_EMBEDDED_DEX:-}" ]]; then
  echo "loading OpenID configuration from ${OPENZRO_AUTH_OIDC_CONFIGURATION_ENDPOINT} to the openid-configuration.json file"
  curl "${OPENZRO_AUTH_OIDC_CONFIGURATION_ENDPOINT}" -q -o ${artifacts_path}/openid-configuration.json

  export OPENZRO_AUTH_AUTHORITY=$(jq -r '.issuer' ${artifacts_path}/openid-configuration.json)
  export OPENZRO_AUTH_JWT_CERTS=$(jq -r '.jwks_uri' ${artifacts_path}/openid-configuration.json)
  export OPENZRO_AUTH_TOKEN_ENDPOINT=$(jq -r '.token_endpoint' ${artifacts_path}/openid-configuration.json)
  export OPENZRO_AUTH_DEVICE_AUTH_ENDPOINT=$(jq -r '.device_authorization_endpoint' ${artifacts_path}/openid-configuration.json)
  export OPENZRO_AUTH_PKCE_AUTHORIZATION_ENDPOINT=$(jq -r '.authorization_endpoint' ${artifacts_path}/openid-configuration.json)
fi

if [[ ! -z "${OPENZRO_AUTH_DEVICE_AUTH_CLIENT_ID}" ]]; then
  # user enabled Device Authorization Grant feature
  export OPENZRO_AUTH_DEVICE_AUTH_PROVIDER="hosted"
fi

if [ "$OPENZRO_TOKEN_SOURCE" = "idToken" ]; then
    export OPENZRO_AUTH_PKCE_USE_ID_TOKEN=true
fi

# Check if letsencrypt was disabled
if [[ "$OPENZRO_DISABLE_LETSENCRYPT" == "true" ]]; then
  export OPENZRO_DASHBOARD_ENDPOINT="https://$OPENZRO_DOMAIN:443"
  export OPENZRO_SIGNAL_ENDPOINT="https://$OPENZRO_DOMAIN:$OPENZRO_SIGNAL_PORT"
  export OPENZRO_RELAY_ENDPOINT="rels://$OPENZRO_DOMAIN:$OPENZRO_RELAY_PORT/relay"

  echo "Letsencrypt was disabled, the Https-endpoints cannot be used anymore"
  echo " and a reverse-proxy with Https needs to be placed in front of openzro!"
  echo "The following forwards have to be setup:"
  echo "- $OPENZRO_DASHBOARD_ENDPOINT -http-> dashboard:80"
  echo "- $OPENZRO_MGMT_API_ENDPOINT/api -http-> management:$OPENZRO_MGMT_API_PORT"
  echo "- $OPENZRO_MGMT_API_ENDPOINT/management.ManagementService/ -grpc-> management:$OPENZRO_MGMT_API_PORT"
  echo "- $OPENZRO_SIGNAL_ENDPOINT/signalexchange.SignalExchange/ -grpc-> signal:80"
  echo "- $OPENZRO_RELAY_ENDPOINT/ -http-> relay:33080"
  echo "You most likely also have to change OPENZRO_MGMT_API_ENDPOINT in base.setup.env and port-mappings in docker-compose.yml.tmpl and rerun this script."
  echo " The target of the forwards depends on your setup. Beware of the gRPC protocol instead of http for management and signal!"
  echo "You are also free to remove any occurrences of the Letsencrypt-volume $LETSENCRYPT_VOLUMENAME"
  echo ""

  export OPENZRO_SIGNAL_PROTOCOL="https"
  unset OPENZRO_LETSENCRYPT_DOMAIN
  unset OPENZRO_MGMT_API_CERT_FILE
  unset OPENZRO_MGMT_API_CERT_KEY_FILE
fi

# Check if management identity provider is set
if [ -n "$OPENZRO_MGMT_IDP" ]; then
  EXTRA_CONFIG={}

  # extract extra config from all env prefixed with OPENZRO_IDP_MGMT_EXTRA_
  for var in ${!OPENZRO_IDP_MGMT_EXTRA_*}; do
    # convert key snake case to camel case
    key=$(
      echo "${var#OPENZRO_IDP_MGMT_EXTRA_}" | awk -F "_" \
        '{for (i=1; i<=NF; i++) {output=output substr($i,1,1) tolower(substr($i,2))} print output}'
    )
    value="${!var}"

   echo "$var"
    EXTRA_CONFIG=$(jq --arg k "$key" --arg v "$value" '.[$k] = $v' <<<"$EXTRA_CONFIG")
  done

  export OPENZRO_MGMT_IDP
  export OPENZRO_IDP_MGMT_CLIENT_ID
  export OPENZRO_IDP_MGMT_CLIENT_SECRET
  export OPENZRO_IDP_MGMT_EXTRA_CONFIG=$EXTRA_CONFIG
else
  export OPENZRO_IDP_MGMT_EXTRA_CONFIG={}
fi

IFS=',' read -r -a REDIRECT_URL_PORTS <<< "$OPENZRO_AUTH_PKCE_REDIRECT_URL_PORTS"
REDIRECT_URLS=""
for port in "${REDIRECT_URL_PORTS[@]}"; do
    REDIRECT_URLS+="\"http://localhost:${port}\","
done

export OPENZRO_AUTH_PKCE_REDIRECT_URLS=${REDIRECT_URLS%,}

# Remove audience for providers that do not support it
if [ "$OPENZRO_DASH_AUTH_USE_AUDIENCE" = "false" ]; then
    export OPENZRO_DASH_AUTH_AUDIENCE=none
    export OPENZRO_AUTH_PKCE_AUDIENCE=
fi

# Read the encryption key
if test -f 'management.json'; then
    encKey=$(jq -r  ".DataStoreEncryptionKey" management.json)
    if [[ "$encKey" != "null" ]]; then
        export OPENZRO_DATASTORE_ENC_KEY=$encKey

    fi
fi

env | grep OPENZRO

bkp_postfix="$(date +%s)"
if test -f "${artifacts_path}/docker-compose.yml"; then
    cp $artifacts_path/docker-compose.yml "${artifacts_path}/docker-compose.yml.bkp.${bkp_postfix}"
fi

if test -f "${artifacts_path}/management.json"; then
    cp $artifacts_path/management.json "${artifacts_path}/management.json.bkp.${bkp_postfix}"
fi

if test -f "${artifacts_path}/turnserver.conf"; then
    cp ${artifacts_path}/turnserver.conf "${artifacts_path}/turnserver.conf.bkp.${bkp_postfix}"
fi
envsubst <docker-compose.yml.tmpl >$artifacts_path/docker-compose.yml
envsubst <management.json.tmpl | jq . >$artifacts_path/management.json
envsubst <turnserver.conf.tmpl >$artifacts_path/turnserver.conf
# Dex config (ADR-0006). Single-quoted bcrypt placeholders in the
# template need a YAML-friendly value; envsubst handles the
# substitution. The output sits next to docker-compose.yml so
# the dex service's volume mount finds it.
envsubst <dex.config.yaml.tmpl >$artifacts_path/dex.config.yaml
# openZro brand theme assets (logo + favicon + styles.css).
# The dex service mounts $artifacts_path/web/themes/openzro
# into the container at /srv/dex/web/themes/openzro alongside
# Dex's bundled themes/light + themes/dark.
mkdir -p $artifacts_path/web/themes/openzro
cp web/themes/openzro/{logo.png,favicon.png,styles.css} $artifacts_path/web/themes/openzro/
