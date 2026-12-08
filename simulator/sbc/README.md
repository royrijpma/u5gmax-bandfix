# U5G-Max nabootsen op een SBC

In deze map staan de bouwstenen om een UniFi U5G-Max na te doen op een Linux-bordje (een Raspberry Pi, een NanoPi, een OpenWrt-router of gewoon een Linux-pc). Het idee: de Cloud Gateway (UCG) denkt dat hij een U5G-Max als failover heeft, maar in werkelijkheid gaat het verkeer via de uplink van de SBC naar buiten, bijvoorbeeld Starlink.

Dit is nog niet compleet. Het deel waarmee de modem zich bij de controller meldt en geadopteerd wordt (het inform-protocol) zit er nog niet in. Dat komt later. Wat er nu ligt is het datapad (de GRE-tunnel met NAT) en een nep-versie van de modemtools waar onze eigen scripts mee praten.

## Hoe de echte modem werkt

De U5G-Max draait OpenWrt 25.12.2 (kernel 5.4, ipq53xx). De controller zet in `/tmp/running.cfg` onder andere `mbb.mode`. Er zijn twee modi.

### Failover (dit bootsen we na)

De modem hangt met zijn LAN-poort (br0) aan het LAN en krijgt via DHCP een adres van de UCG. De UCG bouwt daarna een GRE-tunnel naar dat adres. Alles wat de UCG door die tunnel stuurt, zet de modem met NAT door naar het mobiele netwerk (wwan0).

```
  internet
     |
  [wwan0]  <- op de SBC: UPLINK_IF (bv. Starlink)
  U5G-Max / SBC
  [br0] ---- LAN ---- [UCG]
    \___ gre1 (L3-GRE) ___/
   tun_local_ip      tun_local_ip + 1
```

Wat het script op de modem doet (`activate_mbb_network_inet_interface.sh`, failover-pad):

- Het leest `mbb.gre.tunnel.ip` en `mbb.gre.tunnel.netmask` uit de config. Dat is het eigen tunneladres. De UCG krijgt altijd het volgende adres (laatste getal plus 1).
- `lan_ip` is het DHCP-adres op br0, `gw_ip` de default gateway via br0 (het LAN-adres van de UCG).
- `ip tunnel add gre1 mode gre remote $gw_ip local $lan_ip ttl 255`, dan de link omhoog en het tunneladres erop. Dit is gewone L3-GRE, geen gretap.
- Het carrier-adres komt op wwan0.
- iptables: van buitenaf mag alleen antwoordverkeer naar de modem zelf. Nieuw verkeer van buiten naar het carrier-adres gaat door naar de UCG (DNAT). Verkeer van de UCG naar buiten krijgt het carrier-adres als afzender (SNAT), de rest uit het tunnelsubnet gaat via MASQUERADE. In de FORWARD-keten is alleen tunnelverkeer toegestaan, de policy is DROP.
- MSS-clamping: `MIN_MTU = min(wwan-MTU, 1476)`, en TCP-MSS wordt `MIN_MTU - 40` (IPv6: `- 60`).
- Na het opzetten wordt de conntrack-tabel geleegd. Bij uitschakelen gaat de tunnel weg en worden de regels opgeruimd.

### Primary internet (alleen ter info, niet gebouwd)

Hier zit de modem op de WAN-poort van de UCG en doet hij een soort IP-passthrough. Hij zet het gateway-adres van de provider (uit `uiwwand-ctl get-ip-settings`, `ipv4-gateway`) met prefix op br0, doet SNAT naar het carrier-adres en geeft de UCG via dnsmasq een vaste /30-lease (UCG op .165, modem op .166). Dit bouwen we nu niet na.

## Wat er in deze map staat

| Bestand | Wat het doet |
|---|---|
| `uiwwand-ctl` | Nep-versie van de modemtool. Leest JSON-regels op stdin, geeft per regel één JSON-regel terug. Python 3. |
| `uiconnmon-ctl` | Nep-versie van de verbindingsmonitor (`get-status`). Klein sh-scriptje dat `uiwwand-ctl` aanroept. |
| `failover.sh` | Zet het failover-datapad op de SBC op of ruimt het op: `start`, `stop`, `status`, `restart`, met `--dry-run`. POSIX sh, dus ook geschikt voor de ash-shell van OpenWrt. |
| `failover.env.example` | Voorbeeld van de instellingen voor `failover.sh`. |
| `fixtures/state.json` | Begintoestand voor de nep-tools. Alle waarden zijn verzonnen (ICCID `8931000000000000001`, adressen uit documentatiebereiken). |
| `test.sh` | Tests voor alles hierboven. |

### De nep uiwwand-ctl

Ondersteunde methodes: `get-sim-state`, `get-radio-status`, `get-radio-pref` (met `iccid`), `set-radio-pref` (met `iccid`, `mode`, `lte_band`, `nr5g_sa_band`, `nr5g_nsa_band`), `get-state`, `get-modem-state`, `get-sim-config`, `get-ip-settings`, `get-ipv6-settings` en `network-reattach`. Een onbekende methode of kapotte invoer geeft `{"error":-1}`. De exitcode is altijd 0.

```sh
echo '{"method":"get-radio-pref","params":{"iccid":"8931000000000000001"}}' | ./uiwwand-ctl
./uiwwand-ctl get-radio-status          # methode als argument kan ook
./uiconnmon-ctl get-status
```

De toestand staat in een JSON-bestand. Dat bestand wordt bij de eerste aanroep gemaakt uit de fixture. Instellen gaat met omgevingsvariabelen:

- `U5G_SIM_STATE`: pad van het statebestand (standaard `/var/lib/u5g-sim/state.json`).
- `U5G_SIM_FIXTURE`: fixture om mee te beginnen (standaard `fixtures/state.json` naast het script).
- `SIM_REREG_DELAY`: aantal seconden dat de radio na `set-radio-pref` of `network-reattach` "opnieuw registreert". In die tijd meldt `get-radio-status` geen dekking en geen carriers.
- `SIM_EMPTY=1`: geeft helemaal niets terug, zoals de echte modem doet als hij nog aan het opstarten is.
- `U5G_SIM_UPLINK_IF`: als je dit zet, haalt `get-ip-settings` adres, netmask, gateway en MTU van dat interface in plaats van uit de fixture.

Na `set-radio-pref` volgt `get-radio-pref` meteen de nieuwe instelling, en `get-radio-status` kiest nieuwe carriers (`ca-lte`, `ca-nr`) uit de cellen die in de fixture onder `network` staan, alleen binnen de toegestane bands. Bands die de hardware niet kent (zie `hardware` in de fixture) geven een fout.

Het antwoord op `set-radio-pref` is `{"result":{}}`. Dat is precies waar `band-fix.sh` op controleert (`grep '"result":{}'`); `test.sh` speelt de aanroepen van `band-fix.sh` na tegen de nep, inclusief de controlefunctie die letterlijk uit `band-fix.sh` wordt gehaald.

Afhankelijkheid: Python 3. Op OpenWrt is `python3-light` genoeg (json, fcntl, subprocess). Dat kost een paar MB opslag; op een SBC is dat geen probleem, op een kleine router misschien wel.

### failover.sh

```sh
cp failover.env.example /etc/u5g-sim/failover.env   # en invullen
./failover.sh --dry-run start    # alleen laten zien wat er zou gebeuren
./failover.sh start
./failover.sh status
./failover.sh stop
```

De belangrijkste instellingen (alles staat met uitleg in `failover.env.example`):

- `UPLINK_IF`: de uplink die de rol van wwan0 speelt.
- `LAN_IF`: de LAN-kant naar de UCG. `LAN_IP` en `GW_IP` worden daar automatisch uit gehaald (eerste IPv4-adres en de default route via dat interface), of je vult ze zelf in.
- `TUN_LOCAL_IP` en `TUN_NETMASK`: ons tunneladres. De UCG-kant is altijd dit adres plus 1. Je kunt ook `MBB_CFG` naar een bestand in de stijl van `running.cfg` laten wijzen; dan weigert het script te starten als `mbb.mode` niet `failover` is.
- `UPLINK_IP`: het adres voor DNAT/SNAT. Leeg betekent: het adres dat de uplink al heeft. Het script zet zelf alleen een adres op de uplink als je `UPLINK_IP_ASSIGN=1` zet.
- `UPLINK_MTU`, `GRE_MAX_MTU`: samen bepalen ze `MIN_MTU`.

Wat het anders doet dan de modem, zodat de SBC bruikbaar blijft voor andere dingen:

- Alle regels staan in eigen ketens (`U5G_IN`, `U5G_FWD`, `U5G_PRE`, `U5G_POST`, `U5G_MSS`). `stop` haalt precies die weg, en `start` begint altijd met opruimen, dus twee keer starten kan geen kwaad.
- De modem zet de FORWARD-policy op DROP. Wij zetten een DROP aan het eind van onze eigen keten, en die keten ziet alleen verkeer van en naar de tunnel. Wil je het echt zoals de modem, zet dan `FORWARD_POLICY_DROP=1` (de oude policy komt bij `stop` terug).
- Het script zet ook de MTU van gre1 op `MIN_MTU`. De modem doet dat niet expliciet (de kernel kiest bij een 1500-onderlaag al 1476), maar onder WireGuard is het nodig.
- De oude MTU van de uplink wordt bij `stop` teruggezet.
- Met `UPLINK_INPUT_DROP=0` en `INBOUND_DNAT=0` zet je de twee strengste modemregels uit, bijvoorbeeld als je via de uplink nog op de SBC wilt kunnen inloggen.

We gebruiken iptables, net als de modem. Op een moderne OpenWrt (fw4/nftables) installeer je daarvoor `iptables-nft`; de regels landen dan gewoon in nftables, naast die van fw4.

Benodigde pakketten (onbevestigd, niet op een echte OpenWrt-SBC getest):

- OpenWrt: `ip-full`, `kmod-gre`, `iptables-nft`, `kmod-nft-compat`, `iptables-mod-conntrack-extra` (of vergelijkbaar voor de TCPMSS- en conntrack-matches), `ip6tables-nft` (optioneel), `conntrack` (optioneel), `python3-light` (voor de nep-tools).
- Debian/Raspberry Pi OS: `iproute2`, `iptables`, `conntrack`, `python3`.

## Let op: GRE komt niet door Starlink

GRE is IP-protocol 47, geen TCP of UDP. Starlink zit achter CGNAT, en die laat GRE niet door. Een GRE-tunnel rechtstreeks van de UCG naar een SBC achter Starlink werkt dus niet. Ook als de SBC op hetzelfde LAN staat als de UCG maar je later de verbinding over internet wilt leggen, loop je hiertegen aan.

De oplossing: leg eerst een WireGuard-tunnel (UDP) tussen de UCG-kant en de SBC, en laat de GRE-tunnel daar overheen lopen. In `failover.env` wordt `LAN_IF` dan het WireGuard-interface, en `LAN_IP` en `GW_IP` worden de WireGuard-adressen (meestal met de hand ingevuld, want er is geen default route via wg0). Let op de MTU: WireGuard heeft standaard 1420, GRE haalt daar nog 24 af, dus zet `GRE_MAX_MTU=1396`.

Of de UCG een failover-tunnel accepteert naar een adres dat niet op het LAN zit, weten we nog niet.

## Wat we nog niet weten

- Het hele adoptie/inform-deel: hoe de UCG de modem vindt, adopteert en `running.cfg` pusht. Zonder dat bouwt de UCG geen tunnel naar de SBC. Dit is de volgende stap.
- Hoe de UCG zelf aan zijn kant van de tunnel routeert en wanneer hij overschakelt.
- Het exacte formaat van het antwoord op `set-radio-pref`. We weten alleen dat `band-fix.sh` op `"result":{}` controleert, dus dat geeft de nep terug.
- Hoe de echte `uiwwand-ctl` reageert op onbekende bands, een verkeerde ICCID of een `get-radio-pref` zonder ICCID. De nep geeft dan `{"error":-1}`; dat is een gok.
- Hoe `get-radio-status` eruitziet bij alleen LTE, bij 5G SA of zonder dekking. We hebben alleen een NSA-voorbeeld (LTE plus 5G). De velden `band-class` (`b20` voor LTE), `rat-mode-active` (`NONE` zonder dekking) en `registration-state` (`2` tijdens zoeken) zijn verzonnen.
- Of `uiconnmon-ctl` zijn methode op stdin of als argument verwacht. De nep doet allebei.
- Welke MTU de modem precies op wwan0 zet. Wij lezen "zet de wwan0-MTU" als: wwan0 krijgt `MIN_MTU`. Met `SET_UPLINK_MTU=0` laat het script de uplink met rust.
- Of de modem `-m state` of `-m conntrack` gebruikt en of de MSS-regels alleen op SYN-pakketten werken. Voor het gedrag maakt dat niet uit.

## Testen

```sh
./test.sh             # alles; de netns-test draait alleen als root met werkende 'ip netns'
./test.sh --no-netns  # zonder netwerk-namespaces
```

Wat er getest wordt:

- Syntax: `bash -n`, `sh -n`, Python-compilatie, geldige JSON, en shellcheck als die er is.
- De nep-tools: standaardwaarden, `set-radio-pref` gevolgd door `get-radio-pref` en `get-radio-status`, foutgevallen, de re-registratievertraging, en de volledige aanroepvolgorde van `band-fix.sh`.
- `failover.sh --dry-run`: alle iptables- en ip-regels uit de modem staan erin, in de goede volgorde, met de goede MTU/MSS, ook met invoer uit een `running.cfg`, en foute invoer wordt geweigerd.
- Met netwerk-namespaces (als root): drie namespaces (UCG, SBC, internet) met veth-koppelingen. We controleren dat verkeer van de UCG naar buiten het uplink-adres als afzender krijgt, dat verkeer van buiten naar het uplink-adres bij de UCG uitkomt, dat de hairpin werkt (UCG naar zijn eigen publieke adres), dat twee keer starten niets dubbel doet, en dat `stop` alles weer weghaalt.

Heeft de kernel geen GRE-module (zoals in sommige containers), dan gebruikt de netns-test een veth-paar dat `gre1` heet en `TUN_CREATE=0`. Dan test je de NAT- en forward-regels wel, maar niet de GRE-encapsulatie zelf.
