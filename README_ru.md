[![Status](https://img.shields.io/badge/status-alpha-orange)](https://github.com/snowybunny/awgwarp)
[![Version](https://img.shields.io/badge/version-0.2-blue)](https://github.com/snowybunny/awgwarp)
[![Platform](https://img.shields.io/badge/platform-Linux-lightgrey)](https://github.com/snowybunny/awgwarp)
[![Ubuntu](https://img.shields.io/badge/Ubuntu-20.04%20%7C%2022.04%20%7C%2024.04-E95420?logo=ubuntu&logoColor=white)](https://ubuntu.com/)
[![Debian](https://img.shields.io/badge/Debian-11%20%7C%2012%20%7C%2013-A81D33?logo=debian&logoColor=white)](https://www.debian.org/)
[![Bash](https://img.shields.io/badge/Bash-script-4EAA25?logo=gnubash&logoColor=white)](https://www.gnu.org/software/bash/)

# AWGWARP Manager v0.2

Каскадный VPN на основе Cloudflare WARP через AmneziaWG.

**Схема:** `Client ← VPS ← AWG ← WARP`

Для полноценной работы требуются права **root**.

## Multilanguage README:
[![English](https://img.shields.io/badge/lang-EN-555555)](README.md)
[![Русский](https://img.shields.io/badge/lang-RU-FF7139)](README_ru.md)

---

## Киллер-фичи

1. Возможность подключиться к **WARP+**
2. Два разных подключения на одном сервере
3. Замена endpoint на любой, в том числе IPv6 (через socat в ветке «soultransfer»)
4. На основе замены endpoint с NAT64 можно сделать **«soultransfer»**
5. Безотказная работа после перезагрузки машины (персистентность)

---

## Быстрая настройка

### Установка

v0.2 (soultransfer отдельно)
```bash
curl -fsSL https://raw.githubusercontent.com/snowybunny/awgwarp/main/new_script.sh -o /tmp/awgwarp-install.sh && bash /tmp/awgwarp-install.sh
```

v0.1
```bash
curl -fsSL https://raw.githubusercontent.com/snowybunny/awgwarp/main/script.sh -o /tmp/awgwarp-install.sh && bash /tmp/awgwarp-install.sh
```

### Запуск

```bash
awgwarp
```

---

## Поддерживаемые системы

| ОС | Версия | Поддержка |
|---|---|---|
| Ubuntu | 20.04 | ✅ |
| Ubuntu | 22.04 | ✅ |
| Ubuntu | 24.04 | ✅ |
| Debian | 11 | ✅ |
| Debian | 12 | ✅ |
| Debian | 13 | ✅ |
