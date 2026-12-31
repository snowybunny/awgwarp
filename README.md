[![Status](https://img.shields.io/badge/status-alpha-orange)](https://github.com/snowybunny/awgwarp)
[![Version](https://img.shields.io/badge/version-0.2-blue)](https://github.com/snowybunny/awgwarp)
[![Platform](https://img.shields.io/badge/platform-Linux-lightgrey)](https://github.com/snowybunny/awgwarp)
[![Ubuntu](https://img.shields.io/badge/Ubuntu-20.04%20%7C%2022.04%20%7C%2024.04-E95420?logo=ubuntu&logoColor=white)](https://ubuntu.com/)
[![Debian](https://img.shields.io/badge/Debian-11%20%7C%2012%20%7C%2013-A81D33?logo=debian&logoColor=white)](https://www.debian.org/)
[![Bash](https://img.shields.io/badge/Bash-script-4EAA25?logo=gnubash&logoColor=white)](https://www.gnu.org/software/bash/)

# AWGWARP Manager v0.2

A cascading VPN based on Cloudflare WARP via AmneziaWG.

**Scheme:** `Client ← VPS ← AWG ← WARP`

**Root** privileges are required for full functionality.

## Multilanguage README:
[![English](https://img.shields.io/badge/lang-EN-FF7139)](README.md)
[![Русский](https://img.shields.io/badge/lang-RU-555555)](README_ru.md)

---

## Killer features

1. Ability to connect to **WARP+**
2. Two different connections on a single server
3. Replace the endpoint with any other, including IPv6 (via socat in the “soultransfer” branch)
4. Endpoint replacement combined with NAT64 makes **“soultransfer”** possible
5. Keeps working reliably after a reboot (persistence)

---

## Quick start

### Installation

v0.2 (soultransfer is separate)
```bash
curl -fsSL https://raw.githubusercontent.com/snowybunny/awgwarp/main/new_script.sh -o /tmp/awgwarp-install.sh && bash /tmp/awgwarp-install.sh
```

v0.1
```bash
curl -fsSL https://raw.githubusercontent.com/snowybunny/awgwarp/main/script.sh -o /tmp/awgwarp-install.sh && bash /tmp/awgwarp-install.sh
```

### Run

```bash
awgwarp
```

---

## Supported systems

| OS | Version | Support |
|---|---|---|
| Ubuntu | 20.04 | ✅ |
| Ubuntu | 22.04 | ✅ |
| Ubuntu | 24.04 | ✅ |
| Debian | 11 | ✅ |
| Debian | 12 | ✅ |
| Debian | 13 | ✅ |
