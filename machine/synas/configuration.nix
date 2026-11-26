{ config, pkgs, lib, modulesPath, ... }:

let
  username = "synas";
in {
  imports = [
    ./hardware-configuration.nix
    ../../modules/mdns.nix
    ../../modules/zsh.nix
    (modulesPath + "/profiles/headless.nix")
    (modulesPath + "/profiles/minimal.nix")
  ];

  disabledModules = [
    (modulesPath + "/profiles/all-hardware.nix")
    (modulesPath + "/profiles/base.nix")
  ];

  # Minimal configuration - disable unnecessary features
  environment.defaultPackages = [];
  xdg.icons.enable = false;
  xdg.mime.enable = false;
  xdg.sounds.enable = false;
  programs.nano.enable = false;

  time.timeZone = "UTC";


  users.users.root = {
    initialPassword = "root";
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG1k9puUXIpTNpb+59tZedKnWRuUs/laEAiLR8nWrA1O jkaisrli@jkaisrli-DESK"
    ];
  };

  # Disable bootloader for rootfs build
  boot.loader.grub.enable = false;

  # Enable serial console on ttyS0 at 115200 baud
  systemd.services."serial-getty@ttyS0" = {
    enable = true;
    wantedBy = [ "getty.target" ];
    serviceConfig.Restart = "always";
  };

  services.udev.extraRules = ''
    # AHCI controller 0000:00:17.0
    KERNEL=="sd*", ENV{ID_PATH}=="pci-0000:00:17.0-ata-1.0", SYMLINK+="bay1%nn"
    KERNEL=="sd*", ENV{ID_PATH}=="pci-0000:00:17.0-ata-2.0", SYMLINK+="bay2%nn"
    KERNEL=="sd*", ENV{ID_PATH}=="pci-0000:00:17.0-ata-3.0", SYMLINK+="bay3%nn"
    KERNEL=="sd*", ENV{ID_PATH}=="pci-0000:00:17.0-ata-4.0", SYMLINK+="bay4%nn"
    # AHCI controller 0000:00:18.0 and 0000:02:00.0 are not exposed
  '';

  boot.kernelParams = [ "console=ttyS0,115200" ];

  # Use custom kernel built with exact .config from ./kernel-custom.nix
  boot.kernelPackages = import ./kernel-custom.nix { inherit pkgs; };

  # Kernel has no module support: aggregateModules fails on an empty list
  nixpkgs.overlays = [
    (final: prev: {
      aggregateModules = _: lib.makeOverridable
        ({ name ? "kernel-modules" }: final.runCommand name { } "mkdir -p $out") { };
      # Same for the initrd: closure of an empty module set still needs $out/lib
      makeModulesClosure = _: final.runCommand "modules-closure-empty" { } "mkdir -p $out/lib";
    })
  ];

  # Disable kernel modules completely
  boot.initrd.enable = true;
  boot.initrd.compressor = "xz";
  boot.initrd.compressorArgs = [ "-9" "--check=crc32" ];
  # Existing (legacy) grub reads /bzImage and /initrd from the FAT32 partition
  # (hd0,1) and boots init=/nix/var/nix/profiles/system/init.
  # Refresh both files on every switch.
  boot.loader.external = {
    enable = true;
    installHook = toString (pkgs.writeShellScript "install-kernel" ''
      set -e
      ${pkgs.util-linux}/bin/mountpoint -q /boot || { echo "/boot (FAT32) not mounted" >&2; exit 1; }
      cp $1/kernel /boot/bzImage.new && mv -f /boot/bzImage.new /boot/bzImage
      cp $1/initrd /boot/initrd.new && mv -f /boot/initrd.new /boot/initrd
      sync
    '');
  };
  boot.postBootCommands = lib.mkForce "";
  boot.initrd.includeDefaultModules = false;
  boot.initrd.availableKernelModules = lib.mkForce [];
  boot.kernelModules = lib.mkForce [];
  boot.extraModulePackages = lib.mkForce [];

  # Don't include firmware
  hardware.enableAllFirmware = false;
  hardware.enableRedistributableFirmware = false;

  networking = {
    hostName = "synas";
    firewall = {
      enable = true;
      allowedTCPPorts = [ 22 2049 ];
    };
  };

  # Exclude documentation and kernel sources to minimize image size
  documentation.enable = false;
  documentation.nixos.enable = false;
  documentation.man.enable = false;
  documentation.info.enable = false;
  documentation.doc.enable = false;

  environment.systemPackages = with pkgs; [
    vim
    wget
    htop
    pciutils
    rsync
    smartmontools
    hdparm
    lm_sensors
    ethtool
  ];

  # Data disk: ext4 on a labeled partition (mkfs.ext4 -L data <dev>).
  # nofail: do not block boot when the disk is missing.
  fileSystems."/srv/data" = {
    device = "/dev/disk/by-label/data";
    fsType = "ext4";
    options = [ "noatime" "nofail" ];
  };

  users.groups.nas = { };

  services.samba = {
    enable = true;
    openFirewall = true;
    settings = {
      global = {
        "server min protocol" = "SMB2";
        security = "user";
        "map to guest" = "never";
      };
      data = {
        path = "/srv/data";
        "read only" = "no";
        "valid users" = "@nas";
        "create mask" = "0660";
        "directory mask" = "0770";
      };
    };
  };
  services.samba-wsdd = {
    enable = true;
    openFirewall = true;
  };

  # NFSv4 only (single TCP port 2049). Adjust the subnet to your LAN.
  services.nfs.server = {
    enable = true;
    exports = ''
      /srv/data 192.168.0.0/24(rw,sync,no_subtree_check,root_squash)
    '';
  };
  services.nfs.settings.nfsd = {
    vers2 = false;
    vers3 = false;
    vers4 = true;
  };

  services.smartd = {
    enable = true;
    autodetect = true;
  };

  # Spin down idle disks after 1 hour (bay1..bay4 from the udev rules above)
  systemd.services.disk-spindown = {
    description = "Set disk standby timeout";
    wantedBy = [ "multi-user.target" "post-resume.target" ];
    after = [ "systemd-udev-settle.service" "post-resume.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      for d in /dev/bay1 /dev/bay2 /dev/bay3 /dev/bay4; do
        [ -e $d ] && ${pkgs.hdparm}/bin/hdparm -S 242 $d || true
      done
    '';
  };

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
    };
  };

  # Define a user account
  users.users.${username} = {
    uid = 1000;
    isNormalUser = true;
    shell = pkgs.zsh;
    extraGroups = [ "wheel" ];
    initialPassword = "synas";
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG1k9puUXIpTNpb+59tZedKnWRuUs/laEAiLR8nWrA1O jkaisrli@jkaisrli-DESK"
    ];
  };

  nix.settings.trusted-users = [ "${username}" ];

  # To make even smaller we can disable nix, this would prevent pulling deps
  # such 66MB of boost
  # nix.enable = false;
  # Disable Nix channels and registry to avoid including nixpkgs source
  nix.channel.enable = false;
  nix.settings.auto-optimise-store = true;
  nix.registry = lib.mkForce {};
  nix.nixPath = lib.mkForce [];

  # Override to not build kernel modules package
  system.modulesTree = lib.mkForce [];

  # Remove system tools that depend on Python/Perl
  system.disableInstallerTools = true;

  # Exclude kernel sources and build artifacts from the image
  system.extraDependencies = [];

  # Don't include kernel modules in the system closure
  system.replaceDependencies.replacements = lib.mkForce [];

  # Build a raw ext4 partition image using make-ext4-fs
  system.build.ext4Image = pkgs.callPackage "${toString modulesPath}/../lib/make-ext4-fs.nix" {
    storePaths = [ config.system.build.toplevel ];
    volumeLabel = "NIXOS_SYNAS";
    populateImageCommands = ''
      # Create init symlink for easy booting
      ln -s ${config.system.build.toplevel}/init ./files/init

      # System profile, referenced by init= on the kernel command line
      mkdir -p ./files/nix/var/nix/profiles
      ln -s ${config.system.build.toplevel} ./files/nix/var/nix/profiles/system-1-link
      ln -s system-1-link ./files/nix/var/nix/profiles/system
    '';
  };

  # Files for the FAT32 boot partition read by grub
  system.build.bootFiles = pkgs.runCommand "synas-boot-files" { } ''
    mkdir -p $out
    cp ${config.system.build.toplevel}/kernel $out/bzImage
    cp ${config.system.build.toplevel}/initrd $out/initrd
  '';

  system.stateVersion = "24.11";
}
