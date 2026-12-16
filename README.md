## A linuxserver plex image that supports AMD transcoding

Easy as it sounds, just see the linuxserver docs: https://docs.linuxserver.io/images/docker-plex/

Use the image `ghcr.io/skjnldsv/docker-plex:nightly`.
Also make sure you pass your amd device like so:

```yml
    devices:
      - /dev/dri:/dev/dri
```

The bundled AMD driver needs kernel 6.11.2 or later on the host. On older kernels, the image falls back to the driver that Plex ships.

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
