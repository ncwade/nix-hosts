{ ... }:
{
  imports = [
    ../../modules/darwin/tailnet-services
    ../../modules/darwin/apple-pim
  ];

  power.sleep.computer = "never";
  power.restartAfterPowerFailure = true;
  power.restartAfterFreeze = true;
  system.defaults.loginwindow.autoLoginUser = "ncwade";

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
}
