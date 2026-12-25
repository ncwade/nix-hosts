{ lib, username, ... }:
let
  posixSshAgent = ''
    case "''${SSH_AUTH_SOCK:-}" in
      ""|*/2BUA8C4S2C.com.1password/t/agent.sock)
        _sungrave_launchd_sock="$(/bin/launchctl getenv SSH_AUTH_SOCK 2>/dev/null || true)"
        if [ -n "$_sungrave_launchd_sock" ] && [ -S "$_sungrave_launchd_sock" ]; then
          export SSH_AUTH_SOCK="$_sungrave_launchd_sock"
        fi
        unset _sungrave_launchd_sock
        ;;
    esac
  '';
in
{
  imports = [
    ../../modules/darwin/tailnet-services
    ../../modules/darwin/apple-pim
    ../../modules/darwin/signal-mcp
    ../../modules/darwin/antigravity-remote
  ];

  power.sleep.computer = "never";
  power.restartAfterPowerFailure = true;
  power.restartAfterFreeze = true;
  system.defaults.loginwindow.autoLoginUser = "ncwade";

  # Use macOS launchd's ssh-agent (loaded on demand via `op_signin` + `op_ssh_add`)
  # instead of the 1Password desktop app's agent/signer on headless Sungrave.
  programs.zsh.interactiveShellInit = lib.mkAfter posixSshAgent;
  programs.bash.interactiveShellInit = lib.mkAfter posixSshAgent;

  home-manager.users.${username} = {
    programs.git.settings = {
      gpg.ssh.program = lib.mkForce "/usr/bin/ssh-keygen";
      core.sshCommand = lib.mkForce "ssh -o PubkeyAcceptedAlgorithms=+ssh-ed25519 -o IdentityAgent=SSH_AUTH_SOCK";
    };

    # Sourced by nix-dotfiles' config.fish after its 1Password agent.sock check,
    # while preserving forwarded SSH_AUTH_SOCK sockets (e.g. `ssh -A`).
    home.file.".local/configs/fish/sungrave-ssh-agent.fish".text = ''
      # Managed by nix-hosts (hosts/sungrave).
      if not set -q SSH_AUTH_SOCK; or test -z "$SSH_AUTH_SOCK"; or string match -q '*/2BUA8C4S2C.com.1password/t/agent.sock' -- "$SSH_AUTH_SOCK"
          set -l launchd_sock (/bin/launchctl getenv SSH_AUTH_SOCK 2>/dev/null)
          if test -n "$launchd_sock"; and test -S "$launchd_sock"
              set -gx SSH_AUTH_SOCK "$launchd_sock"
          end
      end
    '';
  };

  launchd.user.agents.mail-app = {
    command = "/usr/bin/open -g -j -a /System/Applications/Mail.app";
    serviceConfig = {
      RunAtLoad = true;
    };
  };

  personal.tailnetServices = {
    enable = true;
    hostName = "sungrave-services";
    tag = "tag:sungrave-services";
  };

  personal.applePim = {
    enable = true;
    port = 8788;
    serviceName = "pim";
    tailnetDomain = "tailf3d82.ts.net";
    defaultFromAccount = "me@ncwade.com";
  };

  personal.signalMcp = {
    enable = true;
    port = 8789;
    serviceName = "signal";
    tailnetDomain = "tailf3d82.ts.net";
    enableSend = false;
  };

  personal.antigravityRemote = {
    enable = true;
    instanceName = "sungrave";
  };
}
