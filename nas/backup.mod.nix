/*
  NAS BorgBackup, monthly integrity check, drive spindown, and failure email alerts.

  Imperative secrets (owned by root, chmod 600):
    - /var/lib/secrets/borg-passphrase : Borg repository passphrase (single line)
    - /var/lib/secrets/msmtp-password  : Gmail App Password for alert emails (ending with a newline)

  Individual services and shares declare what to back up in their own .mod.nix files
  by adding paths to `services.borgbackup.jobs.nas.paths`.

  Useful commands:
    - Manual backup:     sudo systemctl start borgbackup-job-nas
    - Inspect archives:  sudo mount /mnt/backup && sudo borg-job-nas list
    - Spin down after:   sudo systemctl start backup-drive-spindown
    - View logs:         journalctl -u borgbackup-job-nas -u borg-check -u backup-drive-spindown
    - Test alert email:  sudo systemctl start notify-failure@borgbackup-job-nas.service
*/
{
  insomniac.modules = [
    (
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        conf = import ./conf.nix;
        borgRepoName = "bokuborgbackup2";
        borgRepo = "${conf.backupMountPoint}/${borgRepoName}";
        borgPassphraseFile = "/var/lib/secrets/borg-passphrase";
        msmtpPasswordFile = "/var/lib/secrets/msmtp-password";
      in
      {
        fileSystems.${conf.backupMountPoint} = {
          device = conf.backupDevice;
          fsType = "ext4";
          options = [
            "nofail"
            "noauto"
          ];
        };

        # Alert if mounting the backup drive itself fails (e.g. disconnected or failing disk)
        systemd.units."mnt-backup.mount" = {
          overrideStrategy = "asDropin";
          text = ''
            [Unit]
            OnFailure=notify-failure@%n.service
          '';
        };

        services.borgbackup.jobs.nas = {
          repo = borgRepo;
          removableDevice = true;
          doInit = false;

          encryption = {
            mode = "repokey";
            passCommand = "${pkgs.coreutils}/bin/cat ${borgPassphraseFile}";
          };

          compression = "auto,zstd,3";
          # Vaultwarden dumps at 23:00 and PostgreSQL dumps at 23:30
          startAt = "*-*-* 00:15:00";
          persistentTimer = true;
          # Don't abort the entire backup (and skip prune/compact) on transient warnings like a file changing mid-read
          failOnWarnings = false;

          # Keep 14 daily, 4 weekly, 6 monthly, and 2 yearly snapshots across all archives
          # in this repo (prefix = null includes older archives created before this migration).
          prune = {
            prefix = null;
            keep = {
              within = "1d";
              daily = 14;
              weekly = 4;
              monthly = 6;
              yearly = 2;
            };
          };

          extraCreateArgs = [
            "--stats"
            "--exclude-caches"
          ];

          extraPruneArgs = [
            "--stats"
            "--list"
          ];

          # Skip temporary / previous dump files from services.postgresqlBackup
          exclude = [
            "*.in-progress.sql*"
            "*.prev.sql*"
          ];

          preHook = ''
            if [ ! -r ${lib.escapeShellArg borgPassphraseFile} ]; then
              echo "ERROR: Borg passphrase file ${borgPassphraseFile} not found or unreadable!" >&2
              exit 1
            fi
            if ! ${pkgs.util-linux}/bin/mountpoint -q ${lib.escapeShellArg conf.nasMountPoint}; then
              echo "ERROR: ${conf.nasMountPoint} is not mounted!" >&2
              exit 1
            fi
            if ! ${pkgs.util-linux}/bin/mountpoint -q ${lib.escapeShellArg conf.backupMountPoint}; then
              echo "ERROR: ${conf.backupMountPoint} is not mounted!" >&2
              exit 1
            fi
          '';
        };

        systemd.services."borgbackup-job-nas" = {
          after = [
            "backup-vaultwarden.service"
            "postgresqlBackup.service"
          ];
          unitConfig.RequiresMountsFor = [ conf.nasMountPoint ];
          onSuccess = [ "backup-drive-spindown.service" ];
          onFailure = [
            "backup-drive-spindown.service"
            "notify-failure@%n.service"
          ];
        };

        # Runs in the host mount namespace after backup/check finishes (whether it succeeded or failed)
        systemd.services."backup-drive-spindown" = {
          description = "Unmount and spin down backup drive";
          serviceConfig = {
            Type = "oneshot";
            User = "root";
          };
          script = ''
            set -euo pipefail
            for unit in borgbackup-job-nas.service borg-check.service; do
              state=$(${pkgs.systemd}/bin/systemctl is-active "$unit" || true)
              if [ "$state" = "active" ] || [ "$state" = "activating" ]; then
                echo "$unit is $state; skipping unmount and spindown."
                exit 0
              fi
            done

            if ${pkgs.util-linux}/bin/mountpoint -q ${lib.escapeShellArg conf.backupMountPoint}; then
              echo "Unmounting ${conf.backupMountPoint}"
              ${pkgs.systemd}/bin/systemctl stop mnt-backup.mount
            fi

            ${pkgs.coreutils}/bin/sleep 2
            echo "Putting backup disk ${conf.backupDisk} into standby"
            ${pkgs.hdparm}/bin/hdparm -y ${lib.escapeShellArg conf.backupDisk}
          '';
        };

        # Monthly full integrity verification (detects silent bitrot or repo corruption)
        systemd.services."borg-check" = {
          description = "Monthly BorgBackup integrity check";
          after = [
            "borgbackup-job-nas.service"
            "backup-drive-spindown.service"
          ];
          unitConfig.RequiresMountsFor = [ borgRepo ];
          onSuccess = [ "backup-drive-spindown.service" ];
          onFailure = [
            "backup-drive-spindown.service"
            "notify-failure@%n.service"
          ];
          environment = {
            BORG_REPO = borgRepo;
            BORG_PASSCOMMAND = "${pkgs.coreutils}/bin/cat ${borgPassphraseFile}";
          };
          serviceConfig = {
            Type = "oneshot";
            User = "root";
            CPUSchedulingPolicy = "idle";
            IOSchedulingClass = "idle";
            ProtectSystem = "strict";
            ReadWritePaths = [
              "/root/.config/borg"
              "/root/.cache/borg"
              borgRepo
            ];
          };
          script = ''
            set -euo pipefail
            if ! ${pkgs.util-linux}/bin/mountpoint -q ${lib.escapeShellArg conf.backupMountPoint}; then
              echo "ERROR: ${conf.backupMountPoint} is not mounted!" >&2
              exit 1
            fi
            ${config.services.borgbackup.package}/bin/borg check --verify-data --info
          '';
        };

        systemd.timers."borg-check" = {
          description = "Monthly BorgBackup integrity check timer";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-01 03:00:00";
            Persistent = true;
          };
        };

        # Outgoing SMTP (Gmail) for failure alerts
        programs.msmtp = {
          enable = true;
          setSendmail = true;
          defaults = {
            port = 587;
            tls = true;
            tls_starttls = true;
            tls_trust_file = "/etc/ssl/certs/ca-certificates.crt";
          };
          accounts.default = {
            host = "smtp.gmail.com";
            auth = true;
            user = conf.alertEmail;
            from = conf.alertEmail;
            passwordeval = "${pkgs.coreutils}/bin/cat ${msmtpPasswordFile}";
          };
        };

        systemd.services."notify-failure@" = {
          description = "Send failure notification email for %i";
          serviceConfig = {
            Type = "oneshot";
            User = "root";
          };
          scriptArgs = "%i";
          script = ''
            unit="$1"
            host="$(${pkgs.coreutils}/bin/uname -n)"
            {
              echo "To: ${conf.alertEmail}"
              echo "From: ${conf.alertEmail}"
              echo "Subject: [NAS Backup Failure] $unit failed on $host"
              echo "Content-Type: text/plain; charset=UTF-8"
              echo ""
              echo "Systemd unit $unit failed on $host at $(${pkgs.coreutils}/bin/date -Iseconds)."
              echo ""
              echo "--- Unit status ---"
              ${pkgs.systemd}/bin/systemctl status --no-pager --full "$unit" || true
              echo ""
              echo "--- Recent logs ---"
              ${pkgs.systemd}/bin/journalctl -u "$unit" -n 50 --no-pager || true
            } | ${pkgs.msmtp}/bin/msmtp ${lib.escapeShellArg conf.alertEmail}
          '';
        };
      }
    )
  ];
}
