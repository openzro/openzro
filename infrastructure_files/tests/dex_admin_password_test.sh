#!/bin/bash
# Checks that configure.sh never leaves the install without a working Dex
# admin password. Each case runs the real script on a copy of this
# directory, with curl stubbed. Needs docker, jq, openssl and envsubst.
set -u

src=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FAIL: $case_name: $*"; failures=$((failures + 1)); }

# A PATH with every tool of the host except htpasswd and curl.
bin="$work/bin"
mkdir "$bin"
IFS=: read -r -a path_dirs <<<"$PATH"
for dir in "${path_dirs[@]}"; do
  for tool in "$dir"/*; do
    name=${tool##*/}
    [[ -x "$tool" && "$name" != htpasswd && "$name" != curl && ! -e "$bin/$name" ]] && ln -s "$tool" "$bin/$name"
  done
done
cat >"$bin/curl" <<'STUB'
#!/bin/bash
json='{"issuer":"https://idp.example.com/","jwks_uri":"https://idp.example.com/keys",
"authorization_endpoint":"https://idp.example.com/auth","token_endpoint":"https://idp.example.com/token",
"device_authorization_endpoint":"https://idp.example.com/device"}'
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then echo "$json" >"$2"; exit; fi
  shift
done
echo "$json"
STUB
chmod +x "$bin/curl"

# run NAME PATH [setup.env line]: runs configure.sh and sets status, out, hash.
run() {
  case_name=$1
  local dir="$work/$1"
  mkdir "$dir"
  cp -r "$src"/*.tmpl* "$src"/configure.sh "$src"/base.setup.env "$src"/web "$dir/"
  cat >"$dir/setup.env" <<CONF
OPENZRO_DOMAIN=localhost
OPENZRO_AUTH_OIDC_CONFIGURATION_ENDPOINT=https://idp.example.com/.well-known/openid-configuration
OPENZRO_AUTH_CLIENT_ID=test
OPENZRO_AUTH_AUDIENCE=test
OPENZRO_USE_AUTH0=false
OPENZRO_AUTH_SUPPORTED_SCOPES=openid
OPENZRO_MGMT_IDP=none
OPENZRO_DISABLE_LETSENCRYPT=true
OPENZRO_TURN_EXTERNAL_IP=1.2.3.4
${3:-}
CONF
  out=$(cd "$dir" && PATH="$2" bash configure.sh 2>&1)
  status=$?
  config="$dir/artifacts/dex.config.yaml"
  hash=$(sed -n "s/^    hash: '\(.*\)'/\1/p" "$config" 2>/dev/null)
}

expect_generated_password_works() {
  [[ $status -eq 0 ]] || fail "exit status $status: $(tail -5 <<<"$out")"
  local password
  password=$(sed -n 's/^ *Password: //p' <<<"$out")
  [[ -n "$password" ]] || fail "no password printed"
  printf 'admin:%s\n' "$hash" >"$work/users"
  printf '%s' "$password" |
    docker run --rm -i -v "$work/users:/users:ro" httpd:2.4-alpine htpasswd -vi /users admin >/dev/null 2>&1 ||
    fail "the printed password does not match the hash '$hash'"
}

expect_refused() {
  [[ $status -ne 0 ]] || fail "configure.sh succeeded"
  grep -q 'Password: ' <<<"$out" && fail "printed a password that does not work"
  [[ -e "$config" ]] && fail "wrote dex.config.yaml"
  grep -q 'OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT' <<<"$out" || fail "the error does not name the variable"
}

run without-htpasswd "$bin"
expect_generated_password_works

if command -v htpasswd >/dev/null 2>&1; then
  mkdir "$work/with"
  ln -s "$(command -v htpasswd)" "$work/with/htpasswd"
  run with-htpasswd "$work/with:$bin"
  expect_generated_password_works
fi

mkdir "$work/broken"
printf '#!/bin/bash\nexit 125\n' >"$work/broken/docker"
chmod +x "$work/broken/docker"
run nothing-can-hash "$work/broken:$bin"
expect_refused

# In double quotes the shell expands $2y, $10 and the rest of the hash.
valid='$2y$10$abcdefghijklmnopqrstuuABCDEFGHIJKLMNOPQRSTUVWXYZ01234'
run mangled-by-quotes "$bin" "OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT=\"$valid\""
expect_refused

run supplied-hash "$bin" "OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT='$valid'"
[[ $status -eq 0 && "$hash" == "$valid" ]] || fail "status $status, hash '$hash'"

# Dex rejects a sign-in when the cost of the hash is outside 10 to 16.
for cost in 03 04 09 17 31 32; do
  run "cost-$cost" "$bin" "OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT='${valid/10/$cost}'"
  expect_refused
done
run cost-16 "$bin" "OPENZRO_DEX_ADMIN_PASSWORD_BCRYPT='${valid/10/16}'"
[[ $status -eq 0 && "$hash" == "${valid/10/16}" ]] || fail "status $status, hash '$hash'"

[[ $failures -eq 0 ]] && echo "ok" || exit 1
