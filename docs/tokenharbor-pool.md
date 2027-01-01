# TokenHarbor pool refill

How to log into the TokenHarbor Google accounts, read the masked API keys and
sync the account labels into `secrets/tokenharbor-pool-env.age`.

## Files

- `secrets/tokenharbor-pool-env.age` holds
  `LITELLM_TOKENHARBOR_KEY_<N>` and `LITELLM_TOKENHARBOR_EMAIL_<N>`.
- `modules/litellm/models/default.nix` has `tokenharborPoolSize`. It must equal
  the highest key index.
- `modules/litellm/limits-exporter.py` reads both key and email variables.
  Missing email falls back to `th-<N>`.

The secret is encrypted to `age-keys/server.pub` only, so the PC identity
cannot decrypt it. Decrypt it through `server`.

## 1. Map agenix suffixes

Run from the repository root:

```bash
ssh server 'age -d -i ~/.ssh/age_pq_identity' < secrets/tokenharbor-pool-env.age \
  | awk -F= '/^LITELLM_TOKENHARBOR_KEY_/ {
      idx=$1; sub(/^.*KEY_/, "", idx);
      print idx, substr($2, length($2)-3)
    }' | sort -n
```

The second column is the last four characters of the key. It matches the
`••XXXX` mask shown in TokenHarbor.

## 2. Open the relay tab and switch account

```python
tab = await browser.open(name="th", app="relay",
                         url="https://tokenharbor.ai/dashboard/home")
```

Sign out before each account:

```python
await tab.goto("https://tokenharbor.ai/logout")
```

Click the `role=button` named `Sign out`, then wait for
`https://tokenharbor.ai/login`.

Then click `Continue with Google` and wait for the Google account chooser.
Click the chooser link whose name contains the target email. Prefer the
account tile over `Использовать другой аккаунт`: typing the email on the
identifier page made Bitwarden fill a different Google account's password, and
Google replied `Неправильный пароль`.

Two login paths were observed:

- If the Google session is still valid, the chooser click returns directly to
  `https://tokenharbor.ai/dashboard/home`. The account button reads
  `<local-part>. Switch account`. No password prompt appears.
- If Google asks for the password, focus `input[type=password]`, bring the
  relay tab forward with `tab.run("await page.bringToFront();")`, then send a
  native Wayland `Ctrl+Shift+L`:

```bash
niri msg --json windows
niri msg action focus-window --id <chrome-window-id>
nix run nixpkgs#wtype -- -M ctrl -M shift -k l
```

Then click `Далее` / `Next`, accept any consent button, and wait for the
dashboard.

Gotcha: `tab.press("Control+Shift+L")` through relay does not trigger
Bitwarden's Chrome command. The password field stays empty. The shortcut must
go through the compositor as real keyboard input (`wtype` on niri/X11-safe
Wayland).

Confirm success by waiting for a `role=button` named
`<local-part>. Switch account`. Do not trust `tab.url()` alone right after
the chooser click: the old `accounts.google.com` URL can race the rendered
TokenHarbor dashboard.

## 3. Read the masked key

Navigate to `https://tokenharbor.ai/dashboard/home/keys`. The key row contains
`omp Active ••XXXX, No limit, ...`. Extract every mask:

```python
txt = await tab.text()
import re
re.findall(r"••([A-Za-z0-9_-]+)", txt)
```

One account can have more than one key. Record every suffix for the account,
then match it to the index from step 1.

## 4. Write the email label

Replace `<N>` and `<email>`, preserving all other lines:

```bash
ssh server 'age -d -i ~/.ssh/age_pq_identity' < secrets/tokenharbor-pool-env.age \
  | awk -v n='<N>' -v email='<email>' '
      $0 ~ ("^LITELLM_TOKENHARBOR_EMAIL_" n "=") { next }
      { print }
      END { print "LITELLM_TOKENHARBOR_EMAIL_" n "=" email }
    ' \
  | age -r "$(cat age-keys/server.pub)" > secrets/tokenharbor-pool-env.age.tmp
mv secrets/tokenharbor-pool-env.age.tmp secrets/tokenharbor-pool-env.age
```

Check only the variable names, not the secret values:

```bash
ssh server 'age -d -i ~/.ssh/age_pq_identity' < secrets/tokenharbor-pool-env.age \
  | awk -F= '/^LITELLM_TOKENHARBOR_EMAIL_/ { print $1"="$2 }'
```

## 5. Add a new key to the pool

Append `LITELLM_TOKENHARBOR_KEY_<N>` and
`LITELLM_TOKENHARBOR_EMAIL_<N>` to the secret, then set
`tokenharborPoolSize = <N>` in `modules/litellm/models/default.nix`. If the
secret was written with an omp placeholder, verify it expanded without printing
the value:

```bash
ssh server 'age -d -i ~/.ssh/age_pq_identity' < secrets/tokenharbor-pool-env.age \
  | awk -F= '/^LITELLM_TOKENHARBOR_KEY_<N>=/ {
      print "len=" length($2), "prefix_ok=" (substr($2, 1, 4) == "thk_")
    }'
```

Expected: `len=73 prefix_ok=1`.

## 6. Verify and deploy

Local checks:

```bash
python3 modules/litellm/tokenharbor-usage-test.py
python3 .omp/nix-control-mcp/routes_test.py
```

For production:

```bash
ssh server 'cd ~/nix && git pull --ff-only && make switch'
ssh server 'docker exec litellm sh -c "env | grep -c ^LITELLM_TOKENHARBOR_KEY_"'
ssh server 'grep "pool=\"tokenharbor\"" /var/lib/prometheus-node-textfile-collector/litellm-provider-limits.prom'
```

Key count must equal `tokenharborPoolSize`. Metrics must show
`litellm_pool_fetch_ok{pool="tokenharbor",account="<N>",email="<email>"} 1`.
A lower key count, `email="th-<N>"`, or `fetch_ok 0` means the secret did not
re-encrypt, the container did not restart, or the exporter has not run yet.
