# Run from the repository root:
# nix eval --impure --json --expr 'let f = builtins.getFlake ("path:" + toString ./.); in import ./tests/tycho.nix { host = f.nixosConfigurations.tycho; installer = f.nixosConfigurations.tycho-installer; }'
{ host, installer }:
let
  bootstrap = host.config;
  documents = bootstrap.fileSystems."/mnt/nas1/docs";
  live = installer.config;
in
assert bootstrap.networking.hostName == "tycho";
assert bootstrap.nixpkgs.hostPlatform.system == "x86_64-linux";
assert bootstrap.services.tailscale.enable;
assert bootstrap.services.rex.loginServer.enable;
assert !bootstrap.services.rex.enable;
assert !bootstrap.services.rex.loginServer.allowAnonymous;
assert builtins.attrNames bootstrap.services.rex.loginServer.accounts == [ "ncwade" ];
assert
  bootstrap.services.rex.loginServer.accounts.ncwade.principals == [ "tailscale:ncwade@github" ];
assert bootstrap.services.rex.loginServer.tailscaleServe.enable;
assert bootstrap.services.rex.loginServer.tailscaleServe.httpsPort == 7297;
assert bootstrap.services.rex.loginServer.extraListen == [ ];
assert !bootstrap.services.audiobookshelf.enable;
assert !(bootstrap.fileSystems ? "/srv/books");
assert bootstrap.personal.bookorbit.enable;
assert bootstrap.users.users.bookorbit.uid == 2000;
assert bootstrap.users.groups.bookorbit.gid == 2000;
assert bootstrap.services.tsidp.enable;
assert bootstrap.services.tsidp.settings.hostName == "idp";
assert !bootstrap.services.tsidp.settings.enableFunnel;
assert !bootstrap.services.tsidp.settings.enableSts;
assert bootstrap.virtualisation.oci-containers.containers.bookorbit.environment.HOST == "127.0.0.1";
assert bootstrap.virtualisation.oci-containers.containers.bookorbit.environment.OIDC_ALLOW_LOCAL_ISSUERS == "true";
assert bootstrap.virtualisation.oci-containers.containers.bookorbit.ports == [];
assert builtins.elem "--dns=100.100.100.100" bootstrap.virtualisation.oci-containers.containers.bookorbit.extraOptions;
assert bootstrap.virtualisation.oci-containers.containers.bookorbit-db.ports == [];
assert bootstrap.systemd.timers.bookorbit-backup.timerConfig.OnCalendar == "*-*-* 02:00:00 America/Chicago";
assert builtins.elem "bookorbit-secrets.service" bootstrap.systemd.services.podman-bookorbit.requires;
assert documents.device == "//192.168.3.63/docs";
assert documents.fsType == "cifs";
assert bootstrap.boot.supportedFilesystems.cifs;
assert builtins.elem host.pkgs.cifs-utils bootstrap.system.fsPackages;
assert builtins.all (option: builtins.elem option documents.options) [
  "credentials=/var/lib/samba/credentials/nas1-docs"
  "vers=3.1.1"
  "uid=ncwade"
  "gid=users"
  "forceuid"
  "forcegid"
  "file_mode=0600"
  "dir_mode=0700"
  "nosuid"
  "nodev"
  "noexec"
  "_netdev"
  "nofail"
  "x-systemd.automount"
  "x-systemd.mount-timeout=30s"
];
assert bootstrap.networking.firewall.allowedTCPPorts == [ 22 ];
assert bootstrap.networking.firewall.interfaces.tailscale0.allowedTCPPorts == [ 22 ];
assert bootstrap.hardware.graphics.enable;
assert bootstrap.powerManagement.cpuFreqGovernor == "performance";
assert builtins.elem "w /sys/firmware/acpi/platform_profile - - - - performance" bootstrap.systemd.tmpfiles.rules;
assert bootstrap.boot.kernel.sysctl."vm.swappiness" == 10;
assert bootstrap.boot.kernel.sysctl."vm.vfs_cache_pressure" == 50;
assert bootstrap.boot.kernel.sysctl."vm.compaction_proactiveness" == 0;
assert builtins.all (param: builtins.elem param bootstrap.boot.kernelParams) [
  "amd_iommu=off"
  "amdgpu.gttsize=45056"
  "ttm.pages_limit=11534336"
  "ttm.page_pool_size=11534336"
];
assert bootstrap.personal.llm.enable;
assert bootstrap.services.llama-cpp.enable;
assert !bootstrap.services.llama-cpp.openFirewall;
assert host.pkgs.lib.versionAtLeast bootstrap.services.llama-cpp.package.version "1.2.0";
assert bootstrap.services.llama-cpp.settings.host == "127.0.0.1";
assert bootstrap.services.llama-cpp.settings.port == 8080;
assert bootstrap.services.llama-cpp.settings.models-preset == "/etc/llama-cpp/models-preset.ini";
assert bootstrap.services.llama-cpp.settings.models-max == 1;
assert bootstrap.services.llama-cpp.settings.models-autoload == true;
assert bootstrap.services.llama-cpp.settings.no-ui == true;
assert !(bootstrap.services.llama-cpp.settings ? model);
assert !(bootstrap.services.llama-cpp.settings ? ctx-size);
assert
  let
    presetText = bootstrap.environment.etc."llama-cpp/models-preset.ini".text;
  in
  builtins.all (line: host.pkgs.lib.hasInfix line presetText) [
    "device = ROCm0"
    "fit = off"
    "batch-size = 2048"
    "ubatch-size = 1024"
    "threads = 8"
    "cache-ram = 8192"
    "kv-unified = true"
    "cache-type-k = q8_0"
    "cache-type-v = q8_0"
    "mmproj = /var/lib/llama-cpp/models/mmproj-F16.gguf"
    "spec-type = draft-dflash2"
    "spec-draft-model = /var/lib/llama-cpp/models/Inkling-2-Mini-DFlash2-Draft-Q8_0.gguf"
    "spec-draft-n-max = 7"
    "spec-draft-n-min = 0"
    "spec-draft-p-min = 0.0"
    "spec-draft-sampling = probabilistic"
    "stop-timeout = 15"
    "[inkling-2-mini]"
    "model = /var/lib/llama-cpp/models/Inkling-2-Mini-UD-Q8_K_XL.gguf"
    "ctx-size = 262144"
    "load-on-startup = true"
    "[inkling-2-mini-wargaming]"
    "model = /var/lib/llama-cpp/models/Inkling-2-Mini-Phase2-V3-A2-SFT-Q4_K_M-UD.gguf"
    "ctx-size = 65536"
    "load-on-startup = false"
  ];
assert bootstrap.systemd.services.llama-cpp.serviceConfig.PrivateUsers == false;
assert builtins.elem "render" bootstrap.systemd.services.llama-cpp.serviceConfig.SupplementaryGroups;
assert bootstrap.systemd.services.llama-cpp.serviceConfig.LimitMEMLOCK == "infinity";
assert bootstrap.systemd.services.llama-cpp.serviceConfig.MemorySwapMax == 0;
assert bootstrap.systemd.services.llama-cpp.serviceConfig.Nice == -5;
assert bootstrap.systemd.services.llama-cpp.serviceConfig.IOSchedulingClass == "best-effort";
assert bootstrap.systemd.services.llama-cpp.serviceConfig.IOSchedulingPriority == 2;
assert bootstrap.systemd.services.llama-cpp.environment.ROCBLAS_USE_HIPBLASLT == "1";
assert
  bootstrap.systemd.services.llama-cpp.unitConfig.ConditionPathExists == [
    "/var/lib/llama-cpp/models/Inkling-2-Mini-UD-Q8_K_XL.gguf"
    "/var/lib/llama-cpp/models/mmproj-F16.gguf"
    "/var/lib/llama-cpp/models/Inkling-2-Mini-DFlash2-Draft-Q8_0.gguf"
  ];
assert bootstrap.personal.gaming.enable;
assert bootstrap.programs.steam.enable;
assert !bootstrap.programs.steam.remotePlay.openFirewall;
assert !bootstrap.programs.steam.dedicatedServer.openFirewall;
assert !bootstrap.programs.steam.localNetworkGameTransfers.openFirewall;
assert bootstrap.hardware.graphics.enable32Bit;
assert bootstrap.personal.nzb.enable;
assert bootstrap.services.nzbget.enable;
assert bootstrap.services.nzbget.user == "nzbget";
assert bootstrap.services.nzbget.group == "bookorbit";
assert bootstrap.services.nzbget.settings.ControlIP == "127.0.0.1";
assert bootstrap.services.nzbget.settings.ControlPort == 6789;
assert bootstrap.services.nzbget.settings.ControlUsername == "";
assert bootstrap.services.nzbget.settings.ControlPassword == "";
assert bootstrap.services.nzbget.settings.MainDir == "/srv/books/.nzb-downloads";
assert bootstrap.services.nzbget.settings.DestDir == "/srv/books/.nzb-downloads/complete";
assert bootstrap.services.nzbget.settings.UMask == "0002";
assert bootstrap.services.prowlarr.enable;
assert !bootstrap.services.prowlarr.openFirewall;
assert bootstrap.services.prowlarr.settings.server.bindaddress == "127.0.0.1";
assert bootstrap.services.prowlarr.settings.server.port == 9696;
assert bootstrap.services.prowlarr.settings.auth.method == "External";
assert bootstrap.services.prowlarr.settings.auth.required == "DisabledForLocalAddresses";
assert bootstrap.systemd.services ? nzb-oidc-register;
assert bootstrap.systemd.services ? nzb-oauth2-proxy-nzbget;
assert bootstrap.systemd.services ? nzb-oauth2-proxy-prowlarr;
assert builtins.elem "nzb-oidc-register.service" bootstrap.systemd.services.podman-bindery.requires;
assert builtins.elem "nzb-oidc-register.service" bootstrap.systemd.services.nzb-oauth2-proxy-nzbget.requires;
assert builtins.elem "nzb-oidc-register.service" bootstrap.systemd.services.nzb-oauth2-proxy-prowlarr.requires;
assert bootstrap.virtualisation.oci-containers.containers.bindery.user == "2000:2000";
assert bootstrap.virtualisation.oci-containers.containers.bindery.ports == [];
assert bootstrap.virtualisation.oci-containers.containers.bindery.environmentFiles == [ "/var/lib/nzb-oidc/bindery.env" ];
assert host.pkgs.lib.hasInfix "@sha256:" bootstrap.virtualisation.oci-containers.containers.bindery.image;
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_PORT == "8787";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_LIBRARY_DIR == "/books/ebooks";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_AUDIOBOOK_DIR == "/books/audiobooks";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_DOWNLOAD_DIR == "/books/.nzb-downloads/complete";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_DOWNLOAD_PATH_REMAP == "/srv/books/.nzb-downloads/complete:/books/.nzb-downloads/complete";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_TRUSTED_PROXY == "127.0.0.1/32,::1/128";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_OIDC_REDIRECT_BASE_URL == "https://bindery.tailf3d82.ts.net";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_LOCAL_AUTH_ENABLED == "false";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_OIDC_ADMIN_GROUP == "home-monitoring-admin";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_OIDC_TAILSCALE_ISSUER == "https://idp.tailf3d82.ts.net";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_ALLOW_LAN_OIDC == "true";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_DOWNLOAD_ALLOW_LOOPBACK == "true";
assert bootstrap.virtualisation.oci-containers.containers.bindery.environment.BINDERY_COOKIE_SECURE == "always";
assert builtins.all (v: builtins.elem v bootstrap.virtualisation.oci-containers.containers.bindery.volumes) [
  "/var/lib/bindery:/config"
  "/srv/books:/books"
];
assert builtins.all (o: builtins.elem o bootstrap.virtualisation.oci-containers.containers.bindery.extraOptions) [
  "--dns=100.100.100.100"
  "--read-only"
  "--cap-drop=ALL"
];
assert bootstrap.personal.bambuLan.enable;
assert bootstrap.personal.bambuLan.serviceName == "bambu-lan";
assert bootstrap.personal.bambuLan.port == 8088;
assert bootstrap.personal.bambuLan.redirectPort == 8089;
assert bootstrap.users.users.bambu-lan.isSystemUser;
assert bootstrap.users.users.bambu-lan.group == "bambu-lan";
assert bootstrap.systemd.services ? bambu-lan;
assert bootstrap.systemd.services.bambu-lan.serviceConfig.User == "bambu-lan";
assert bootstrap.systemd.services.bambu-lan.serviceConfig.Group == "bambu-lan";
assert bootstrap.systemd.services.bambu-lan.environment.BAMBU_LAN_CONFIG_DIR == "/var/lib/bambu-lan";
assert bootstrap.systemd.services.bambu-lan.environment.BAMBU_LAN_DATA_DIR == "/var/lib/bambu-lan/data";
assert bootstrap.systemd.services.bambu-lan.unitConfig.ConditionPathExists == [ "/var/lib/bambu-lan/config.toml" ];
assert host.pkgs.lib.hasInfix "--bind 127.0.0.1 --port 8088" bootstrap.systemd.services.bambu-lan.serviceConfig.ExecStart;
assert !bootstrap.services.openssh.settings.PasswordAuthentication;
assert !bootstrap.services.openssh.settings.KbdInteractiveAuthentication;
assert bootstrap.services.openssh.settings.PermitRootLogin == "no";
assert bootstrap.services.openssh.settings.AllowUsers == [ "ncwade" ];
assert builtins.length bootstrap.users.users.ncwade.openssh.authorizedKeys.keyFiles == 1;
assert bootstrap.services.avahi.enable;
assert bootstrap.services.avahi.settings.publish.publish-addresses;
assert live.services.openssh.enable;
assert live.services.openssh.openFirewall;
assert !live.services.openssh.settings.PasswordAuthentication;
assert !live.services.openssh.settings.KbdInteractiveAuthentication;
assert live.services.openssh.settings.PermitRootLogin == "no";
assert live.services.openssh.settings.AllowUsers == [ "nixos" ];
assert
  builtins.map builtins.readFile live.users.users.nixos.openssh.authorizedKeys.keyFiles
  == builtins.map builtins.readFile bootstrap.users.users.ncwade.openssh.authorizedKeys.keyFiles;
assert live.services.avahi.settings.publish.publish-addresses;
assert builtins.elem "network-online.target" live.systemd.services.avahi-daemon.after;
assert builtins.elem "resolvconf.service" live.systemd.services.avahi-daemon.after;
assert builtins.elem "network-online.target" bootstrap.systemd.services.avahi-daemon.after;
assert !(builtins.match ".*sudo .*install-tycho.*" live.programs.bash.interactiveShellInit != null);
{
  # Force complete system evaluation, including NixOS assertions.
  bootstrap = bootstrap.system.build.toplevel.drvPath;
}
