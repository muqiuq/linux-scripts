# linux-scripts

My personal collection of Linux automation scripts.

These are scripts I use to automate setup and maintenance tasks on my own
machines. They are shared as-is in case they're useful to others.

## Contents

- `networking/install-ipset-blacklist-debian13.sh` — installs and configures an
  ipset-based IP blacklist on Debian 13.
- `debian/install-guacamole.sh` — installs Apache Guacamole (guacd + web app +
  PostgreSQL) under `/opt/guacamole` with Docker Compose on Debian 13. Installs
  Docker if needed, replaces the stock `guacadmin` password before the web app
  is ever reachable, and writes the credentials and a log next to the script.
  Safe to re-run.
- `debian/fix-docker-boot-dns.sh` — fixes Docker containers that come up after
  a reboot with no outside DNS, because Docker started them before the DHCP
  lease wrote a nameserver into `/etc/resolv.conf`. Audits by default; with
  `--apply` it switches the primary interface from `allow-hotplug` to `auto`
  and makes `docker.service` wait for a nameserver. Backs up every file it
  changes and writes a `revert.sh`.
- `debian/upgrade-debian-11-to-12.sh` — upgrades Debian 11 (bullseye) to
  Debian 12 (bookworm) following chapter 4 of the Debian 12 release notes.
  Audits by default; with `--apply` it runs inside tmux, records the session,
  backs up `/etc` and the package state, switches the APT sources, downloads
  everything first, then does the minimal and the full upgrade. Re-run it after
  a failure and it continues where it stopped.
- `tools/upload-and-login.sh` — runs on your workstation: copies a script to a
  host over SSH and opens a shell there so you can run it by hand
  (`./tools/upload-and-login.sh root@hostname debian/fix-docker-boot-dns.sh`).
  Uses one SSH connection, so a password is asked for only once.

## No warranty

These scripts are provided **as-is**, with **no warranty** of any kind. Use them
at your own risk. Always review a script before running it, especially anything
that requires root privileges or modifies system configuration.

## License

Released under the [MIT License](LICENSE).
