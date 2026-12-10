# Certbot DNS-01 Auth-Hook (IONOS / Cloudflare)

`certbot-dns-auth.sh` ist ein `--manual-auth-hook` für certbot. Er legt den TXT-Record
`_acme-challenge.<domain>` beim DNS-Anbieter an, der deine Zone verwaltet. Damit
funktionieren auch Wildcard-Zertifikate (`*.deine-domain.de`), die zwingend die
DNS-Challenge brauchen.

Unterstützte Anbieter:

| `DNS_PROVIDER` | API | Zugangsdaten |
|---|---|---|
| `ionos` (Standard) | IONOS Hosting DNS API | `/root/.secrets/ionos/apikey` |
| `cloudflare` | Cloudflare API v4 | `/root/.secrets/cloudflare/apitoken` |

Ein Cleanup-Hook ist nicht nötig: Vor dem Anlegen löscht das Script alte TXT-Records bis auf
den neuesten. So bleiben bei Domain + Wildcard (zwei Challenges auf denselben Namen) beide
Werte gleichzeitig bestehen.

## 1. Abhängigkeiten

    apt update && apt install -y jq curl certbot

## 2. Zugangsdaten hinterlegen

### IONOS

    mkdir -p /root/.secrets/ionos
    nano /root/.secrets/ionos/apikey      # "publicprefix.secret" aus dem IONOS Developer-Portal
    chmod 600 /root/.secrets/ionos/apikey

### Cloudflare

Im Cloudflare-Dashboard unter *My Profile → API Tokens → Create Token* einen Token mit der
Vorlage **Edit zone DNS** anlegen:

- Berechtigungen: `Zone → Zone → Read` und `Zone → DNS → Edit`
- Zone Resources: nur die betroffenen Zonen (z. B. `peter-webdesign.de`)
- optional: Client IP Address Filtering auf die IP des VPS

Dann:

    mkdir -p /root/.secrets/cloudflare
    nano /root/.secrets/cloudflare/apitoken
    chmod 600 /root/.secrets/cloudflare/apitoken

Token prüfen:

    curl -s -H "Authorization: Bearer $(cat /root/.secrets/cloudflare/apitoken)" \
      https://api.cloudflare.com/client/v4/user/tokens/verify | jq .

## 3. Anbieter wählen

    mkdir -p /etc/certbot-dns
    cp examples/provider.conf /etc/certbot-dns/provider.conf
    nano /etc/certbot-dns/provider.conf   # DNS_PROVIDER=ionos oder DNS_PROVIDER=cloudflare

Ohne Config-Datei wird `ionos` verwendet. Die Umgebungsvariable `DNS_PROVIDER` hat Vorrang vor
der Datei, z. B. für einen einmaligen Test:

    DNS_PROVIDER=cloudflare certbot renew --dry-run

Die Wartezeit nach dem Anlegen des Records ist pro Anbieter voreingestellt (IONOS 120 s,
Cloudflare 30 s) und lässt sich mit `PROPAGATION_SECONDS` überschreiben. Bei Domain + Wildcard
wird nur nach der letzten Challenge gewartet.

## 4. Script installieren

    mkdir -p /etc/letsencrypt/hooks
    cp certbot-dns-auth.sh /etc/letsencrypt/hooks/
    chmod +x /etc/letsencrypt/hooks/certbot-dns-auth.sh

Das Log landet in `/var/log/certbot-dns.log`.

## 5. Zertifikat anfordern

    certbot certonly \
      --manual \
      --preferred-challenges dns \
      --manual-auth-hook /etc/letsencrypt/hooks/certbot-dns-auth.sh \
      -d deine-domain.de \
      -d "*.deine-domain.de"

Certbot merkt sich den Hook in `/etc/letsencrypt/renewal/deine-domain.de.conf`, sodass
`certbot renew` (Cronjob/systemd-Timer) ihn automatisch wieder aufruft.

## 6. Verlängerung testen

    certbot renew --dry-run

## Umstieg von der alten Version (`certbot-ionos-auth.sh`)

Bestehende Renewal-Configs zeigen noch auf `certbot-ionos-auth.sh`. Entweder einen Symlink
anlegen, dann muss an den Renewal-Configs nichts geändert werden:

    cp certbot-dns-auth.sh /etc/letsencrypt/hooks/
    chmod +x /etc/letsencrypt/hooks/certbot-dns-auth.sh
    ln -sf certbot-dns-auth.sh /etc/letsencrypt/hooks/certbot-ionos-auth.sh

oder den Pfad in den Renewal-Configs umstellen:

    sed -i 's#hooks/certbot-ionos-auth.sh#hooks/certbot-dns-auth.sh#' /etc/letsencrypt/renewal/*.conf

## Wechsel der Nameserver von IONOS zu Cloudflare

Let's Encrypt fragt immer die Nameserver ab, die gerade für die Domain eingetragen sind. Der
Hook muss deshalb beim Anbieter schreiben, der die Zone aktuell ausliefert.

1. Zone bei Cloudflare anlegen und alle Records prüfen (vor allem MX, SPF, DKIM, DMARC,
   autodiscover und eventuelle CAA-Records – CAA muss `letsencrypt.org` erlauben).
2. API-Token anlegen und hinterlegen (Abschnitt 2), Token prüfen.
3. Nameserver bei IONOS auf die von Cloudflare umstellen.
4. Sobald Cloudflare die Zone als **Active** meldet: `DNS_PROVIDER=cloudflare` in
   `/etc/certbot-dns/provider.conf` setzen.
5. `certbot renew --dry-run` ausführen und `/var/log/certbot-dns.log` prüfen.

`_acme-challenge`-Records sind TXT-Records und werden von Cloudflare nie geproxied – der
orangene Proxy-Status der übrigen Records stört die Challenge nicht.
