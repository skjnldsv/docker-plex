## A linuxserver plex image that supports AMD transcoding

Easy as it sounds, just see the linuxserver docs: https://docs.linuxserver.io/images/docker-plex/

Use the image `ghcr.io/skjnldsv/docker-plex:nightly`.
Also make sure you pass your amd device like so:

```yml
    devices:
      - /dev/dri:/dev/dri
```

The bundled AMD driver needs kernel 6.11.2 or later on the host. On older kernels, the image falls back to the driver that Plex ships.

### HDR films

When a player cannot show HDR, Plex converts the film to normal colors (SDR). Plex does this on the CPU, which is slow in 4K. On AMD cards, this image lets the GPU do it.

At every container start, a short check sends test colors through the card. If one of them comes out wrong, Plex converts the colors on the CPU as before. The container log shows the result in the lines that start with `[plex-amd]`.

Two optional variables control this:

| Variable | Value | Meaning |
|---|---|---|
| `FIX_TRANSCODING_PLAYBACK` | `auto` (default) | Use the AMD driver of this image |
| | `off` | Leave the driver to Plex. HDR films then run on the CPU too, unless you set `CONVERT_HDR_USING` |
| `CONVERT_HDR_USING` | `gpu` (default) | The GPU scales the picture and converts the colors |
| | `gpu-with-plex-colors` | The GPU scales, Plex converts the colors on the CPU |
| | `plex` | Plex does both on the CPU |

If your player can show HDR, turn on HEVC encoding in the transcoder settings of Plex. HDR then stays in the stream, and no conversion is needed.

### Logs and debugging

The examples use the container name `plex`.

**1. Result of the check.** It is in the container log:

```sh
docker logs plex 2>&1 | grep '\[plex-amd\]'
```

| Message | Meaning |
|---|---|
| `the GPU scales and converts the colors` | Everything works |
| `color check failed, the GPU scales, ...` | The card gave wrong colors or an error. Plex converts the colors on the CPU. The lines before this one show the wrong color or the error |
| `color check timed out, the GPU scales, ...` | The card gave no result within 12 seconds (30 seconds for all cards together). Plex converts the colors on the CPU. Look for errors of the card with `dmesg \| grep amdgpu` on the host |
| `The wrapper of the image is gone, ...` | Plex was updated inside the container. Set `VERSION=docker` and create the container again |
| No line at all | The container sees no AMD card. Check the `devices` entry `/dev/dri` |

**2. Repeat the check** without a restart. A changed variable needs a new container:

```sh
docker exec plex /etc/s6-overlay/s6-rc.d/init-plex-amd/run
```

**3. Who converts the colors right now?** Run this while an HDR film plays:

```sh
docker exec plex sh -c 'tr "\0" "\n" < /proc/$(pgrep -x "Plex Transcoder" | head -n 1)/cmdline | grep -oE "overlay_vaapi|tonemap" | sort -u'
```

`overlay_vaapi` means the GPU, `tonemap` means the CPU. No output means that no colors are converted.

**4. Something is wrong?** Set `CONVERT_HDR_USING=gpu-with-plex-colors` first. If playback still fails, set `FIX_TRANSCODING_PLAYBACK=off` and `CONVERT_HDR_USING=plex`. Then Plex does everything itself. For a bug report, add the lines from step 1, the name of your card, and errors of the card from `dmesg | grep amdgpu` on the host.

**5. For developers:** `tools/hdr-curves.py` explains the filters in `hdr-curves.txt`. If a new Mesa version changes the colors, it can rebuild them.

### Full example
```yml
version: "3.7"

services:
  plex:
    image: ghcr.io/skjnldsv/docker-plex:nightly
    restart: unless-stopped
    container_name: plex

    ports:

      # Default access
      - target: 32400
        published: 32400
        mode: host
 
      # https://support.plex.tv/articles/201543147-what-network-ports-do-i-need-to-allow-through-my-firewall/
      # Plex Home Theater control
      - 8324:8324/tcp

      # GDM discovery
      - 32410:32410/udp
      - 32412:32412/udp
      - 32413:32413/udp
      - 32414:32414/udp

    environment:
      - TZ=Europe/Berlin
      - VERSION=docker

    devices:
      - /dev/dri:/dev/dri
    volumes:
      - /mnt/config:/config
      - /mnt/storage:/storage
```

### Optional WireGuard VPN

Mount a WireGuard config as the `wg0.conf` secret and all outgoing traffic goes through the tunnel, with an IPv4/IPv6 kill switch. Without the secret the container starts as usual.

- The host needs the `wireguard` kernel module (Linux 5.6+) and the container needs `NET_ADMIN`.
- The config needs an IPv4 `Endpoint` (no hostname), an IPv4 `DNS` (or set `VPN_DNS`) and `AllowedIPs = 0.0.0.0/0`. IPv6 entries are dropped.
- `PreUp`/`PostUp`/`PreDown`/`PostDown` hooks are refused.
- Replies from port 32400 to directly connected subnets (reverse proxy, Swarm ingress) bypass the tunnel. Set `VPN_BYPASS_SUBNETS="10.0.1.0/24 ..."` to restrict them, or to an empty string to disable them.
- Set `VPN_REQUIRED=1` to refuse to start without the secret.

```yml
services:
  plex:
    image: ghcr.io/skjnldsv/docker-plex:nightly
    cap_add:
      - NET_ADMIN
    environment:
      - VPN_REQUIRED=1
    secrets:
      - wg0.conf

secrets:
  wg0.conf:
    file: ./wg0.conf
```
